import SwiftUI

/// The sheet that takes one link from lookup to saved.
struct LinkFlowView: View {
    @Bindable var flow: LinkFlow
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                switch flow.phase {
                case .lookingUp: LookingUpView(url: flow.url)
                case .choosing:
                    if flow.info?.duration == nil {
                        QualityView(flow: flow)
                    } else {
                        PartView(flow: flow)
                    }
                case .working: ProgressStagesView(flow: flow)
                case .done: DoneView(flow: flow)
                case .failed: FailedView(flow: flow)
                }
            }
            .animation(.default, value: flow.phase)
            // On the root, not on PartView: the root stays while the phase changes, so
            // setting showQuality to false really pops the Quality page.
            .navigationDestination(isPresented: $flow.showQuality) {
                QualityView(flow: flow)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if flow.phase != .done {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", role: .cancel) {
                            if flow.phase == .working { flow.cancel() } else { dismiss() }
                        }
                    }
                }
            }
        }
        .interactiveDismissDisabled(flow.isBusy)
    }
}

// MARK: - Looking up

private struct LookingUpView: View {
    let url: String

    var body: some View {
        VStack(spacing: 16) {
            ProgressView().controlSize(.large)
            Text("Looking up the link")
                .font(.headline)
            Text(url)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
                .multilineTextAlignment(.center)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Seal")
    }
}

// MARK: - YouTube: quality

private struct QualityView: View {
    @Bindable var flow: LinkFlow

    var body: some View {
        if let info = flow.info {
            List {
                Section { VideoHeaderRow(info: info) }

                if info.duration != nil {
                    Section("Part") {
                        if flow.plannedParts.isEmpty {
                            Text("Full video")
                        } else {
                            ForEach(flow.plannedParts) { part in
                                LabeledContent(part.title ?? "Range", value: part.label)
                                    .monospacedDigit()
                            }
                        }
                    }
                }

                if info.audioTracks.count > 1 {
                    Section {
                        Picker(selection: $flow.audioTrackID) {
                            ForEach(info.audioTracks) { track in
                                Text(track.note.map { "\(track.label) · \($0)" } ?? track.label)
                                    .tag(Optional(track.id))
                            }
                        } label: {
                            Label("Language", systemImage: "waveform")
                        }
                        .pickerStyle(.menu)
                    } header: {
                        Text("Audio Track")
                    } footer: {
                        Text("This video has \(info.audioTracks.count) audio tracks. Seal uses the original unless you pick another.")
                    }
                }

                if !info.videos.isEmpty {
                    Section {
                        ForEach(info.videos.reversed()) { choice in
                            ChoiceRow(choice: choice, selected: flow.selected == choice) { flow.selected = choice }
                        }
                    } header: {
                        Text("Video")
                    } footer: {
                        Text(flow.plannedParts.count > 1
                             ? "Each part is saved to Photos as its own video. Sizes are for the whole download."
                             : "Saved to Photos. Sizes are for the whole download; ones this video doesn't have aren't shown.")
                    }
                }
                if let audio = info.audio {
                    Section {
                        ChoiceRow(choice: audio, selected: flow.selected == audio) { flow.selected = audio }
                    } header: {
                        Text("Audio only")
                    } footer: {
                        Text("Photos can't hold audio, so audio is saved to Files › Seal.")
                    }
                }
            }
            .navigationTitle("Quality")
            .safeAreaBar(edge: .bottom) {
                Button {
                    if let choice = flow.selected { Task { await flow.download(choice) } }
                } label: {
                    Label("Download", systemImage: "arrow.down")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .disabled(flow.selected == nil)
                .padding(.horizontal)
                .padding(.bottom, 8)
            }
        }
    }
}

private struct ChoiceRow: View {
    let choice: DownloadChoice
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                Label(choice.label, systemImage: choice.isAudio ? "music.note" : "film")
                Spacer()
                if choice.size > 0 {
                    Text("≈ " + ByteCountFormatter.string(fromByteCount: Int64(choice.size), countStyle: .file))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.tint)
                    .opacity(selected ? 1 : 0)
            }
            .contentShape(Rectangle())
        }
        .tint(.primary)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Progress

private struct ProgressStagesView: View {
    let flow: LinkFlow

    var body: some View {
        List {
            if let info = flow.info {
                Section { VideoHeaderRow(info: info) }
            }
            Section {
                ForEach(flow.stages, id: \.self) { stage in
                    StageRow(stage: stage, state: state(of: stage), flow: flow)
                }
            } footer: {
                Text("Keep Seal open until it finishes. iOS pauses downloads soon after you leave the app.")
            }
        }
        .navigationTitle(flow.info?.photoPost != nil ? "Photo Post" : flow.selected.map { "Downloading \($0.label)" } ?? "Downloading")
    }

