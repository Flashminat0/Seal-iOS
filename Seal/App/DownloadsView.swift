import SwiftUI

/// Downloads tab: paste a link, and see what Seal saved.
struct DownloadsView: View {
    @Environment(AppModel.self) private var model
    @State private var typed = ""
    @FocusState private var fieldFocused: Bool
    @State private var editMode: EditMode = .inactive
    @State private var selection: Set<DownloadRecord.ID> = []
    @State private var confirmDelete: [DownloadRecord] = []
    @State private var deleteError: String?
    @State private var viewing: DownloadRecord?

    private var isEditing: Bool { editMode.isEditing }

    var body: some View {
        NavigationStack {
            List(selection: $selection) {
                if !isEditing {
                Section {
                    HStack(spacing: 10) {
                        TextField("YouTube or Instagram link", text: $typed)
                            .textContentType(.URL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.go)
                            .focused($fieldFocused)
                            .onSubmit(submitTyped)
                        PasteButton(payloadType: String.self) { strings in
                            guard let text = strings.first else { return }
                            Task { @MainActor in
                                fieldFocused = false
                                model.open(link: text)
                            }
                        }
                        .labelStyle(.titleAndIcon)
                        .buttonBorderShape(.capsule)
                    }
                } footer: {
                    Text(model.clipboardHasLink
                         ? "There's a link on your clipboard. Tap Paste to download it."
                         : "Or share a video or post to Seal from the YouTube or Instagram app.")
                }
                }

                if model.store.records.isEmpty {
                    Section {
                        ContentUnavailableView {
                            Label("No downloads yet", systemImage: "arrow.down.circle")
                        } description: {
                            Text("Videos you download are saved to Photos, and audio to Files. They'll also be listed here.")
                        }
                    }
                    .listRowBackground(Color.clear)
                } else {
                    Section("Recent") {
                        ForEach(model.store.records) { record in
                            Group {
                                if isEditing {
                                    DownloadRow(record: record, image: model.store.thumbnail(for: record))
                                } else {
                                    Button { viewing = record } label: {
                                        DownloadRow(record: record, image: model.store.thumbnail(for: record))
                                    }
                                    .tint(.primary)
                                }
                            }
                            // Left side: make new clips. Right side: delete.
                            .swipeActions(edge: .leading, allowsFullSwipe: false) {
                                if ClipJob.canCut(record) {
                                    Button("Cut", systemImage: "timeline.selection") { model.startCut(record) }
                                        .tint(.orange)
                                }
                                if ClipJob.canSplit(record) {
                                    Button("Split", systemImage: "scissors") { model.startSplit(record) }
                                        .tint(.indigo)
                                }
                            }
                            .swipeActions(edge: .trailing) {
                                Button("Delete", systemImage: "trash", role: .destructive) {
                                    requestDelete([record])
                                }
                            }
                            .contextMenu {
                                Button("Download Again", systemImage: "arrow.down.circle") {
                                    model.open(link: record.sourceURL)
                                }
                                Button("Copy Link", systemImage: "link") {
                                    UIPasteboard.general.string = record.sourceURL
                                }
                                if ClipJob.canCut(record) {
                                    Button("Cut…", systemImage: "timeline.selection") {
                                        model.startCut(record)
                                    }
                                }
                                if ClipJob.canSplit(record) {
                                    Button("Split into 1-Minute Parts", systemImage: "scissors") {
                                        model.startSplit(record)
                                    }
                                }
                                Divider()
                                Button("Remove from List Only", systemImage: "minus.circle") {
                                    model.store.remove([record])
                                }
                                Button(record.kind == .audio ? "Delete from Files" : "Delete from Photos",
                                       systemImage: "trash", role: .destructive) {
                                    requestDelete([record])
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Seal")
            // One header bar: Seal's mark and name on the left, Select on the right.
            .navigationBarTitleDisplayMode(.inline)
            .environment(\.editMode, $editMode)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    if isEditing {
                        Text(selection.isEmpty ? "Select Items" : "\(selection.count) Selected")
                            .font(.headline)
                    } else {
                        // The name is on the left; keep the centre clear.
                        Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)
                    }
                }
                if !isEditing {
                    ToolbarItem(placement: .topBarLeading) {
                        SealBrand()
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
                if !model.store.records.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(isEditing ? "Done" : "Select") {
                            withAnimation {
                                editMode = isEditing ? .inactive : .active
                                selection.removeAll()
                            }
                        }
                    }
                }
                if isEditing {
                    ToolbarItem(placement: .topBarLeading) {
                        let all = Set(model.store.records.map(\.id))
                        Button(selection == all ? "Deselect All" : "Select All") {
                            selection = selection == all ? [] : all
                        }
                    }
                    ToolbarItem(placement: .bottomBar) {
                        Button(role: .destructive) {
                            requestDelete(model.store.records.filter { selection.contains($0.id) })
                        } label: {
                            Text(selection.isEmpty ? "Delete" : "Delete \(selection.count)")
                        }
                        .tint(.red)
                        .disabled(selection.isEmpty)
                        // Attached to the button so the dialog grows out of it.
                        .modifier(deleteDialog(when: isEditing))
                    }
                }
            }
            .toolbarVisibility(isEditing ? .hidden : .visible, for: .tabBar)
            .modifier(deleteDialog(when: !isEditing))
            .alert("Couldn't delete", isPresented: Binding(
                get: { deleteError != nil }, set: { if !$0 { deleteError = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(deleteError ?? "")
            }
            .fullScreenCover(item: $viewing) { record in
                MediaViewer(record: record)
            }
            .onChange(of: model.store.records) { _, records in
                // Deleted in Photos or Files while open: close it.
                if let open = viewing, !records.contains(where: { $0.id == open.id }) { viewing = nil }
            }
            .onChange(of: model.store.records.isEmpty) { _, empty in
                if empty { editMode = .inactive; selection.removeAll() }
            }
        }
    }

    // MARK: Deleting

    /// Videos get iOS's own Photos confirmation, so only audio needs Seal to ask first.
    private func requestDelete(_ items: [DownloadRecord]) {
        guard !items.isEmpty else { return }
        if items.contains(where: { $0.kind == .audio }) {
            confirmDelete = items
        } else {
            Task { await performDelete(items) }
        }
    }

    private func performDelete(_ items: [DownloadRecord]) async {
        do {
            if try await model.store.delete(items) {
                selection.subtract(items.map(\.id))
                if model.store.records.isEmpty || selection.isEmpty { withAnimation { editMode = .inactive } }
            }
        } catch {
            deleteError = error.localizedDescription
        }
    }

    private func deleteDialog(when active: Bool) -> DeleteDialog {
        DeleteDialog(
            isPresented: Binding(get: { active && !confirmDelete.isEmpty },
                                 set: { if !$0 { confirmDelete = [] } }),
            title: confirmTitle, message: confirmMessage
        ) {
            let items = confirmDelete
            confirmDelete = []
            Task { await performDelete(items) }
        }
    }

    private var confirmTitle: String {
        confirmDelete.count == 1 ? "Delete “\(confirmDelete[0].title)”?" : "Delete \(confirmDelete.count) downloads?"
    }

    private var confirmMessage: String {
        let audio = confirmDelete.filter { $0.kind == .audio }.count
        let video = confirmDelete.count - audio
        var lines: [String] = []
        if audio > 0 { lines.append(audio == 1 ? "The audio file is deleted from Files. This can't be undone." : "\(audio) audio files are deleted from Files. This can't be undone.") }
        if video > 0 { lines.append("Videos move to Recently Deleted in Photos.") }
        return lines.joined(separator: " ")
    }

    private func submitTyped() {
        let text = typed
        guard AppModel.extractLink(text) != nil else { return }
        typed = ""
        model.open(link: text)
    }

}

struct DownloadRow: View {
    let record: DownloadRecord
    let image: UIImage?

    var body: some View {
        HStack(spacing: 12) {
            Thumbnail(image: image, isAudio: record.kind == .audio)
                .frame(width: 72, height: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.title)
                    .font(.body)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Text(record.subtitle)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Text(record.date, format: .relative(presentation: .named, unitsStyle: .abbreviated))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint(record.kind == .photos ? "Shows the photos" : "Plays it")
    }
}

struct Thumbnail: View {
    let image: UIImage?
    var isAudio = false

    var body: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color(.tertiarySystemFill))
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: isAudio ? "music.note" : "film")
                        .foregroundStyle(.secondary)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(alignment: .bottomTrailing) {
                if isAudio, image != nil {
                    Image(systemName: "music.note")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(3)
                        .background(.black.opacity(0.55), in: Circle())
                        .padding(3)
                }
            }
            .accessibilityHidden(true)
    }
}

/// Seal's own "Delete?" confirmation, used when audio files are involved.
private struct DeleteDialog: ViewModifier {
    @Binding var isPresented: Bool
    let title: String
    let message: String
    let confirm: () -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog(title, isPresented: $isPresented, titleVisibility: .visible) {
            Button("Delete", role: .destructive, action: confirm)
        } message: {
            Text(message)
        }
    }
}

/// Seal's mark and name, shown at the top left of the Downloads tab.
private struct SealBrand: View {
    var body: some View {
        HStack(spacing: 8) {
            Image("SealGlyph")
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 30, height: 30)
                .foregroundStyle(.primary)
            Text("Seal")
                .font(.title2.weight(.bold))
                .foregroundStyle(.primary)
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Seal")
        .accessibilityAddTraits(.isHeader)
    }
}
