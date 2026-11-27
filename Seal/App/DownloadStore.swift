import Foundation
import Observation
import Photos
import UIKit

/// One finished download, as shown in the Downloads list.
struct DownloadRecord: Codable, Identifiable, Hashable {
    enum Kind: String, Codable { case video, audio, photos }

    var id = UUID()
    var title: String
    var site: String
    var kind: Kind
    var quality: String            // "720p", "Original", "M4A"
    var duration: Double?
    var date: Date
    var sourceURL: String
    var assetID: String?           // Photos localIdentifier (videos)
    var photoAssetIDs: [String]?   // an Instagram post's photos, saved alongside
    var inAlbum: Bool = false
    var fileName: String?          // file in Documents (audio)
    var thumbnailFile: String?     // JPEG in Application Support/Thumbnails

    var subtitle: String {
        var parts = [kind == .audio ? "Audio · \(quality)" : quality]
        if let duration { parts.append(Self.clock(duration)) }
        parts.append(kind == .audio ? "Files" : "Photos")
        return parts.joined(separator: " · ")
    }

    static func clock(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// Keeps the download history in Application Support as JSON, with small thumbnails beside it.
@MainActor @Observable
final class DownloadStore {
    private(set) var records: [DownloadRecord] = []

    private let folder: URL
    private var fileURL: URL { folder.appendingPathComponent("downloads.json") }
    var thumbnailsFolder: URL { folder.appendingPathComponent("Thumbnails", isDirectory: true) }

    init(folder: URL? = nil) {
        let base = folder ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Seal", isDirectory: true)
        self.folder = base
        try? FileManager.default.createDirectory(at: thumbnailsFolder, withIntermediateDirectories: true)
        load()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        records = (try? decoder.decode([DownloadRecord].self, from: data)) ?? []
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted]
        guard let data = try? encoder.encode(records) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    func add(_ record: DownloadRecord, thumbnail: Data?) {
        var record = record
        if let thumbnail {
            let name = "\(record.id.uuidString).jpg"
            if (try? thumbnail.write(to: thumbnailsFolder.appendingPathComponent(name))) != nil {
                record.thumbnailFile = name
            }
        }
        records.insert(record, at: 0)
        save()
        watchPhotos()     // Photos access may have just been granted by this save
    }

    /// Removes entries from the list only. Videos stay in Photos and audio stays in Files.
    func remove(_ toRemove: [DownloadRecord]) {
        let ids = Set(toRemove.map(\.id))
        for record in records where ids.contains(record.id) {
            if let name = record.thumbnailFile {
                try? FileManager.default.removeItem(at: thumbnailsFolder.appendingPathComponent(name))
            }
        }
        records.removeAll { ids.contains($0.id) }
        save()
    }

    /// Deletes the downloads everywhere: videos from Photos (iOS asks to confirm, once for
    /// all of them), audio from Files, and the entries from this list.
    /// Returns false if the person declined the Photos prompt; nothing is removed then.
    @discardableResult
    func delete(_ toDelete: [DownloadRecord]) async throws -> Bool {
        let assetIDs = toDelete.filter { $0.kind != .audio }.flatMap { [$0.assetID].compactMap { $0 } + ($0.photoAssetIDs ?? []) }
        guard try await MediaTools.deleteFromPhotos(assetIDs: assetIDs) else { return false }
        for record in toDelete where record.kind == .audio {
            if let name = record.fileName {
                try? FileManager.default.removeItem(at: MediaTools.documentsFolder.appendingPathComponent(name))
            }
        }
        remove(toDelete)
        return true
    }

    // MARK: Keeping the list in step with Photos and Files

    private var watcher: PhotosWatcher?

    /// Starts listening for changes in Photos, so a video deleted there leaves this list too.
    /// Only with full Photos access (with limited access Seal can't tell deleted from hidden).
    func watchPhotos() {
        guard watcher == nil, PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { return }
        let w = PhotosWatcher { [weak self] in
            Task { @MainActor in self?.pruneMissing() }
        }
        PHPhotoLibrary.shared().register(w)
        watcher = w
    }

    /// Drops entries whose video or photos were deleted in Photos, or whose audio file was
    /// deleted in Files. (Photos in Recently Deleted count as deleted.)
    func pruneMissing() {
        let checkPhotos = PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized
        var found = Set<String>()
        if checkPhotos {
            let ids = records.flatMap { [$0.assetID].compactMap { $0 } + ($0.photoAssetIDs ?? []) }
            if !ids.isEmpty {
                PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
                    .enumerateObjects { asset, _, _ in found.insert(asset.localIdentifier) }
            }
        }
        var gone: [DownloadRecord] = []
        var changed = false
        for i in records.indices {
            let r = records[i]
            switch r.kind {
            case .audio:
                if let name = r.fileName,
                   !FileManager.default.fileExists(atPath: MediaTools.documentsFolder.appendingPathComponent(name).path) {
                    gone.append(r)
                }
            case .video, .photos:
                guard checkPhotos else { continue }
                if let ids = r.photoAssetIDs, !ids.isEmpty {
                    let kept = ids.filter(found.contains)
                    if kept.count != ids.count {
                        records[i].photoAssetIDs = kept.isEmpty ? nil : kept
                        changed = true
                        if r.kind == .photos && kept.isEmpty { gone.append(r) }
                    }
                }
                if r.kind == .video, let id = r.assetID, !found.contains(id) { gone.append(r) }
            }
        }
        if !gone.isEmpty {
            print("[Seal] \(gone.count) download(s) were deleted outside Seal; removed from the list")
            remove(gone)
        } else if changed {
            save()
        }
    }

    func thumbnail(for record: DownloadRecord) -> UIImage? {
        guard let name = record.thumbnailFile else { return nil }
        return UIImage(contentsOfFile: thumbnailsFolder.appendingPathComponent(name).path)
    }
}

/// Tells Seal when anything in Photos changes (called on a background queue).
private final class PhotosWatcher: NSObject, PHPhotoLibraryChangeObserver {
    private let onChange: () -> Void
    init(onChange: @escaping () -> Void) { self.onChange = onChange }
    func photoLibraryDidChange(_ changeInstance: PHChange) { onChange() }
}