    private func state(of stage: LinkFlow.Stage) -> StageRow.State {
        guard let current = flow.currentStage,
              let ci = flow.stages.firstIndex(of: current),
              let si = flow.stages.firstIndex(of: stage) else { return .done }
        return si < ci ? .done : si == ci ? .now : .waiting
    }
}

private struct StageRow: View {
    enum State { case waiting, now, done }
    let stage: LinkFlow.Stage
    let state: State
    let flow: LinkFlow

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Group {
                switch state {
                case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .now: ProgressView()
                case .waiting: Image(systemName: "circle").foregroundStyle(.tertiary)
                }
            }
            .font(.title3)
            .frame(width: 24, height: 24)

            VStack(alignment: .leading, spacing: 6) {
                Text(flow.title(of: stage))
                    .foregroundStyle(state == .waiting ? .secondary : .primary)
                if stage == .downloading, state == .now {
                    ProgressView(value: flow.fraction)
                    Text(detail)
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else if stage == .makingVideo, state == .now {
                    ProgressView(value: flow.cutFraction)
                    Text("\(Int((flow.cutFraction * 100).rounded()))%")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else if stage == .cutting, state == .now {
                    ProgressView(value: flow.cutFraction)
                    Text(cutDetail)
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private var cutDetail: String {
        let pct = "\(Int((flow.cutFraction * 100).rounded()))%"
        return flow.cutCount > 1 ? "Part \(flow.cutIndex + 1) of \(flow.cutCount) · \(pct)" : pct
    }

    private var detail: String {
        var parts = ["\(Int((flow.fraction * 100).rounded()))%"]
        if flow.speed > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(flow.speed), countStyle: .file) + "/s")
        }
        if let p = flow.partText { parts.append(p) }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Done

private struct DoneView: View {
    let flow: LinkFlow
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    private var isAudio: Bool { flow.savedRecords.first?.kind == .audio }
    private var count: Int { flow.savedRecords.count }

    var body: some View {
        List {
            Section {
                VStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 56))
                        .foregroundStyle(.green)
                        .symbolEffect(.bounce, value: flow.phase)
                    Text(title).font(.title2.bold())
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .listRowBackground(Color.clear)
                .accessibilityElement(children: .combine)
            }
            if !flow.savedRecords.isEmpty {
                Section {
                    ForEach(flow.savedRecords) { record in
                        DownloadRow(record: record, image: flow.savedThumbnails[record.id])
                    }
                }
            }
        }
        .sensoryFeedback(.success, trigger: flow.phase)
        .safeAreaBar(edge: .bottom) {
            VStack(spacing: 10) {
                if flow.savedRecords.count == 1, let record = flow.savedRecords.first, ClipJob.canSplit(record) {
                    Button {
                        model.startSplit(record)
                    } label: {
                        Label("Split into 1-Minute Parts", systemImage: "scissors")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glass)
                }
                Button {
                    openSaved()
                } label: {
                    Label(isAudio ? "Open Files" : "Open Photos", systemImage: isAudio ? "folder" : "photo.on.rectangle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                Button { dismiss() } label: {
                    Text("Done").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
            }
            .controlSize(.large)
            .padding(.horizontal)
            .padding(.bottom, 8)
        }
    }

    private var title: String {
        if flow.info?.photoPost != nil { return "Saved to Photos" }
        if isAudio { return count > 1 ? "Saved \(count) files to Files" : "Saved to Files" }
        return count > 1 ? "Saved \(count) videos to Photos" : "Saved to Photos"
    }

    private var subtitle: String {
        if let note = flow.doneNote {
            let place = flow.savedRecords.first?.inAlbum == true ? "In the “\(MediaTools.albumTitle)” album." : "In Recents."
            return "\(note) \(place)"
        }
        if isAudio { return "In Files › On My iPhone › Seal" }
        return flow.savedRecords.first?.inAlbum == true ? "In the “\(MediaTools.albumTitle)” album" : "In Recents"
    }

    private func openSaved() {
        let link = isAudio ? "shareddocuments://" + MediaTools.documentsFolder.path : "photos-redirect://"
        if let url = URL(string: link) { openURL(url) }
    }
}

// MARK: - Failed

private struct FailedView: View {
    let flow: LinkFlow
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ContentUnavailableView {
            Label("Couldn't download", systemImage: "exclamationmark.triangle")
        } description: {
            Text(flow.errorMessage ?? "Something went wrong.")
                .textSelection(.enabled)
        } actions: {
            Button("Try Again") { Task { await flow.retry() } }
                .buttonStyle(.glassProminent)
            Button("Close") { dismiss() }
                .buttonStyle(.glass)
        }
        .navigationTitle(flow.info?.siteName ?? "Seal")
    }
}
