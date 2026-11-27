import AVFoundation
import Foundation
import Observation
import Photos
import UIKit

/// What yt-dlp found for a link.
struct LinkInfo {
    let title: String
    let uploader: String?
    let site: String               // "youtube", "instagram", or another extractor name
    let duration: Double?
    let thumbnailURL: URL?
    let pageURL: String
    let itemCount: Int
    let chapters: [ClipRange]
    let videos: [DownloadChoice]
    let audio: DownloadChoice?
    /// A dubbed video's audio tracks, the original first. Empty when there is only one.
    var audioTracks: [AudioTrack] = []
    var photoPost: PhotoPost?

    var siteName: String {
        switch site {
        case "youtube": "YouTube"
        case "instagram": "Instagram"
        default: site.capitalized
        }
    }
}

/// An Instagram post with photos: its items in order and the song it plays.
struct PhotoPost {
    struct Item {
        enum Kind: String { case photo, video }
        let kind: Kind
        let url: String
    }
    struct Song {
        let url: String
        let title: String?
        let artist: String?
        let start: Double
        let length: Double?
    }
    let items: [Item]
    let song: Song?
    let signedIn: Bool

    var photoCount: Int { items.filter { $0.kind == .photo }.count }
}

struct DownloadChoice: Identifiable, Hashable {
    var id: String { label }
    let label: String              // "720p", "Best audio · M4A", "Original"
    let qualityLabel: String       // what the Downloads list shows
    let formatIDs: [String]
    let size: Int
    let isAudio: Bool

    static let original = DownloadChoice(label: "Original", qualityLabel: "Original", formatIDs: ["best"], size: 0, isAudio: false)
}

/// One language of a dubbed YouTube video's sound.
struct AudioTrack: Identifiable, Hashable {
    enum Kind: String { case original, dubbed, auto }
    let id: String
    let label: String              // "English (US)"
    let kind: Kind?
    let formatID: String

    var note: String? {
        switch kind {
        case .original: "Original"
        case .dubbed: "Dubbed"
        case .auto: "Auto-dubbed"
        case nil: nil
        }
    }
}

/// A part of the video to keep, in seconds. Chapters carry their title.
struct ClipRange: Identifiable, Hashable {
    var id = UUID()
    var start: Double
    var end: Double
    var title: String?

    var length: Double { end - start }
    var label: String { "\(DownloadRecord.clock(start))–\(DownloadRecord.clock(end))" }
    func isValid(maxEnd: Double?) -> Bool {
        start >= 0 && end - start >= 1 && (maxEnd.map { end <= $0 + 0.5 } ?? true)
    }
}

/// One link's trip through Seal: look up, choose, download, cut, save.
@MainActor @Observable
final class LinkFlow: Identifiable {
    enum Phase: Equatable { case lookingUp, choosing, working, done, failed }

    enum Stage: Hashable {
        case downloading, joining, cutting, makingVideo, savingPhotos, savingFiles
    }

    enum PartMode { case full, parts }

    let id = UUID()
    let url: String
    private let autoChoice: String?
    private let autoRanges: [ClipRange]
    private weak var store: DownloadStore?

    var phase: Phase = .lookingUp
    var info: LinkInfo?

    // Step 1: which part
    var partMode: PartMode = .full
    var selectedChapters: Set<ClipRange.ID> = []
    var customRanges: [ClipRange] = []
    var showQuality = false

    // Step 2: quality
    var selected: DownloadChoice?
    /// The audio track to download with (dubbed videos); the original unless changed.
    var audioTrackID: AudioTrack.ID?

    // Working
    var stages: [Stage] = []
    var currentStage: Stage?
    var fraction = 0.0
    var speed = 0.0                // bytes per second
    var partText: String?
    var cutFraction = 0.0
    var cutIndex = 0
    var cutCount = 0

    var slideshowPlan: SlideshowPlan?

    // Result
    var errorMessage: String?
    /// A line under "Saved" on the done screen, for photo posts.
    var doneNote: String?
    var savedRecords: [DownloadRecord] = []
    var savedThumbnails: [UUID: UIImage] = [:]

