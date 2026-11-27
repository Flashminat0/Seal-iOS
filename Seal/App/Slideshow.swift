import AVFoundation
import CoreImage
import UIKit

/// How long an Instagram photo post's video runs, and how long each photo shows.
/// Never longer than a minute (a WhatsApp status).
struct SlideshowPlan: Equatable {
    static let maxLength = 60.0
    static let slide = 6.0          // seconds per photo when they fit in a minute
    static let minSlide = 3.0       // 20 photos (Instagram's most) × 3 s = 60 s
    static let minSingle = 5.0      // one photo with a very short song
    static let swipe = 0.5          // the swipe to the next photo, inside the photo's time

    let photoCount: Int
    let slideLength: Double
    let length: Double

    /// `song` is how long the post's part of the song is, if known.
    init(photos: Int, song: Double?) {
        let n = max(1, min(photos, Int(Self.maxLength / Self.minSlide)))
        photoCount = n
        if n == 1 {
            length = min(max(song ?? Self.slide, Self.minSingle), Self.maxLength)
            slideLength = length
        } else {
            slideLength = max(Self.minSlide, min(Self.slide, Self.maxLength / Double(n)))
            length = min(Self.maxLength, Double(n) * slideLength)
        }
    }

    /// The song fades out over the last 1.5 s (less for a very short video).
    var fadeOut: Double { min(1.5, length / 4) }
}

/// The part of the song a post plays.
struct SongPart {
    let file: URL
    let start: Double
    let length: Double?
}

enum Slideshow {
    static let width = 1080, height = 1920, fps: Int32 = 30

