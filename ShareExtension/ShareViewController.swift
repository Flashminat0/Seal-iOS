import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Share sheet entry: takes the shared link and hands it to the Seal app.
///
/// Extensions can't call UIApplication.shared, so the app is opened by finding the
/// UIApplication object in the responder chain and calling openURL:options:completionHandler:
/// through the Objective-C runtime. If that fails, the link is copied so the app can offer it.
final class ShareViewController: UIViewController {
    private let state = ShareState()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        let host = UIHostingController(rootView: ShareCard(state: state, done: { [weak self] in self?.finish() }))
        host.view.backgroundColor = .clear
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        Task { await handOff() }
    }

    private func handOff() async {
        guard let link = await sharedLink() else {
            state.phase = .noLink
            return
        }
        var components = URLComponents()
        components.scheme = "seal"
        components.host = "open"
        components.queryItems = [URLQueryItem(name: "url", value: link)]
        guard let sealURL = components.url else { state.phase = .noLink; return }

        if await openContainingApp(sealURL) {
            finish()
        } else {
            UIPasteboard.general.string = link
            state.phase = .copied
        }
    }

    private func finish() {
        extensionContext?.completeRequest(returningItems: nil)
    }

    // MARK: Reading the shared item

    private func sharedLink() async -> String? {
        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        for item in items {
            for provider in item.attachments ?? [] {
                if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
                   let url = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier) as? URL,
                   let s = url.scheme?.lowercased(), s == "http" || s == "https" {
                    return url.absoluteString
                }
                if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
                   let text = try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) as? String,
                   let link = Self.firstLink(in: text) {
                    return link
                }
            }
            if let text = item.attributedContentText?.string, let link = Self.firstLink(in: text) {
                return link
            }
        }
        return nil
    }

    private static func firstLink(in text: String) -> String? {
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        let range = NSRange(text.startIndex..., in: text)
        return detector?.matches(in: text, range: range)
            .compactMap(\.url)
            .first { ["http", "https"].contains($0.scheme?.lowercased() ?? "") }?
            .absoluteString
    }

    // MARK: Opening Seal

    private func openContainingApp(_ url: URL) async -> Bool {
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        var responder: UIResponder? = self
        while let current = responder {
            if current is UIApplication, current.responds(to: selector) {
                typealias OpenURL = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, (@convention(block) (Bool) -> Void)?) -> Void
                let open = unsafeBitCast(current.method(for: selector), to: OpenURL.self)
                return await withCheckedContinuation { cont in
                    open(current, selector, url as NSURL, NSDictionary()) { ok in cont.resume(returning: ok) }
                }
            }
            responder = current.next
        }
        return false
    }
}

@MainActor @Observable
final class ShareState {
    enum Phase { case opening, copied, noLink }
    var phase: Phase = .opening
}

private struct ShareCard: View {
    let state: ShareState
    let done: () -> Void

    var body: some View {
        VStack {
            Spacer()
            VStack(spacing: 14) {
                switch state.phase {
                case .opening:
                    ProgressView()
                    Text("Opening in Seal").font(.headline)
                case .copied:
                    Image(systemName: "doc.on.clipboard").font(.largeTitle).foregroundStyle(.tint)
                    Text("Link copied").font(.headline)
                    Text("Open Seal and tap Paste to download it.")
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                    Button("Done", action: done).buttonStyle(.glassProminent)
                case .noLink:
                    Image(systemName: "link.badge.plus").font(.largeTitle).foregroundStyle(.secondary)
                    Text("No link found").font(.headline)
                    Text("Seal can download YouTube and Instagram links.")
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                    Button("Close", action: done).buttonStyle(.glass)
                }
            }
            .padding(24)
            .frame(maxWidth: 340)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            .padding()
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.25))
    }
}