    private var jobID: String?
    private var cancelRequested = false
    private var workTask: Task<Void, Never>?

    init(url: String, autoChoice: String? = nil, autoRanges: [ClipRange] = [], store: DownloadStore) {
        self.url = url
        self.autoChoice = autoChoice?.lowercased()
        self.autoRanges = autoRanges
        self.store = store
    }

    var isBusy: Bool { phase == .lookingUp || phase == .working }

    /// The parts that will be cut, in order: picked chapters, then custom ranges.
    /// Empty means the full video.
    var plannedParts: [ClipRange] {
        guard partMode == .parts, let info else { return [] }
        let chapters = info.chapters.filter { selectedChapters.contains($0.id) }
        let ranges = customRanges.filter { $0.isValid(maxEnd: info.duration) }
        return chapters + ranges
    }

    var canContinueFromParts: Bool { partMode == .full || !plannedParts.isEmpty }

    var partsSummary: String {
        let parts = plannedParts
        switch parts.count {
        case 0: return "Full video"
        case 1: return parts[0].title.map { "\($0) · \(parts[0].label)" } ?? parts[0].label
        default: return "\(parts.count) parts"
        }
    }

    func title(of stage: Stage) -> String {
        switch stage {
        case .downloading: "Downloading"
        case .joining: "Joining video and sound"
        case .cutting: cutCount > 1 ? "Cutting \(cutCount) parts" : "Cutting \(plannedParts.first?.label ?? "")"
        case .makingVideo: "Making a \(DownloadRecord.clock(slideshowPlan?.length ?? 0)) swipe video"
        case .savingPhotos: cutCount > 1 ? "Saving \(cutCount) videos to Photos" : "Saving to Photos"
        case .savingFiles: cutCount > 1 ? "Saving \(cutCount) files to Files" : "Saving to Files"
        }
    }

    // MARK: Look up

    func start() async {
        phase = .lookingUp
        errorMessage = nil
        log("Looking up \(url)")
        let started = Date()
        do {
            _ = try await PythonRuntime.shared.start()
            let r = try await PythonRuntime.shared.call("info", ["url": url])
            let info = Self.parse(r, fallbackURL: url)
            self.info = info
            audioTrackID = info.audioTracks.first?.id
            log(String(format: "found %@ \"%@\" in %.1f s; %d chapters; choices: %@", info.site, info.title,
                       Date().timeIntervalSince(started), info.chapters.count,
                       (info.videos.map(\.label) + [info.audio?.label].compactMap { $0 }).description))

            if info.site == "youtube", !info.videos.isEmpty || info.audio != nil {
                selected = info.videos.last ?? info.audio
                if !autoRanges.isEmpty {
                    customRanges = autoRanges
                    partMode = .parts
                }
                if let want = autoChoice, let pick = pickChoice(want, in: info) {
                    await download(pick)
                } else {
                    // No length means no part step: the sheet shows Quality as its root.
                    showQuality = false
                    phase = .choosing
                }
            } else {
                await download(.original)
            }
        } catch {
            fail(error)
        }
    }

    private func pickChoice(_ want: String, in info: LinkInfo) -> DownloadChoice? {
        if want == "audio" { return info.audio }
        if want == "original" { return .original }
        return info.videos.first { $0.label.lowercased().hasPrefix(want) }
    }

