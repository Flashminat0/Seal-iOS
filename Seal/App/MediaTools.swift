import AVFoundation
import Photos
import UIKit

enum MediaTools {
    /// Combine a video-only file and an audio-only file into one MP4 without re-encoding.
    static func join(video: URL, audio: URL, into output: URL) async throws {
        let composition = try await combined(video: video, audio: audio)
        try? FileManager.default.removeItem(at: output)
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw MediaError("Couldn't start joining video and sound.")
        }
        try await export.export(to: output, as: .mp4)
    }

    /// Cut one range out of a file (or a video + sound pair).
    /// For H.264/AAC sources AVFoundation copies the frames without re-encoding: it keeps the
    /// frames from the keyframe before the start and adds an edit list, so playback starts on
    /// the exact frame and the clip's length is exact (checked: 90.0 s and 20.0 s cuts).
    /// `progress` gets 0...1 while the export runs. Cancelling the task cancels the export.
    static func cut(source: AVAsset, from start: Double, to end: Double, audioOnly: Bool,
                    into output: URL, progress: @escaping @MainActor (Double) -> Void) async throws {
        let total = (try? await source.load(.duration).seconds) ?? end
        let lo = max(0, min(start, total)), hi = max(lo, min(end, total))
        guard hi - lo >= 0.5 else { throw MediaError("That part is shorter than half a second.") }

        let preset = audioOnly ? AVAssetExportPresetAppleM4A : AVAssetExportPresetHighestQuality
        guard let export = AVAssetExportSession(asset: source, presetName: preset) else {
            throw MediaError("Couldn't start cutting.")
        }
        export.timeRange = CMTimeRange(start: CMTime(seconds: lo, preferredTimescale: 600),
                                       end: CMTime(seconds: hi, preferredTimescale: 600))
        try? FileManager.default.removeItem(at: output)

        let watcher = Task {
            for await state in export.states(updateInterval: 0.25) {
                if case .exporting(let p) = state { await progress(p.fractionCompleted) }
            }
        }
        defer { watcher.cancel() }
        try await export.export(to: output, as: audioOnly ? .m4a : .mp4)
        await progress(1)
    }

    /// The asset to cut from: the single downloaded file, or video and sound laid together.
    static func source(files: [URL], separateAudio: Bool) async throws -> AVAsset {
        if separateAudio, files.count == 2 {
            return try await combined(video: files[0], audio: files[1])
        }
        return AVURLAsset(url: files[0])
    }

    private static func combined(video: URL, audio: URL) async throws -> AVMutableComposition {
        let videoAsset = AVURLAsset(url: video)
        let audioAsset = AVURLAsset(url: audio)
        let composition = AVMutableComposition()

        let duration = try await videoAsset.load(.duration)
        let range = CMTimeRange(start: .zero, duration: duration)

        guard let srcVideo = try await videoAsset.loadTracks(withMediaType: .video).first,
              let dstVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw MediaError("The downloaded video has no picture track.") }
        try dstVideo.insertTimeRange(range, of: srcVideo, at: .zero)
        dstVideo.preferredTransform = try await srcVideo.load(.preferredTransform)

        if let srcAudio = try await audioAsset.loadTracks(withMediaType: .audio).first,
           let dstAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            let audioDuration = try await audioAsset.load(.duration)
            try dstAudio.insertTimeRange(CMTimeRange(start: .zero, duration: min(duration, audioDuration)), of: srcAudio, at: .zero)
        }
        return composition
    }

    /// Re-encode one range of a video into a new H.264/AAC MP4 whose file holds exactly the
    /// frames it plays: no hidden lead-in, so apps that check length (WhatsApp's 1-minute
    /// status) see the real length. Bitrate follows the source (about 1.3×), so parts stay
    /// close to the download's size instead of the very high "highest quality" export rate.
    static func reencode(source: AVAsset, from start: Double, to end: Double, into output: URL,
                         progress: @escaping @MainActor (Double) -> Void) async throws {
        guard let videoTrack = try await source.loadTracks(withMediaType: .video).first else {
            throw MediaError("This video has no picture track.")
        }
        let audioTrack = try await source.loadTracks(withMediaType: .audio).first
        let total = try await source.load(.duration).seconds
        let lo = max(0, min(start, total)), hi = max(lo, min(end, total))
        let range = CMTimeRange(start: CMTime(seconds: lo, preferredTimescale: 600),
                                end: CMTime(seconds: hi, preferredTimescale: 600))

        let (natural, transform, fps, sourceRate) = try await videoTrack.load(
            .naturalSize, .preferredTransform, .nominalFrameRate, .estimatedDataRate)
        let width = Int(abs(natural.width).rounded()), height = Int(abs(natural.height).rounded())
        let pixels = Double(width * height)
        // Floor scales with resolution (about 3 Mbps at 1080p), cap 16 Mbps.
        let floorRate = 3_000_000 * pixels / (1920 * 1080)
        let bitrate = min(16_000_000, max(floorRate, Double(sourceRate) * 1.3, 1_000_000))

        let reader = try AVAssetReader(asset: source)
        reader.timeRange = range
        let videoOut = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ])
        videoOut.alwaysCopiesSampleData = false
        reader.add(videoOut)
        var audioOut: AVAssetReaderTrackOutput?
        if let audioTrack {
            let out = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
            out.alwaysCopiesSampleData = false
            reader.add(out)
            audioOut = out
        }

        try? FileManager.default.removeItem(at: output)
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Int(bitrate),
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoExpectedSourceFrameRateKey: Int(fps.rounded()),
            ],
        ])
        videoIn.transform = transform
        videoIn.expectsMediaDataInRealTime = false
        writer.add(videoIn)
        var audioIn: AVAssetWriterInput?
        if audioOut != nil {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: 2,
                AVSampleRateKey: 44_100,
                AVEncoderBitRateKey: 160_000,
            ])
            input.expectsMediaDataInRealTime = false
            writer.add(input)
            audioIn = input
        }

        guard reader.startReading() else { throw reader.error ?? MediaError("Couldn't read the video.") }
        guard writer.startWriting() else { throw writer.error ?? MediaError("Couldn't start writing the part.") }
        writer.startSession(atSourceTime: range.start)

        let stop = StopFlag()
        let length = range.duration.seconds
        try await withTaskCancellationHandler {
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    await pump(input: videoIn, output: videoOut, queue: DispatchQueue(label: "seal.split.video"), stop: stop) { buffer in
                        let t = CMSampleBufferGetPresentationTimeStamp(buffer).seconds - lo
                        Task { @MainActor in progress(min(0.99, max(0, t / length))) }
                    }
                }
                if let audioIn, let audioOut {
                    group.addTask {
                        await pump(input: audioIn, output: audioOut, queue: DispatchQueue(label: "seal.split.audio"), stop: stop, onSample: nil)
                    }
                }
            }
        } onCancel: {
            stop.set()
            reader.cancelReading()
        }

        if stop.isSet || Task.isCancelled {
            writer.cancelWriting()
            throw CancellationError()
        }
        if reader.status == .failed { writer.cancelWriting(); throw reader.error ?? MediaError("Couldn't read the video.") }
        writer.endSession(atSourceTime: range.end)
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? MediaError("Couldn't finish writing the part.") }
        await progress(1)
    }

    /// Feed one reader output into one writer input until the reader runs dry.
    private static func pump(input: AVAssetWriterInput, output: AVAssetReaderTrackOutput, queue: DispatchQueue,
                             stop: StopFlag, onSample: ((CMSampleBuffer) -> Void)?) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            var finished = false
            input.requestMediaDataWhenReady(on: queue) {
                while input.isReadyForMoreMediaData, !finished {
                    if stop.isSet {
                        finished = true; input.markAsFinished(); cont.resume(); return
                    }
                    guard let buffer = output.copyNextSampleBuffer() else {
                        finished = true; input.markAsFinished(); cont.resume(); return
                    }
                    onSample?(buffer)
                    if !input.append(buffer) {
                        finished = true; input.markAsFinished(); cont.resume(); return
                    }
                }
            }
        }
    }

    /// The video Seal saved in Photos, ready to cut. Downloads it from iCloud if needed.
    static func videoFromPhotos(assetID: String) async throws -> AVAsset {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject else {
            throw MediaError("This video isn't in Photos any more.")
        }
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.version = .current
        return try await withCheckedThrowingContinuation { cont in
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { avAsset, _, info in
                if let avAsset {
                    cont.resume(returning: avAsset)
                } else {
                    let err = info?[PHImageErrorKey] as? Error
                    cont.resume(throwing: err ?? MediaError("Couldn't open the video from Photos."))
                }
            }
        }
    }

    /// Full-screen versions of photos Seal saved, in the given order. Skips any that are gone.
    @MainActor
    static func imagesFromPhotos(assetIDs: [String]) async -> [UIImage] {
        let result = PHAsset.fetchAssets(withLocalIdentifiers: assetIDs, options: nil)
        var byID: [String: PHAsset] = [:]
        result.enumerateObjects { asset, _, _ in byID[asset.localIdentifier] = asset }
        let screen = UIScreen.main.bounds.size, scale = UIScreen.main.scale
        let target = CGSize(width: screen.width * scale, height: screen.height * scale)
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        var images: [UIImage] = []
        for id in assetIDs {
            guard let asset = byID[id] else { continue }
            let image: UIImage? = await withCheckedContinuation { cont in
                PHImageManager.default().requestImage(for: asset, targetSize: target, contentMode: .aspectFit,
                                                      options: options) { image, _ in cont.resume(returning: image) }
            }
            if let image { images.append(image) }
        }
        return images
    }

    static func duration(of url: URL) async -> Double? {
        guard let d = try? await AVURLAsset(url: url).load(.duration), d.isNumeric else { return nil }
        return d.seconds
    }

    /// A small JPEG frame from the video, for the Downloads list.
    static func thumbnail(of url: URL) async -> Data? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        let seconds = await duration(of: url) ?? 0
        // 10% in, capped at 30 s: many videos open on a black frame.
        let at = CMTime(seconds: min(30, seconds * 0.1), preferredTimescale: 600)
        guard let (image, _) = try? await generator.image(at: at) else { return nil }
        return UIImage(cgImage: image).jpegData(compressionQuality: 0.8)
    }

    struct PhotosSave {
        let assetID: String?
        let inAlbum: Bool
    }

    static let albumTitle = "Seal"

    /// Save a video to Photos, into the "Seal" album when Seal has full access.
    static func saveVideoToPhotos(_ url: URL) async throws -> PhotosSave {
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        guard status == .authorized || status == .limited else {
            throw MediaError("Seal can't save to Photos. Allow access in Settings › Apps › Seal › Photos.")
        }
        let album = status == .authorized ? try? await sealAlbum() : nil
        var assetID: String?
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .video, fileURL: url, options: nil)
            if let placeholder = request.placeholderForCreatedAsset {
                assetID = placeholder.localIdentifier
                if let album, let change = PHAssetCollectionChangeRequest(for: album) {
                    change.addAssets([placeholder] as NSArray)
                }
            }
        }
        return PhotosSave(assetID: assetID, inAlbum: album != nil)
    }

    /// Save photos to Photos in one go, into the "Seal" album when Seal has full access.
    /// Returns their Photos identifiers, in order.
    static func savePhotosToPhotos(_ urls: [URL]) async throws -> [String] {
        guard !urls.isEmpty else { return [] }
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        guard status == .authorized || status == .limited else {
            throw MediaError("Seal can't save to Photos. Allow access in Settings › Apps › Seal › Photos.")
        }
        let album = status == .authorized ? try? await sealAlbum() : nil
        var ids: [String] = []
        try await PHPhotoLibrary.shared().performChanges {
            var placeholders: [PHObjectPlaceholder] = []
            for url in urls {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, fileURL: url, options: nil)
                if let p = request.placeholderForCreatedAsset { placeholders.append(p) }
            }
            ids = placeholders.map(\.localIdentifier)
            if let album, let change = PHAssetCollectionChangeRequest(for: album) {
                change.addAssets(placeholders as NSArray)
            }
        }
        return ids
    }

    /// Finds the "Seal" album, creating it the first time.
    private static func sealAlbum() async throws -> PHAssetCollection? {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "title = %@", albumTitle)
        if let existing = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: options).firstObject {
            return existing
        }
        var newID: String?
        try await PHPhotoLibrary.shared().performChanges {
            newID = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: albumTitle)
                .placeholderForCreatedAssetCollection.localIdentifier
        }
        guard let newID else { return nil }
        return PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [newID], options: nil).firstObject
    }

    /// Deletes Seal's videos from Photos. iOS asks the person to confirm; returns false if
    /// they decline. Videos already gone from Photos count as deleted.
    static func deleteFromPhotos(assetIDs: [String]) async throws -> Bool {
        guard !assetIDs.isEmpty else { return true }
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        guard status == .authorized || status == .limited else {
            throw MediaError("To delete videos from Photos, allow Seal full Photos access in Settings › Apps › Seal › Photos.")
        }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: assetIDs, options: nil)
        guard assets.count > 0 else { return true }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(assets)
            }
            return true
        } catch let error as NSError where error.domain == PHPhotosErrorDomain && error.code == PHPhotosError.Code.userCancelled.rawValue {
            return false
        }
    }

    static var documentsFolder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    /// Audio can't live in Photos, so it goes to the app's Documents folder (Files › Seal).
    static func saveAudioToFiles(_ url: URL, title: String) throws -> URL {
        let docs = documentsFolder
        var safe = title.replacingOccurrences(of: ":", with: ".")     // "1:30" reads as "1.30"
            .components(separatedBy: CharacterSet(charactersIn: "/\\?%*|\"<>")).joined(separator: "-")
        safe = String(safe.prefix(120)).trimmingCharacters(in: .whitespaces)
        if safe.isEmpty { safe = "Audio" }
        var dest = docs.appendingPathComponent("\(safe).\(url.pathExtension)")
        var n = 2
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = docs.appendingPathComponent("\(safe) \(n).\(url.pathExtension)"); n += 1
        }
        try FileManager.default.copyItem(at: url, to: dest)
        return dest
    }
}

/// A thread-safe "stop now" flag shared by the reader/writer queues.
final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

struct MediaError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
