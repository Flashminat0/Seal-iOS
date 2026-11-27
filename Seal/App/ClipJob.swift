import AVFoundation
import Foundation
import Observation
import UIKit

/// Makes new clips from something Seal already saved, and keeps the original.
/// - split: 1-minute parts (sized for WhatsApp statuses)
/// - cut: ranges the person picks
/// Video parts are re-encoded so each file is exactly as long as it plays; audio parts are
/// cut to M4A and saved to Files.
@MainActor @Observable
final class ClipJob: Identifiable {
    enum Mode { case split, cut }
    enum Phase: Equatable { case ready, working, done, failed }

    static let partLength = 60.0

    let id = UUID()
    let mode: Mode
    let record: DownloadRecord
    private weak var store: DownloadStore?

    var phase: Phase = .ready
    var parts: [ClipRange]          // split: computed; cut: edited by the person
    var index = 0
    var fraction = 0.0
    var savedRecords: [DownloadRecord] = []
    var errorMessage: String?
    private var task: Task<Void, Never>?

    var total: Double { record.duration ?? 0 }
    var isAudio: Bool { record.kind == .audio }

    init(mode: Mode, record: DownloadRecord, store: DownloadStore) {
        self.mode = mode
        self.record = record
        self.store = store
        let d = record.duration ?? 0
        switch mode {
        case .split: parts = Self.splitParts(for: d)
        case .cut: parts = [ClipRange(start: 0, end: min(d, Self.partLength))]
        }
    }

    /// 3:50 → 0:00–1:00, 1:00–2:00, 2:00–3:00, 3:00–3:50. A leftover under half a second
    /// (rounding in the file's length) doesn't become its own part.
    static func splitParts(for duration: Double, length: Double = partLength) -> [ClipRange] {
        guard duration > 0 else { return [] }
        var result: [ClipRange] = []
        var start = 0.0
        while start < duration - 0.5 {
            let end = min(start + length, duration)
            result.append(ClipRange(start: start, end: end, title: "Part \(result.count + 1)"))
            start = end
        }
        return result
    }

    private static func hasSource(_ r: DownloadRecord) -> Bool {
        r.kind == .video ? r.assetID != nil : r.fileName != nil
    }

    static func canSplit(_ r: DownloadRecord) -> Bool {
        hasSource(r) && (r.duration ?? 0) > partLength + 0.5
    }

    static func canCut(_ r: DownloadRecord) -> Bool {
        hasSource(r) && (r.duration ?? 0) >= 2
    }

    var validParts: [ClipRange] { parts.filter { $0.isValid(maxEnd: total) } }

    func addRange() {
        let lastEnd = parts.last?.end ?? 0
        let start = lastEnd < total - 1 ? lastEnd : 0
        parts.append(ClipRange(start: start, end: min(total, start + Self.partLength)))
    }

    func removeRange(_ range: ClipRange) {
        parts.removeAll { $0.id == range.id }
    }

    func start() {
        guard phase != .working, !validParts.isEmpty else { return }
        task = Task { await run() }
    }

    func cancel() { task?.cancel() }

    private func loadSource() async throws -> AVAsset {
        if isAudio {
            guard let name = record.fileName else { throw MediaError("This audio file is missing.") }
            let url = MediaTools.documentsFolder.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw MediaError("This audio file isn't in Files any more.")
            }
            return AVURLAsset(url: url)
        }
        guard let assetID = record.assetID else { throw MediaError("This video isn't in Photos any more.") }
        return try await MediaTools.videoFromPhotos(assetID: assetID)
    }

    private func run() async {
        phase = .working
        errorMessage = nil
        savedRecords = []
        index = 0; fraction = 0
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("clips-\(id.uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let background = UIApplication.shared.beginBackgroundTask(withName: "Seal clips")
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            UIApplication.shared.isIdleTimerDisabled = false
            if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
        }

        let started = Date()
        do {
            let source = try await loadSource()
            if mode == .split, let real = try? await source.load(.duration).seconds, real.isFinite, real > 0 {
                parts = Self.splitParts(for: real)   // use the file's real length
            }
            let work = validParts
            let count = Double(work.count)
            for (i, part) in work.enumerated() {
                index = parts.firstIndex(of: part) ?? i
                let out = folder.appendingPathComponent("part-\(i + 1).\(isAudio ? "m4a" : "mp4")")
                let report: @MainActor (Double) -> Void = { [weak self] p in
                    self?.fraction = (Double(i) + p * 0.95) / count
                }
                if isAudio {
                    try await MediaTools.cut(source: source, from: part.start, to: part.end, audioOnly: true,
                                             into: out, progress: report)
                } else {
                    try await MediaTools.reencode(source: source, from: part.start, to: part.end, into: out, progress: report)
                }
                try Task.checkCancellation()
                try await save(out, part: part, number: i + 1, of: work.count)
                fraction = Double(i + 1) / count
                try? FileManager.default.removeItem(at: out)
            }
            phase = .done
            print(String(format: "[Seal] %@ made %d clip(s) in %.1f s", mode == .split ? "Split" : "Cut",
                         work.count, Date().timeIntervalSince(started)))
        } catch is CancellationError {
            phase = savedRecords.isEmpty ? .ready : .done
        } catch {
            errorMessage = error.localizedDescription
            phase = .failed
            print("[Seal] ERROR clips \(error.localizedDescription)")
        }
    }

    private func save(_ file: URL, part: ClipRange, number: Int, of count: Int) async throws {
        let duration = await MediaTools.duration(of: file)
        let label = mode == .split ? "Part \(number)/\(count)" : part.label
        print(String(format: "[Seal] clip %d/%d %@ → %.3f s", number, count, part.label, duration ?? -1))
        if isAudio {
            let dest = try MediaTools.saveAudioToFiles(file, title: "\(record.title) (\(label))")
            let rec = DownloadRecord(title: record.title, site: record.site, kind: .audio,
                                     quality: "\(record.quality) · \(label)", duration: duration, date: .now,
                                     sourceURL: record.sourceURL, fileName: dest.lastPathComponent)
            store?.add(rec, thumbnail: store?.thumbnail(for: record)?.jpegData(compressionQuality: 0.8))
            savedRecords.append(store?.records.first { $0.id == rec.id } ?? rec)
        } else {
            let thumb = await MediaTools.thumbnail(of: file)
            let saved = try await MediaTools.saveVideoToPhotos(file)
            let rec = DownloadRecord(title: record.title, site: record.site, kind: .video,
                                     quality: "\(record.quality) · \(label)", duration: duration, date: .now,
                                     sourceURL: record.sourceURL, assetID: saved.assetID, inAlbum: saved.inAlbum)
            store?.add(rec, thumbnail: thumb)
            savedRecords.append(store?.records.first { $0.id == rec.id } ?? rec)
        }
    }
}
