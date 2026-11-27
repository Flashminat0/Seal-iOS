import Foundation
import Observation
import UIKit

/// App-wide state: the engine, the download history and the link flow being shown.
@MainActor @Observable
final class AppModel {
    enum Engine: Equatable {
        case starting
        case ready(ytdlp: String, python: String)
        case failed(String)
    }

    let store = DownloadStore()
    let instagram = InstagramAccount()
    let updater = YtdlpUpdater()
    var engine: Engine = .starting
    var flow: LinkFlow?
    var clipJob: ClipJob?
    var clipboardHasLink = false
    private var splitAfterFlow: DownloadRecord?
    private var queued: (url: String, choice: String?, ranges: [ClipRange])?

    func startEngine() async {
        do {
            let r = try await PythonRuntime.shared.start()
            let yt = r["ytdlp_version"] as? String ?? "?", py = r["python_version"] as? String ?? "?"
            engine = .ready(ytdlp: yt, python: py)
            updater.engineStarted(r)
            updater.onFinished = { [weak self] in self?.startQueued() }
            print("[Seal] engine ready, yt-dlp \(yt)\(updater.usingUpdate ? " (updated)" : ""), Python \(py), \(r["platform"] ?? "?")")
            Task { await updater.check(automatic: true) }
        } catch {
            engine = .failed(error.localizedDescription)
            print("[Seal] ERROR engine \(error.localizedDescription)")
        }
    }

    /// Opens the download sheet for a link. While a download is running, the new link waits.
    func open(link raw: String, choice: String? = nil, ranges: [ClipRange] = []) {
        guard let link = Self.extractLink(raw) else { return }
        // While a download runs or yt-dlp is being swapped, the new link waits.
        if (flow?.isBusy ?? false) || updater.isBusy {
            queued = (link, choice, ranges)
            return
        }
        let flow = LinkFlow(url: link, autoChoice: choice, autoRanges: ranges, store: store)
        self.flow = flow
        Task { await flow.start() }
    }

    /// Called when the sheet goes away; starts any link that arrived meanwhile.
    func flowDismissed() {
        if let flow, flow.isBusy { flow.cancel() }
        flow = nil
        if let record = splitAfterFlow {
            splitAfterFlow = nil
            startSplit(record)
            return
        }
        startQueued()
    }

    /// Starts a link that arrived while Seal was busy.
    func startQueued() {
        guard flow == nil, !updater.isBusy, let q = queued else { return }
        queued = nil
        open(link: q.url, choice: q.choice, ranges: q.ranges)
    }

    /// Opens the 1-minute split sheet for a saved video or audio file.
    func startSplit(_ record: DownloadRecord, run: Bool = false) {
        guard flow == nil else {          // from the Done screen: close the download sheet first
            splitAfterFlow = record
            flow = nil
            return
        }
        let job = ClipJob(mode: .split, record: record, store: store)
        clipJob = job
        if run { job.start() }
    }

    /// Opens the Cut sheet: pick ranges of something already downloaded.
    func startCut(_ record: DownloadRecord, ranges: [ClipRange] = [], run: Bool = false) {
        let job = ClipJob(mode: .cut, record: record, store: store)
        if !ranges.isEmpty { job.parts = ranges }
        clipJob = job
        if run { job.start() }
    }

    /// seal://open?url=<link>[&choice=720p|audio|original][&ranges=1:00-2:30,3:00-3:20]
    func handle(_ url: URL) {
        // Test hooks on the newest eligible download:
        //   seal://split[?run=1]                       1-minute parts
        //   seal://cut?ranges=0:10-0:40[&run=1]        cut ranges
        if url.scheme == "seal", url.host == "split" || url.host == "cut" {
            let run = url.query?.contains("run=1") == true
            if url.host == "split" {
                if let record = store.records.first(where: ClipJob.canSplit) { startSplit(record, run: run) }
            } else if let record = store.records.first(where: ClipJob.canCut) {
                let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                startCut(record, ranges: Self.parseRanges(items.first { $0.name == "ranges" }?.value), run: run)
            }
            return
        }
        guard url.scheme == "seal",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let target = items.first(where: { $0.name == "url" })?.value else { return }
        let ranges = Self.parseRanges(items.first(where: { $0.name == "ranges" })?.value)
        open(link: target, choice: items.first(where: { $0.name == "choice" })?.value, ranges: ranges)
    }

    /// "1:00-2:30,3:00-3:20" → ranges.
    static func parseRanges(_ text: String?) -> [ClipRange] {
        (text ?? "").split(separator: ",").compactMap { pair -> ClipRange? in
            let ends = pair.split(separator: "-").map(String.init)
            guard ends.count == 2, let a = TimeText.seconds(ends[0]), let b = TimeText.seconds(ends[1]) else { return nil }
            return ClipRange(start: a, end: b)
        }
    }

    func refreshClipboard() {
        // Checking patterns doesn't read the clipboard, so it shows no paste prompt.
        UIPasteboard.general.detectPatterns(for: [\.probableWebURL]) { result in
            let found = (try? result.get())?.contains(\.probableWebURL) ?? false
            Task { @MainActor in self.clipboardHasLink = found }
        }
    }

    /// Finds the first http(s) link in shared or pasted text.
    static func extractLink(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let u = URL(string: trimmed), let s = u.scheme?.lowercased(), s == "http" || s == "https" { return trimmed }
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        let match = detector?.matches(in: trimmed, range: range).first { m in
            guard let s = m.url?.scheme?.lowercased() else { return false }
            return s == "http" || s == "https"
        }
        return match?.url?.absoluteString
    }
}