    /// Renders the photos into a 9:16 H.264/AAC video: each photo sits centred over a blurred
    /// copy of itself, then swipes left to the next one. The song loops if it's shorter than
    /// the video and fades out at the end.
    static func render(photos: [URL], song: SongPart?, plan: SlideshowPlan, into output: URL,
                       progress: @escaping @MainActor (Double) -> Void) async throws {
        let frames = FrameMaker(photos: Array(photos.prefix(plan.photoCount)), plan: plan)
        guard frames.count > 0 else { throw MediaError("None of the photos could be opened.") }
        let totalFrames = Int((plan.length * Double(fps)).rounded())
        let end = CMTime(value: CMTimeValue(totalFrames), timescale: fps)

        try? FileManager.default.removeItem(at: output)
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 5_000_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoExpectedSourceFrameRateKey: Int(fps),
                AVVideoMaxKeyFrameIntervalKey: Int(fps) * 2,
            ],
        ])
        videoIn.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoIn, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(videoIn)

        // Sound: the post's part of the song, looped to fill the video, fading out at the end.
        var audio: (reader: AVAssetReader, output: AVAssetReaderAudioMixOutput, input: AVAssetWriterInput)?
        if let song, let track = try await songTrack(song, length: plan.length, fadeOut: plan.fadeOut) {
            let reader = try AVAssetReader(asset: track.composition)
            let out = AVAssetReaderAudioMixOutput(audioTracks: [track.track], audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
            out.audioMix = track.mix
            reader.add(out)
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: 2,
                AVSampleRateKey: 44_100,
                AVEncoderBitRateKey: 160_000,
            ])
            input.expectsMediaDataInRealTime = false
            writer.add(input)
            audio = (reader, out, input)
        }

        if let audio, !audio.reader.startReading() {
            throw audio.reader.error ?? MediaError("Couldn't read the song.")
        }
        guard writer.startWriting() else { throw writer.error ?? MediaError("Couldn't start writing the video.") }
        writer.startSession(atSourceTime: .zero)

        let stop = StopFlag()
        try await withTaskCancellationHandler {
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    await writeFrames(adaptor: adaptor, input: videoIn, frames: frames, count: totalFrames, stop: stop) { i in
                        Task { @MainActor in progress(min(0.99, Double(i) / Double(totalFrames))) }
                    }
                }
                if let audio {
                    group.addTask {
                        await pump(input: audio.input, output: audio.output, stop: stop)
                    }
                }
            }
        } onCancel: {
            stop.set()
            audio?.reader.cancelReading()
        }

        if stop.isSet || Task.isCancelled {
            writer.cancelWriting()
            throw CancellationError()
        }
        if let failed = frames.error { writer.cancelWriting(); throw failed }
        if let audio, audio.reader.status == .failed {
            writer.cancelWriting(); throw audio.reader.error ?? MediaError("Couldn't read the song.")
        }
        writer.endSession(atSourceTime: end)
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? MediaError("Couldn't finish the video.") }
        await progress(1)
    }

    /// The song laid out on a timeline as long as the video: its part repeated until the
    /// video ends, with a quick dip where it starts over and a fade at the very end.
    private static func songTrack(_ song: SongPart, length: Double, fadeOut: Double) async throws
        -> (composition: AVMutableComposition, track: AVMutableCompositionTrack, mix: AVAudioMix)? {
        let asset = AVURLAsset(url: song.file)
        guard let source = try await asset.loadTracks(withMediaType: .audio).first else { return nil }
        let full = try await asset.load(.duration).seconds
        guard full.isFinite, full > 0.5 else { return nil }
        var start = min(max(0, song.start), max(0, full - 1))
        var part = min(song.length ?? (full - start), full - start)
        if part < 0.5 { start = 0; part = full }

        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { return nil }
        let ts: CMTimeScale = 44_100
        var at = 0.0
        var joins: [Double] = []
        while at < length - 0.01 {
            let piece = min(part, length - at)
            try track.insertTimeRange(CMTimeRange(start: CMTime(seconds: start, preferredTimescale: ts),
                                                  duration: CMTime(seconds: piece, preferredTimescale: ts)),
                                      of: source, at: CMTime(seconds: at, preferredTimescale: ts))
            at += piece
            if at < length - 0.01 { joins.append(at) }
        }

        let params = AVMutableAudioMixInputParameters(track: track)
        let dip = 0.2
        func ramp(_ from: Float, _ to: Float, _ t0: Double, _ t1: Double) {
            params.setVolumeRamp(fromStartVolume: from, toEndVolume: to, timeRange: CMTimeRange(
                start: CMTime(seconds: t0, preferredTimescale: ts), end: CMTime(seconds: t1, preferredTimescale: ts)))
        }
        for j in joins where j - dip > 0 && j + dip < length - fadeOut {
            ramp(1, 0, j - dip, j)
            ramp(0, 1, j, j + dip)
        }
        ramp(1, 0, length - fadeOut, length)
        let mix = AVMutableAudioMix()
        mix.inputParameters = [params]
        return (composition, track, mix)
    }

    private static func writeFrames(adaptor: AVAssetWriterInputPixelBufferAdaptor, input: AVAssetWriterInput,
                                    frames: FrameMaker, count: Int, stop: StopFlag,
                                    onFrame: @escaping (Int) -> Void) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            var index = 0
            var finished = false
            input.requestMediaDataWhenReady(on: DispatchQueue(label: "seal.slideshow.video")) {
                while input.isReadyForMoreMediaData, !finished {
                    guard !stop.isSet, index < count, frames.error == nil,
                          let buffer = frames.frame(index, pool: adaptor.pixelBufferPool) else {
                        finished = true; input.markAsFinished(); cont.resume(); return
                    }
                    if !adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: fps)) {
                        finished = true; input.markAsFinished(); cont.resume(); return
                    }
                    index += 1
                    if index % 15 == 0 { onFrame(index) }
                }
            }
        }
    }

    private static func pump(input: AVAssetWriterInput, output: AVAssetReaderOutput, stop: StopFlag) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            var finished = false
            input.requestMediaDataWhenReady(on: DispatchQueue(label: "seal.slideshow.audio")) {
                while input.isReadyForMoreMediaData, !finished {
                    guard !stop.isSet, let buffer = output.copyNextSampleBuffer(), input.append(buffer) else {
                        finished = true; input.markAsFinished(); cont.resume(); return
                    }
                }
            }
        }
    }
}

