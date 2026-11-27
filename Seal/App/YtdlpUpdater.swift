import CryptoKit
import Foundation
import Observation

/// Keeps yt-dlp current without a new build of Seal. Checks yt-dlp's latest GitHub
/// release, downloads its zipapp, checks it against the release's SHA-256 list, and
/// swaps it into the running Python. The built-in copy is always kept to fall back on.
@MainActor @Observable
final class YtdlpUpdater {
    struct Release: Equatable {
        let version: String
        let zipURL: URL
        let sumsURL: URL
    }

    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case available(Release)
        case downloading(Release, Double)
        case installing(Release)
        case switchingBack
        case updated(String)
        case failed(String)
    }

    private(set) var state: State = .idle
    /// The yt-dlp version running now, and whether it is a downloaded update.
    private(set) var current: String?
    private(set) var usingUpdate = false
    private(set) var builtinVersion: String?
    private(set) var lastChecked: Date? = UserDefaults.standard.object(forKey: "ytdlpLastChecked") as? Date

    /// Called after an install or a switch back, so waiting links can start.
    var onFinished: (() -> Void)?

    var isBusy: Bool {
        switch state {
        case .downloading, .installing, .switchingBack: true
        default: false
        }
    }

    var availableRelease: Release? {
        if case .available(let r) = state { return r }
        return nil
    }

    /// Called once the engine has started.
    func engineStarted(_ setup: [String: Any]) {
        current = setup["ytdlp_version"] as? String
        usingUpdate = setup["using_update"] as? Bool ?? false
        builtinVersion = setup["builtin_version"] as? String
        #if DEBUG
        // Test hook: `-SealFakeYtdlpVersion 2026.01.01` makes the latest release look new.
        if let fake = UserDefaults.standard.string(forKey: "SealFakeYtdlpVersion") { current = fake; lastChecked = nil }
        #endif
    }

    // MARK: Checking

    /// Looks for a newer stable yt-dlp. `automatic` checks run at most twice a day and stay quiet on errors.
    func check(automatic: Bool = false) async {
        if automatic, let lastChecked, Date().timeIntervalSince(lastChecked) < 12 * 3600 { return }
        guard !isBusy, current != nil else { return }
        if case .checking = state { return }
        let before = state
        state = .checking
        do {
            var request = URLRequest(url: URL(string: "https://api.github.com/repos/yt-dlp/yt-dlp/releases/latest")!)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("Seal-iOS", forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 20
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = json["tag_name"] as? String,
                  let assets = json["assets"] as? [[String: Any]] else {
                throw MediaError("GitHub didn't answer as expected. Try again later.")
            }
            func asset(_ name: String) -> URL? {
                assets.first { $0["name"] as? String == name }
                    .flatMap { $0["browser_download_url"] as? String }.flatMap(URL.init(string:))
            }
            guard let zip = asset("yt-dlp"), let sums = asset("SHA2-256SUMS") else {
                throw MediaError("The latest yt-dlp release has no file Seal can use.")
            }
            lastChecked = .now
            UserDefaults.standard.set(lastChecked, forKey: "ytdlpLastChecked")
            if Self.isNewer(tag, than: current) {
                state = .available(Release(version: tag, zipURL: zip, sumsURL: sums))
            } else {
                state = .upToDate
            }
            print("[Seal] yt-dlp check: running \(current ?? "?"), latest \(tag)")
        } catch {
            state = automatic ? before : .failed(error.localizedDescription)
            print("[Seal] yt-dlp check failed: \(error.localizedDescription)")
        }
    }

    // MARK: Installing

    func install(_ release: Release) async {
        guard !isBusy else { return }
        state = .downloading(release, 0)
        let file = Self.folder.appendingPathComponent("yt-dlp-\(release.version).zip")
        do {
            let data = try await download(release)
            state = .installing(release)
            try await verify(data, against: release.sumsURL)
            try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
            var url = file
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? url.setResourceValues(values)

            let r = try await PythonRuntime.shared.call("reload_ytdlp", ["path": file.path])
            current = r["ytdlp_version"] as? String ?? release.version
            usingUpdate = true
            UserDefaults.standard.set(file.lastPathComponent, forKey: "ytdlpUpdateFile")
            Self.removeUpdates(except: file.lastPathComponent)
            state = .updated(current ?? release.version)
            print("[Seal] yt-dlp updated to \(current ?? "?")")
        } catch {
            try? FileManager.default.removeItem(at: file)
            state = .failed(error.localizedDescription)
            print("[Seal] yt-dlp update failed: \(error.localizedDescription)")
        }
        onFinished?()
    }

    /// Goes back to the yt-dlp that came with Seal and deletes the downloaded one.
    func useBuiltIn() async {
        guard !isBusy, usingUpdate else { return }
        state = .switchingBack
        do {
            let r = try await PythonRuntime.shared.call("reload_ytdlp", ["path": PythonRuntime.shared.builtinYtdlp.path])
            current = r["ytdlp_version"] as? String
            usingUpdate = false
            UserDefaults.standard.removeObject(forKey: "ytdlpUpdateFile")
            Self.removeUpdates(except: nil)
            state = .idle
            print("[Seal] yt-dlp back to the built-in \(current ?? "?")")
        } catch {
            state = .failed(error.localizedDescription)
        }
        onFinished?()
    }

    private func download(_ release: Release) async throws -> Data {
        var request = URLRequest(url: release.zipURL)
        request.setValue("Seal-iOS", forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw MediaError("The yt-dlp download didn't start. Try again later.")
        }
        let total = max(1, response.expectedContentLength)
        var data = Data()
        data.reserveCapacity(Int(total))
        var chunk = [UInt8]()
        chunk.reserveCapacity(65_536)
        for try await byte in bytes {
            chunk.append(byte)
            if chunk.count == 65_536 {
                data.append(contentsOf: chunk)
                chunk.removeAll(keepingCapacity: true)
                state = .downloading(release, min(1, Double(data.count) / Double(total)))
            }
        }
        data.append(contentsOf: chunk)
        return data
    }

    /// The file's SHA-256 must match the one yt-dlp published with the release.
    private func verify(_ data: Data, against sumsURL: URL) async throws {
        let (sums, _) = try await URLSession.shared.data(from: sumsURL)
        let expected = String(decoding: sums, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .map { $0.split(whereSeparator: \.isWhitespace) }
            .first { $0.count == 2 && $0[1] == "yt-dlp" }?[0].lowercased()
        let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard let expected, expected == actual else {
            throw MediaError("The downloaded yt-dlp didn't match its published checksum, so Seal didn't use it.")
        }
    }

    // MARK: Files

    private nonisolated static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Seal/yt-dlp", isDirectory: true)
    }

    /// The downloaded yt-dlp to start with, if there is one.
    nonisolated static func installedFile() -> URL? {
        guard let name = UserDefaults.standard.string(forKey: "ytdlpUpdateFile") else { return nil }
        let url = folder.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Forgets the downloaded yt-dlp (it was older than the built-in one, or didn't load).
    nonisolated static func discardInstalled() {
        UserDefaults.standard.removeObject(forKey: "ytdlpUpdateFile")
        removeUpdates(except: nil)
    }

    private nonisolated static func removeUpdates(except keep: String?) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent != keep {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// yt-dlp versions are dates: 2026.11.23, sometimes with a fourth part.
    nonisolated static func isNewer(_ a: String, than b: String?) -> Bool {
        let x = a.split(separator: ".").compactMap { Int($0) }
        let y = (b ?? "").split(separator: ".").compactMap { Int($0) }
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }
}
