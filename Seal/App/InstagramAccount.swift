import Foundation
import Observation
import Security
import SwiftUI
import WebKit

/// Seal's Instagram sign-in. Instagram only includes a photo post's song for signed-in
/// accounts, so Seal can keep a sign-in (its cookies) on this iPhone and
/// hand it to yt-dlp. Nothing leaves the phone except Instagram's own requests.
@MainActor @Observable
final class InstagramAccount {
    private(set) var isSignedIn = InstagramAccount.storedCookies().contains { $0["name"] as? String == "sessionid" }
    private(set) var userID: String? = InstagramAccount.storedCookies().first { $0["name"] as? String == "ds_user_id" }?["value"] as? String

    /// Saves the cookies from a finished sign-in and gives them to yt-dlp.
    func signIn(with cookies: [HTTPCookie]) async {
        let list = cookies
            .filter { $0.domain.hasSuffix("instagram.com") }
            .map { c -> [String: Any] in
                var d: [String: Any] = ["name": c.name, "value": c.value, "domain": c.domain,
                                        "path": c.path, "secure": c.isSecure]
                if let e = c.expiresDate { d["expires"] = Int(e.timeIntervalSince1970) }
                return d
            }
        Self.save(list)
        print("[Seal] Instagram sign-in saved: \(list.count) cookies, session \(list.contains { $0["name"] as? String == "sessionid" })")
        isSignedIn = list.contains { $0["name"] as? String == "sessionid" }
        userID = list.first { $0["name"] as? String == "ds_user_id" }?["value"] as? String
        await Self.pushToPython()
    }

    func signOut() async {
        Self.save([])
        isSignedIn = false
        userID = nil
        await Self.pushToPython()
    }

    /// Gives the stored sign-in (or none) to the Python side. Safe to call before Python starts.
    nonisolated static func pushToPython() async {
        guard (try? await PythonRuntime.shared.start()) != nil else { return }   // start() pushes it too
        _ = try? await PythonRuntime.shared.call("set_cookies", ["cookies": storedCookies()])
    }

    // MARK: Storage

    /// A file in Seal's own Application Support folder, locked until the phone is first
    /// unlocked and left out of backups. (Not the Keychain: with some signing setups the
    /// app's Keychain access group isn't its own, and saving there fails.)
    private nonisolated static var file: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Seal/instagram.json")
    }

    nonisolated static func storedCookies() -> [[String: Any]] {
        guard let data = try? Data(contentsOf: file),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return list
    }

    private nonisolated static func save(_ cookies: [[String: Any]]) {
        removeOldKeychainItem()
        guard !cookies.isEmpty, let data = try? JSONSerialization.data(withJSONObject: cookies) else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var url = file
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? url.setResourceValues(values)
        } catch {
            print("[Seal] ERROR saving Instagram sign-in: \(error.localizedDescription)")
        }
    }

    /// Seal 0.2's first build tried the Keychain; make sure nothing is left there.
    private nonisolated static func removeOldKeychainItem() {
        SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.flashminat0.seal.instagram",
        ] as CFDictionary)
    }
}

/// Instagram's own sign-in page, in a private web view that keeps nothing afterwards.
/// Closes itself as soon as Instagram sets the session cookie.
struct InstagramSignInView: View {
    let account: InstagramAccount
    @Environment(\.dismiss) private var dismiss
    @State private var loading = true

    var body: some View {
        NavigationStack {
            InstagramWebView(loading: $loading) { cookies in
                Task {
                    await account.signIn(with: cookies)
                    dismiss()
                }
            }
            .ignoresSafeArea(edges: .bottom)
            .overlay {
                if loading { ProgressView().controlSize(.large) }
            }
            .navigationTitle("Sign In to Instagram")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }
                }
            }
        }
    }
}

private struct InstagramWebView: UIViewRepresentable {
    @Binding var loading: Bool
    let onSignedIn: ([HTTPCookie]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        config.websiteDataStore.httpCookieStore.add(context.coordinator)
        context.coordinator.store = config.websiteDataStore.httpCookieStore
        web.load(URLRequest(url: URL(string: "https://www.instagram.com/accounts/login/")!))
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        coordinator.store?.remove(coordinator)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKHTTPCookieStoreObserver {
        let parent: InstagramWebView
        weak var store: WKHTTPCookieStore?
        private var done = false

        init(_ parent: InstagramWebView) { self.parent = parent }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.loading = false
            check()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            parent.loading = false
        }

        func cookiesDidChange(in cookieStore: WKHTTPCookieStore) { check() }

        private func check() {
            guard !done, let store else { return }
            store.getAllCookies { [weak self] cookies in
                guard let self, !self.done else { return }
                let session = cookies.first { $0.name == "sessionid" && $0.domain.hasSuffix("instagram.com") && !$0.value.isEmpty }
                guard session != nil else { return }
                self.done = true
                self.parent.onSignedIn(cookies)
            }
        }
    }
}
