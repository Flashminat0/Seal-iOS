import Foundation

/// Owns the embedded Python interpreter and calls into `seal_bridge.py`.
///
/// Every bridge function takes one JSON object and returns one. Calls block a thread while
/// Python runs (a download can take minutes), so they run on a dedicated dispatch queue
/// thread rather than Swift's cooperative pool.
final class PythonRuntime: @unchecked Sendable {
    static let shared = PythonRuntime()

    struct BridgeError: LocalizedError {
        let message: String
        var cancelled = false
        var errorDescription: String? { message }
    }

    private let startLock = NSLock()
    private var setupResult: [String: Any]?

    private var bundleApp: URL { Bundle.main.bundleURL.appendingPathComponent("app") }

    /// The yt-dlp that ships inside Seal.
    var builtinYtdlp: URL { bundleApp.appendingPathComponent("yt-dlp.zip") }

    private var cacheDir: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("yt-dlp", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Starts Python and imports yt-dlp. Returns the versions reported by `setup`.
    func start() async throws -> [String: Any] {
        try await runBlocking { [self] in
            startLock.lock(); defer { startLock.unlock() }
            if let setupResult { return setupResult }

            let home = Bundle.main.bundleURL.appendingPathComponent("python").path
            if let err = seal_py_start(home, bundleApp.path) {
                defer { free(err) }
                throw BridgeError(message: String(cString: err))
            }
            var args: [String: Any] = [
                "ytdlp_path": builtinYtdlp.path,
                "app_path": bundleApp.path,
                "cache_dir": cacheDir.path,
                "cert_file": bundleApp.appendingPathComponent("cacert.pem").path,
            ]
            // A yt-dlp downloaded by the updater is used when it is newer than the built-in one.
            if let update = YtdlpUpdater.installedFile() { args["update_path"] = update.path }
            let result = try callSync("setup", args)
            if result["update_stale"] as? Bool == true || result["update_error"] != nil {
                if let e = result["update_error"] { NSLog("[Seal] downloaded yt-dlp didn't load: %@", "\(e)") }
                YtdlpUpdater.discardInstalled()
            }
            setupResult = result
            // Seal's Instagram sign-in, if there is one, before any link is looked up.
            _ = try? callSync("set_cookies", ["cookies": InstagramAccount.storedCookies()])
            return result
        }
    }

    func call(_ function: String, _ args: [String: Any] = [:]) async throws -> [String: Any] {
        try await runBlocking { [self] in try callSync(function, args) }
    }

    private func callSync(_ function: String, _ args: [String: Any]) throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: args)
        let json = String(decoding: data, as: UTF8.self)
        guard let raw = seal_py_call(function, json) else {
            throw BridgeError(message: "No reply from Python for \(function)")
        }
        defer { free(raw) }
        let reply = String(cString: raw)
        guard let obj = try JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any] else {
            throw BridgeError(message: "Unreadable reply from \(function): \(reply.prefix(200))")
        }
        if let message = obj["error"] as? String {
            if let trace = obj["trace"] as? String { NSLog("[Seal] %@ failed:\n%@", function, trace) }
            throw BridgeError(message: message, cancelled: obj["cancelled"] as? Bool ?? false)
        }
        return obj
    }

    private func runBlocking<T>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            Thread.detachNewThread {
                do { cont.resume(returning: try work()) } catch { cont.resume(throwing: error) }
            }
        }
    }
}
