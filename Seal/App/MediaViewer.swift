import AVKit
import Photos
import SwiftUI

/// Opens a download inside Seal: plays a video or audio file, or swipes through a post's photos.
struct MediaViewer: View {
    let record: DownloadRecord
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var content: Content = .loading
    @State private var page = 0

    private enum Content {
        case loading
        case player(AVPlayer)
        case photos([UIImage])
        case missing(String)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                switch content {
                case .loading:
                    ProgressView().controlSize(.large).tint(.white)
                case .player(let player):
                    VideoPlayer(player: player) {
                        if record.kind == .audio { artwork }
                    }
                        .onAppear { player.play() }
                        .onDisappear { player.pause() }
                case .photos(let images):
                    TabView(selection: $page) {
                        ForEach(images.indices, id: \.self) { i in
                            Image(uiImage: images[i])
                                .resizable()
                                .scaledToFit()
                                .accessibilityLabel("Photo \(i + 1) of \(images.count)")
                                .tag(i)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: images.count > 1 ? .always : .never))
                case .missing(let text):
                    ContentUnavailableView {
                        Label("Can't Open", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(text)
                    }
                    .foregroundStyle(.white)
                }
            }
            .navigationTitle(record.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu("More", systemImage: "ellipsis") {
                        if record.kind == .audio {
                            Button("Show in Files", systemImage: "folder") { showInFiles() }
                        } else {
                            Button("Open Photos", systemImage: "photo.on.rectangle") {
                                if let url = URL(string: "photos-redirect://") { openURL(url) }
                            }
                        }
                        Button("Copy Link", systemImage: "link") { UIPasteboard.general.string = record.sourceURL }
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .task { await load() }
    }

    /// Covers the player's blank picture for audio with the download's thumbnail.
    private var artwork: some View {
        ZStack {
            Color.black
            if let image = model.store.thumbnail(for: record) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .padding(32)
            } else {
                Image(systemName: "music.note")
                    .font(.system(size: 80))
                    .foregroundStyle(.secondary)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func showInFiles() {
        if let url = URL(string: "shareddocuments://" + MediaTools.documentsFolder.path) { openURL(url) }
    }

    private func load() async {
        do {
            switch record.kind {
            case .audio:
                guard let name = record.fileName else { throw MediaError("This audio file can't be found.") }
                let file = MediaTools.documentsFolder.appendingPathComponent(name)
                guard FileManager.default.fileExists(atPath: file.path) else {
                    throw MediaError("This audio file was deleted from Files.")
                }
                content = .player(AVPlayer(url: file))
            case .video:
                guard let id = record.assetID else { throw MediaError("This video wasn't saved to Photos.") }
                let asset = try await MediaTools.videoFromPhotos(assetID: id)
                content = .player(AVPlayer(playerItem: AVPlayerItem(asset: asset)))
            case .photos:
                let images = await MediaTools.imagesFromPhotos(assetIDs: record.photoAssetIDs ?? [])
                guard !images.isEmpty else { throw MediaError("These photos aren't in Photos any more.") }
                content = .photos(images)
            }
        } catch {
            content = .missing(error.localizedDescription)
            model.store.pruneMissing()
        }
    }
}