    private static func parse(_ r: [String: Any], fallbackURL: String) -> LinkInfo {
        func choice(_ v: [String: Any], audio: Bool) -> DownloadChoice {
            let label = v["label"] as? String ?? (audio ? "Audio" : "?")
            return DownloadChoice(label: label, qualityLabel: audio ? "M4A" : label,
                                  formatIDs: v["format_ids"] as? [String] ?? [],
                                  size: (v["size"] as? NSNumber)?.intValue ?? 0, isAudio: audio)
        }
        let chapters: [ClipRange] = (r["chapters"] as? [[String: Any]] ?? []).compactMap { c in
            guard let s = (c["start"] as? NSNumber)?.doubleValue, let e = (c["end"] as? NSNumber)?.doubleValue, e > s else { return nil }
            let t = (c["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return ClipRange(start: s, end: e, title: t)
        }
        var videos = (r["videos"] as? [[String: Any]] ?? []).map { choice($0, audio: false) }
        if videos.isEmpty, r["site"] as? String == "youtube" {
            // Old or tiny uploads have no H.264 at 360p or more; take the best single file.
            videos = [.original]
        }
        var post: PhotoPost?
        if let p = r["photo_post"] as? [String: Any] {
            let items = (p["items"] as? [[String: Any]] ?? []).compactMap { i -> PhotoPost.Item? in
                guard let url = i["url"] as? String, let kind = PhotoPost.Item.Kind(rawValue: i["kind"] as? String ?? "") else { return nil }
                return PhotoPost.Item(kind: kind, url: url)
            }
            let song = (p["song"] as? [String: Any]).flatMap { s -> PhotoPost.Song? in
                guard let url = s["url"] as? String else { return nil }
                return PhotoPost.Song(url: url, title: s["title"] as? String, artist: s["artist"] as? String,
                                      start: (s["start"] as? NSNumber)?.doubleValue ?? 0,
                                      length: (s["length"] as? NSNumber)?.doubleValue)
            }
            if let debug = p["music_debug"] as? String { print("[Seal] photo post: \(debug)") }
            post = PhotoPost(items: items, song: song, signedIn: p["signed_in"] as? Bool ?? false)
        }
        return LinkInfo(
            title: (r["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled",
            uploader: r["uploader"] as? String,
            site: r["site"] as? String ?? "web",
            duration: (r["duration"] as? NSNumber)?.doubleValue,
            thumbnailURL: (r["thumbnail"] as? String).flatMap(URL.init(string:)),
            pageURL: r["webpage_url"] as? String ?? fallbackURL,
            itemCount: (r["item_count"] as? NSNumber)?.intValue ?? 1,
            chapters: chapters,
            videos: videos,
            audio: (r["audio"] as? [String: Any]).map { choice($0, audio: true) },
            audioTracks: (r["audio_tracks"] as? [[String: Any]] ?? []).compactMap { t in
                guard let id = t["id"] as? String, let format = t["format_id"] as? String else { return nil }
                return AudioTrack(id: id, label: t["label"] as? String ?? id,
                                  kind: (t["kind"] as? String).flatMap(AudioTrack.Kind.init(rawValue:)), formatID: format)
            },
            photoPost: post)
    }

    // MARK: Part editing

    func toggleChapter(_ chapter: ClipRange) {
        if selectedChapters.contains(chapter.id) { selectedChapters.remove(chapter.id) } else { selectedChapters.insert(chapter.id) }
        partMode = selectedChapters.isEmpty && customRanges.isEmpty ? .full : .parts
    }

    func chooseFullVideo() {
        partMode = .full
        selectedChapters.removeAll()
        customRanges.removeAll()
    }

    func addRange() {
        let total = info?.duration ?? 60
        let lastEnd = customRanges.last?.end ?? 0
        let start = lastEnd < total - 1 ? lastEnd : 0
        customRanges.append(ClipRange(start: start, end: min(total, start + 60)))
        partMode = .parts
    }

    func removeRange(_ range: ClipRange) {
        customRanges.removeAll { $0.id == range.id }
        if customRanges.isEmpty && selectedChapters.isEmpty { partMode = .full }
    }

    // MARK: Download

    func download(_ choice: DownloadChoice) async {
        let choice = withAudioTrack(choice)
        let task = Task { await self.runDownload(choice) }
        workTask = task
        await task.value
        workTask = nil
    }

    /// Swaps the original audio for the chosen track, and names it in the Downloads list.
    private func withAudioTrack(_ choice: DownloadChoice) -> DownloadChoice {
        guard let tracks = info?.audioTracks, let original = tracks.first,
              let track = tracks.first(where: { $0.id == audioTrackID }), track != original,
              choice.formatIDs.contains(original.formatID) else { return choice }
        return DownloadChoice(label: choice.label, qualityLabel: "\(choice.qualityLabel) · \(track.label)",
                              formatIDs: choice.formatIDs.map { $0 == original.formatID ? track.formatID : $0 },
                              size: choice.size, isAudio: choice.isAudio)
    }

    private func runDownload(_ choice: DownloadChoice) async {
        guard let info else { return }
        if let post = info.photoPost {
            selected = choice
            await runPhotoPost(post, info: info)
            return
        }
        let parts = plannedParts
        selected = choice
        cancelRequested = false
        errorMessage = nil
        savedRecords = []; savedThumbnails = [:]
        fraction = 0; speed = 0; partText = nil
        cutFraction = 0; cutIndex = 0; cutCount = parts.count
        let separate = choice.formatIDs.count == 2
        if choice.isAudio {
            stages = parts.isEmpty ? [.downloading, .savingFiles] : [.downloading, .cutting, .savingFiles]
        } else if !parts.isEmpty {
            stages = [.downloading, .cutting, .savingPhotos]
        } else {
            stages = separate ? [.downloading, .joining, .savingPhotos] : [.downloading, .savingPhotos]
        }
        currentStage = .downloading
        showQuality = false          // pop the pushed Quality page so the progress screen shows
        phase = .working

        let job = UUID().uuidString
        jobID = job
        let outdir = FileManager.default.temporaryDirectory.appendingPathComponent("downloads/\(job)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: outdir) }
        let started = Date()

        let background = UIApplication.shared.beginBackgroundTask(withName: "Seal download")
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            UIApplication.shared.isIdleTimerDisabled = false
            if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
        }

        let poller = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(400))
                guard let p = try? await PythonRuntime.shared.call("progress", ["job": job]) else { continue }
                guard let self, self.currentStage == .downloading else { continue }
                self.fraction = (p["fraction"] as? NSNumber)?.doubleValue ?? self.fraction
                self.speed = (p["speed"] as? NSNumber)?.doubleValue ?? 0
                let part = (p["part"] as? NSNumber)?.intValue ?? 1, partsN = (p["parts"] as? NSNumber)?.intValue ?? 1
                self.partText = partsN > 1 ? (part == 1 ? "Video" : "Sound") : nil
            }
        }
        defer { poller.cancel() }

        log("Downloading formats \(choice.formatIDs.joined(separator: "+")) (\(choice.qualityLabel))")
        do {
            let r = try await PythonRuntime.shared.call("download", [
                "job": job, "url": info.pageURL, "format_ids": choice.formatIDs, "outdir": outdir.path,
            ])
            poller.cancel()
            fraction = 1
            let files = (r["files"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String }.map(URL.init(fileURLWithPath:))
            guard !files.isEmpty else { throw MediaError("The download finished but no file was saved.") }
            let downloadSecs = Date().timeIntervalSince(started)
            if cancelRequested { throw CancellationError() }
            try Task.checkCancellation()

            if !parts.isEmpty {
                try await cutAndSave(files: files, separate: separate && files.count == 2, parts: parts,
                                     info: info, choice: choice, outdir: outdir)
            } else if choice.isAudio {
                currentStage = .savingFiles
                let dest = try MediaTools.saveAudioToFiles(files[0], title: info.title)
                let thumb = await Self.fetchThumbnail(info.thumbnailURL)
                record(info: info, title: info.title, choice: choice, kind: .audio,
                       duration: await MediaTools.duration(of: dest), assetID: nil, inAlbum: false,
                       fileName: dest.lastPathComponent, thumbnail: thumb)
            } else if separate, files.count == 2 {
                currentStage = .joining
                let joined = outdir.appendingPathComponent("\(job).mp4")
                try await MediaTools.join(video: files[0], audio: files[1], into: joined)
                currentStage = .savingPhotos
                try await saveVideo(joined, title: info.title, info: info, choice: choice, preferSiteThumbnail: true)
            } else {
                currentStage = .savingPhotos
                for file in files {
                    try await saveVideo(file, title: info.title, info: info, choice: choice, preferSiteThumbnail: true)
                }
            }
            currentStage = nil
            phase = .done
            log(String(format: "Saved %d item(s). Download %.0f s, total %.0f s", savedRecords.count, downloadSecs, Date().timeIntervalSince(started)))
        } catch where cancelRequested || error is CancellationError || (error as? PythonRuntime.BridgeError)?.cancelled == true {
            log("Cancelled")
            currentStage = nil
            if info.site == "youtube" {
                phase = .choosing
                showQuality = info.duration != nil   // back where they pressed Download
            } else {
                errorMessage = "Download cancelled."
                phase = .failed
            }
        } catch {
            fail(error)
        }
        _ = try? await PythonRuntime.shared.call("forget", ["job": job])
        jobID = nil
    }

    /// Cut every part from the download, then save each one as its own video or audio file.
    private func cutAndSave(files: [URL], separate: Bool, parts: [ClipRange], info: LinkInfo,
                            choice: DownloadChoice, outdir: URL) async throws {
        currentStage = .cutting
        let source = try await MediaTools.source(files: files, separateAudio: separate)
        var clips: [(URL, ClipRange)] = []
        let cutStarted = Date()
        for (i, part) in parts.enumerated() {
            cutIndex = i
            let out = outdir.appendingPathComponent("part-\(i + 1).\(choice.isAudio ? "m4a" : "mp4")")
            let count = Double(parts.count)
            try await MediaTools.cut(source: source, from: part.start, to: part.end, audioOnly: choice.isAudio,
                                     into: out) { [weak self] p in
                self?.cutFraction = (Double(i) + p) / count
            }
            clips.append((out, part))
            try Task.checkCancellation()
        }
        log(String(format: "Cut %d part(s) in %.1f s", parts.count, Date().timeIntervalSince(cutStarted)))

        currentStage = choice.isAudio ? .savingFiles : .savingPhotos
        for (file, part) in clips {
            let name = part.title.map { "\(info.title) — \($0)" } ?? "\(info.title) (\(part.label))"
            if choice.isAudio {
                let dest = try MediaTools.saveAudioToFiles(file, title: name)
                record(info: info, title: name, choice: choice, kind: .audio,
                       duration: await MediaTools.duration(of: dest), assetID: nil, inAlbum: false,
                       fileName: dest.lastPathComponent, thumbnail: await Self.fetchThumbnail(info.thumbnailURL))
            } else {
                try await saveVideo(file, title: name, info: info, choice: choice, preferSiteThumbnail: false)
            }
        }
    }

    private func saveVideo(_ file: URL, title: String, info: LinkInfo, choice: DownloadChoice,
                           preferSiteThumbnail: Bool) async throws {
        let duration = await MediaTools.duration(of: file)
        // A clip's own frame tells clips apart; the site's thumbnail suits the full video.
        var thumb = preferSiteThumbnail ? await Self.fetchThumbnail(info.thumbnailURL) : nil
        if thumb == nil { thumb = await MediaTools.thumbnail(of: file) }
        let saved = try await MediaTools.saveVideoToPhotos(file)
        record(info: info, title: title, choice: choice, kind: .video, duration: duration, assetID: saved.assetID,
               inAlbum: saved.inAlbum, fileName: nil, thumbnail: thumb)
    }

    private func record(info: LinkInfo, title: String, choice: DownloadChoice, kind: DownloadRecord.Kind,
                        duration: Double?, assetID: String?, inAlbum: Bool, fileName: String?, thumbnail: Data?,
                        quality: String? = nil, photoAssetIDs: [String]? = nil) {
        let rec = DownloadRecord(title: title, site: info.site, kind: kind, quality: quality ?? choice.qualityLabel,
                                 duration: duration ?? info.duration, date: .now, sourceURL: info.pageURL,
                                 assetID: assetID, photoAssetIDs: photoAssetIDs, inAlbum: inAlbum, fileName: fileName)
        store?.add(rec, thumbnail: thumbnail)
        let stored = store?.records.first { $0.id == rec.id } ?? rec
        savedRecords.append(stored)
        if let thumbnail, let image = UIImage(data: thumbnail) { savedThumbnails[stored.id] = image }
    }

    private static func fetchThumbnail(_ url: URL?) async -> Data? {
        guard let url, let (data, _) = try? await URLSession.shared.data(from: url),
              let image = UIImage(data: data) else { return nil }
        return image.jpegData(compressionQuality: 0.8)
    }

    // MARK: Instagram photo posts

    /// Downloads a photo post. With its song, the photos become one swipe video of at most a
    /// minute, and only that video is saved (the photos and song were just its ingredients).
    /// Without a song, the photos are saved. Any videos in the post are saved as they are.
    private func runPhotoPost(_ post: PhotoPost, info: LinkInfo) async {
        cancelRequested = false
        errorMessage = nil; doneNote = nil
        savedRecords = []; savedThumbnails = [:]
        fraction = 0; speed = 0; partText = nil
        cutFraction = 0; cutIndex = 0; cutCount = 0
        let photos = post.items.enumerated().filter { $0.element.kind == .photo }
        let videos = post.items.enumerated().filter { $0.element.kind == .video }
        var song = post.song
        #if DEBUG
        // Test hook: launch with `-SealTestSong /path/to/song.m4a` to try the video without a sign-in.
        if song == nil, let path = UserDefaults.standard.string(forKey: "SealTestSong") {
            song = PhotoPost.Song(url: URL(fileURLWithPath: path).absoluteString, title: "Test", artist: nil,
                                  start: UserDefaults.standard.double(forKey: "SealTestSongStart"),
                                  length: UserDefaults.standard.object(forKey: "SealTestSongLength") as? Double)
        }
        #endif
        let localSong = song.flatMap { URL(string: $0.url) }.flatMap { $0.isFileURL ? $0 : nil }
        slideshowPlan = song.map { SlideshowPlan(photos: photos.count, song: $0.length) }
        stages = [.downloading] + (song != nil ? [.makingVideo] : []) + [.savingPhotos]
        currentStage = .downloading
        phase = .working

        let job = UUID().uuidString
        jobID = job
        let outdir = FileManager.default.temporaryDirectory.appendingPathComponent("downloads/\(job)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: outdir) }
        let started = Date()
        let background = UIApplication.shared.beginBackgroundTask(withName: "Seal photo post")
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            UIApplication.shared.isIdleTimerDisabled = false
            if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
        }
        let poller = pollProgress(job: job)
        defer { poller.cancel() }

        do {
            var items: [[String: String]] = post.items.enumerated().map { i, item in
                ["url": item.url, "name": String(format: "%02d.%@", i + 1, item.kind == .photo ? "jpg" : "mp4")]
            }
            if let song, localSong == nil { items.append(["url": song.url, "name": "song.m4a"]) }
            let r = try await PythonRuntime.shared.call("fetch", ["job": job, "outdir": outdir.path, "items": items])
            poller.cancel()
            fraction = 1
            let files = (r["files"] as? [String] ?? []).map(URL.init(fileURLWithPath:))
            guard files.count == items.count else { throw MediaError("Some of the post's files didn't download.") }
            let songFile = localSong ?? files.last
            if cancelRequested { throw CancellationError() }
            let photoFiles = photos.map { files[$0.offset] }
            let thumb = Self.photoThumbnail(photoFiles.first)

            var video: URL?
            if let song, var plan = slideshowPlan {
                currentStage = .makingVideo
                guard let songFile else { throw MediaError("The song didn't download.") }
                if song.length == nil, photos.count == 1, let d = await MediaTools.duration(of: songFile) {
                    plan = SlideshowPlan(photos: 1, song: max(0, d - song.start))   // length unknown: use the rest of the song
                    slideshowPlan = plan
                }
                let out = outdir.appendingPathComponent("\(job).mp4")
                let renderStarted = Date()
                try await Slideshow.render(photos: photoFiles, song: SongPart(file: songFile, start: song.start, length: song.length),
                                           plan: plan, into: out) { [weak self] p in self?.cutFraction = p }
                log(String(format: "Made a %.1f s video from %d photo(s) in %.1f s", plan.length, plan.photoCount,
                           Date().timeIntervalSince(renderStarted)))
                video = out
            }
            try Task.checkCancellation()

            currentStage = .savingPhotos
            let n = photos.count
            let photoWord = n == 1 ? "1 photo" : "\(n) photos"
            if let video, let plan = slideshowPlan {
                let saved = try await MediaTools.saveVideoToPhotos(video)
                record(info: info, title: info.title, choice: .original, kind: .video, duration: plan.length,
                       assetID: saved.assetID, inAlbum: saved.inAlbum, fileName: nil, thumbnail: thumb,
                       quality: "\(photoWord) + song")
                doneNote = "A \(DownloadRecord.clock(plan.length)) video of the \(n == 1 ? "photo" : "\(n) photos") with the song."
            } else if n > 0 {
                let photoIDs = try await MediaTools.savePhotosToPhotos(photoFiles)
                record(info: info, title: info.title, choice: .original, kind: .photos, duration: nil,
                       assetID: nil, inAlbum: PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized,
                       fileName: nil, thumbnail: thumb, quality: photoWord, photoAssetIDs: photoIDs)
                doneNote = post.signedIn
                    ? "This post has no song, so Seal saved the \(n == 1 ? "photo" : "photos")."
                    : "To get the song too, sign in to Instagram in Settings."
            }
            for (offset, _) in videos {
                try await saveVideo(files[offset], title: info.title, info: info, choice: .original, preferSiteThumbnail: false)
            }
            currentStage = nil
            phase = .done
            log(String(format: "Photo post saved: %d photo(s), %d video(s), song %@, %.0f s", n, videos.count,
                       song == nil ? "no" : "yes", Date().timeIntervalSince(started)))
        } catch where cancelRequested || error is CancellationError || (error as? PythonRuntime.BridgeError)?.cancelled == true {
            log("Cancelled")
            currentStage = nil
            errorMessage = "Download cancelled."
            phase = .failed
        } catch {
            fail(error)
        }
        _ = try? await PythonRuntime.shared.call("forget", ["job": job])
        jobID = nil
    }

    private func pollProgress(job: String) -> Task<Void, Never> {
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(400))
                guard let p = try? await PythonRuntime.shared.call("progress", ["job": job]) else { continue }
                guard let self, self.currentStage == .downloading else { continue }
                self.fraction = (p["fraction"] as? NSNumber)?.doubleValue ?? self.fraction
                self.speed = (p["speed"] as? NSNumber)?.doubleValue ?? 0
                let part = (p["part"] as? NSNumber)?.intValue ?? 1, parts = (p["parts"] as? NSNumber)?.intValue ?? 1
                self.partText = parts > 1 ? "File \(part) of \(parts)" : nil
            }
        }
    }

    private static func photoThumbnail(_ url: URL?) -> Data? {
        guard let url, let image = UIImage(contentsOfFile: url.path),
              let small = image.preparingThumbnail(of: CGSize(width: 480, height: 480 * image.size.height / max(1, image.size.width)))
        else { return nil }
        return small.jpegData(compressionQuality: 0.8)
    }

    func cancel() {
        cancelRequested = true
        workTask?.cancel()
        guard let jobID else { return }
        Task { _ = try? await PythonRuntime.shared.call("cancel", ["job": jobID]) }
    }

    func retry() async {
        if let selected, info != nil {
            await download(selected)
        } else {
            await start()
        }
    }

    private func fail(_ error: Error) {
        currentStage = nil
        errorMessage = error.localizedDescription
        phase = .failed
        log("ERROR \(errorMessage ?? "")")
    }

    private func log(_ message: String) { print("[Seal] \(message)") }
}