/// Draws the video's frames. Each photo is drawn once as a full 1080×1920 card (photo over
/// its blurred copy); still frames reuse that card, and swipe frames slide two cards.
private final class FrameMaker: @unchecked Sendable {
    let photos: [URL]
    let plan: SlideshowPlan
    private(set) var error: Error?
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let canvas = CGRect(x: 0, y: 0, width: Slideshow.width, height: Slideshow.height)
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private var cards: [Int: CIImage] = [:]
    private var still: (index: Int, buffer: CVPixelBuffer)?

    init(photos: [URL], plan: SlideshowPlan) {
        self.photos = photos
        self.plan = plan
    }

    var count: Int { min(photos.count, plan.photoCount) }

    func frame(_ index: Int, pool: CVPixelBufferPool?) -> CVPixelBuffer? {
        let t = Double(index) / Double(Slideshow.fps)
        let n = count
        let i = min(n - 1, Int(t / plan.slideLength))
        let local = t - Double(i) * plan.slideLength
        let swipeStart = plan.slideLength - SlideshowPlan.swipe
        if i < n - 1, local > swipeStart {
            let p = ease((local - swipeStart) / SlideshowPlan.swipe)
            guard let a = card(i), let b = card(i + 1) else { return nil }
            let w = canvas.width
            let image = b.transformed(by: CGAffineTransform(translationX: (1 - p) * w, y: 0))
                .composited(over: a.transformed(by: CGAffineTransform(translationX: -p * w, y: 0)))
                .cropped(to: canvas)
            return render(image, pool: pool)
        }
        if let still, still.index == i { return still.buffer }
        guard let c = card(i), let buffer = render(c, pool: pool) else { return nil }
        still = (i, buffer)
        cards = cards.filter { $0.key >= i - 1 }       // keep memory to two or three cards
        return buffer
    }

    private func render(_ image: CIImage, pool: CVPixelBufferPool?) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        if let pool {
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        } else {
            CVPixelBufferCreate(nil, Slideshow.width, Slideshow.height, kCVPixelFormatType_32BGRA,
                                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        }
        guard let buffer else { error = MediaError("Out of memory while making the video."); return nil }
        context.render(image, to: buffer, bounds: canvas, colorSpace: colorSpace)
        return buffer
    }

    private func card(_ i: Int) -> CIImage? {
        if let c = cards[i] { return c }
        guard let photo = CIImage(contentsOf: photos[i], options: [.applyOrientationProperty: true]) else {
            error = MediaError("Couldn't open photo \(i + 1).")
            return nil
        }
        let e = photo.extent
        let origin = CGAffineTransform(translationX: -e.minX, y: -e.minY)
        let fill = max(canvas.width / e.width, canvas.height / e.height)
        let fit = min(canvas.width / e.width, canvas.height / e.height)

        let background = photo.transformed(by: origin.concatenating(CGAffineTransform(scaleX: fill, y: fill)))
            .transformed(by: CGAffineTransform(translationX: (canvas.width - e.width * fill) / 2,
                                               y: (canvas.height - e.height * fill) / 2))
            .clampedToExtent()
            .applyingGaussianBlur(sigma: 40)
            .applyingFilter("CIColorControls", parameters: [kCIInputBrightnessKey: -0.18, kCIInputSaturationKey: 1.15])
            .cropped(to: canvas)
        let foreground = photo.transformed(by: origin.concatenating(CGAffineTransform(scaleX: fit, y: fit)))
            .transformed(by: CGAffineTransform(translationX: (canvas.width - e.width * fit) / 2,
                                               y: (canvas.height - e.height * fit) / 2))
        // Draw it once and keep the pixels, so swipes don't blur the photo again every frame.
        guard let cg = context.createCGImage(foreground.composited(over: background), from: canvas,
                                             format: .RGBA8, colorSpace: colorSpace) else {
            error = MediaError("Couldn't draw photo \(i + 1).")
            return nil
        }
        let card = CIImage(cgImage: cg)
        cards[i] = card
        return card
    }

    private func ease(_ x: Double) -> Double {
        let t = min(1, max(0, x))
        return t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
    }
}
