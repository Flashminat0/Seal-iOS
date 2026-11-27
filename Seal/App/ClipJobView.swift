import SwiftUI

/// The Cut and Split sheet for something already downloaded: shows the parts (Split) or the
/// ranges to keep (Cut), makes the clips, and saves them next to the original.
struct ClipJobView: View {
    @Bindable var job: ClipJob
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(AppModel.self) private var model

    private var editing: Bool { job.mode == .cut && (job.phase == .ready || job.phase == .failed) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        Thumbnail(image: model.store.thumbnail(for: job.record), isAudio: job.isAudio)
                            .frame(width: 80, height: 45)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(job.record.title).font(.headline).lineLimit(2)
                            Text("\(job.record.quality) · \(DownloadRecord.clock(job.total))")
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }

                if editing {
                    ForEach($job.parts) { $range in
                        Section {
                            RangeEditor(range: $range, total: max(job.total, 1), chapters: [])
                        } header: {
                            HStack {
                                Text(job.parts.count > 1 ? "Clip \(number(of: range))" : "Clip")
                                Spacer()
                                if job.parts.count > 1 {
                                    Button("Remove", role: .destructive) {
                                        withAnimation { job.removeRange(range) }
                                    }
                                    .font(.footnote)
                                    .textCase(nil)
                                }
                            }
                        } footer: {
                            if !range.isValid(maxEnd: job.total) {
                                Text("The end has to be at least 1 second after the start.")
                                    .foregroundStyle(.red)
                            }
                        }
                    }
                    Section {
                        Button {
                            withAnimation { job.addRange() }
                        } label: {
                            Label("Add Another Clip", systemImage: "plus.circle")
                        }
                    } footer: {
                        Text(footer)
                    }
                } else {
                    Section {
                        ForEach(Array(job.parts.enumerated()), id: \.element.id) { i, part in
                            PartRow(title: job.mode == .split ? "Part \(i + 1)" : "Clip \(i + 1)", part: part,
                                    state: state(of: i), fraction: partFraction(i))
                        }
                    } footer: {
                        Text(footer)
                    }
                }

                if let error = job.errorMessage {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if job.phase != .done {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", role: .cancel) {
                            if job.phase == .working { job.cancel() } else { dismiss() }
                        }
                    }
                }
            }
            .safeAreaBar(edge: .bottom) { bottomButtons }
            .sensoryFeedback(.success, trigger: job.phase == .done)
        }
        .presentationDetents(job.mode == .cut ? [.large] : [.fraction(0.75), .large])
        .interactiveDismissDisabled(job.phase == .working)
    }

    private var title: String {
        if job.phase == .done { return "Saved" }
        return job.mode == .split ? "Split into Parts" : "Cut"
    }

    private var destination: String { job.isAudio ? "Files" : "Photos" }

    @ViewBuilder private var bottomButtons: some View {
        VStack(spacing: 10) {
            switch job.phase {
            case .ready, .failed:
                let n = job.validParts.count
                Button {
                    job.start()
                } label: {
                    Text(job.phase == .failed ? "Try Again"
                         : n == 1 ? "Save 1 Clip" : "Save \(n) \(job.mode == .split ? "Videos" : "Clips")")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .disabled(n == 0 || (job.mode == .split && n < 2))
            case .working:
                Button {} label: {
                    Label("Saving \(job.index + 1) of \(job.validParts.count)", systemImage: "scissors")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .disabled(true)
            case .done:
                Button {
                    let link = job.isAudio ? "shareddocuments://" + MediaTools.documentsFolder.path : "photos-redirect://"
                    if let url = URL(string: link) { openURL(url) }
                } label: {
                    Label("Open \(destination)", systemImage: job.isAudio ? "folder" : "photo.on.rectangle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                Button { dismiss() } label: {
                    Text("Done").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
            }
        }
        .controlSize(.large)
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    private var footer: String {
        if job.phase == .done {
            let n = job.savedRecords.count
            return "Saved \(n) \(n == 1 ? "clip" : "clips") to \(destination). The original is still there."
        }
        switch job.mode {
        case .split:
            return "Each part is saved to \(destination) as its own \(job.isAudio ? "file" : "video, short enough for a WhatsApp status"). The original stays."
        case .cut:
            return "Each clip is saved to \(destination) as its own \(job.isAudio ? "file" : "video"), exactly this long. The original stays."
        }
    }

    private func number(of range: ClipRange) -> Int {
        (job.parts.firstIndex { $0.id == range.id } ?? 0) + 1
    }

    private func state(of i: Int) -> PartRow.State {
        switch job.phase {
        case .done: return i < job.savedRecords.count ? .done : .waiting
        case .working: return i < job.index ? .done : i == job.index ? .now : .waiting
        default: return .waiting
        }
    }

    private func partFraction(_ i: Int) -> Double {
        let n = Double(max(job.validParts.count, 1))
        return min(1, max(0, job.fraction * n - Double(i)))
    }
}

private struct PartRow: View {
    enum State { case waiting, now, done }
    let title: String
    let part: ClipRange
    let state: State
    let fraction: Double

    var body: some View {
        HStack(spacing: 12) {
            Group {
                switch state {
                case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .now: ProgressView()
                case .waiting: Image(systemName: "film").foregroundStyle(.tint)
                }
            }
            .font(.title3)
            .frame(width: 26)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(title)
                    Spacer()
                    Text(part.label)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                if state == .now {
                    ProgressView(value: fraction)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(state == .done ? "Saved" : state == .now ? "Saving" : "")
    }
}
