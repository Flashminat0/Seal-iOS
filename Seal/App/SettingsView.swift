import Photos
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var photosStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var showSignIn = false
    @State private var confirmSignOut = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    switch model.engine {
                    case .starting:
                        LabeledContent("yt-dlp") { ProgressView() }
                    case .ready(_, let python):
                        YtdlpRows(updater: model.updater)
                        LabeledContent("Python", value: python)
                    case .failed(let message):
                        LabeledContent("yt-dlp", value: "Didn't start")
                        Text(message).font(.footnote).foregroundStyle(.red)
                    }
                    LabeledContent("Video engine") {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("Apple AVFoundation")
                            Text("Built in · iOS \(UIDevice.current.systemVersion)")
                                .font(.footnote)
                        }
                    }
                } header: {
                    Text("Components")
                } footer: {
                    Text("yt-dlp reads YouTube and Instagram links. When a site changes and downloads stop working, a yt-dlp update usually fixes it. Updates come from yt-dlp's releases on GitHub and are checked against their published checksums. The video engine updates with iOS.")
                }

                Section {
                    if model.instagram.isSignedIn {
                        LabeledContent {
                            Text("Signed In")
                        } label: {
                            Label("Instagram", systemImage: "person.crop.circle.badge.checkmark")
                        }
                        Button("Sign Out", role: .destructive) { confirmSignOut = true }
                            .confirmationDialog("Sign out of Instagram?", isPresented: $confirmSignOut, titleVisibility: .visible) {
                                Button("Sign Out", role: .destructive) { Task { await model.instagram.signOut() } }
                            } message: {
                                Text("Photo posts will download without their song.")
                            }
                    } else {
                        Button {
                            showSignIn = true
                        } label: {
                            Label("Sign In to Instagram", systemImage: "person.crop.circle")
                        }
                    }
                } header: {
                    Text("Instagram")
                } footer: {
                    Text("Instagram only includes the song of a photo post for signed-in accounts. The sign-in stays on this iPhone, and Seal uses it only to read posts you share to it.")
                }

                Section {
                    LabeledContent {
                        Text("Photos › \(MediaTools.albumTitle)")
                    } label: {
                        Label("Videos", systemImage: "photo.on.rectangle")
                    }
                    LabeledContent {
                        Text("Files › Seal")
                    } label: {
                        Label("Audio", systemImage: "music.note")
                    }
                    if let note = photosNote {
                        Button(note.button) { openSettings() }
                    }
                } header: {
                    Text("Saving")
                } footer: {
                    Text(photosNote?.text ?? "Photos can't hold audio-only files, so audio goes to Files › On My iPhone › Seal.")
                }

                Section("About") {
                    LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?")
                    Link(destination: URL(string: "https://github.com/JunkFood02/Seal")!) {
                        LabeledContent("Based on Seal for Android", value: "GPL-3.0")
                    }
                    .tint(.primary)
                }
            }
            .navigationTitle("Settings")
            .sheet(isPresented: $showSignIn) {
                InstagramSignInView(account: model.instagram)
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { photosStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite) }
            }
        }
    }

    private var photosNote: (text: String, button: String)? {
        switch photosStatus {
        case .denied, .restricted:
            ("Seal can't save videos until you allow Photos access.", "Allow Photos Access")
        case .limited:
            ("With limited Photos access, videos are saved to Recents instead of the Seal album.", "Change Photos Access")
        default:
            nil
        }
    }

    private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
    }
}

/// yt-dlp's version, and checking for and installing updates.
private struct YtdlpRows: View {
    let updater: YtdlpUpdater
    @State private var confirmBuiltIn = false

    var body: some View {
        LabeledContent("yt-dlp") {
            VStack(alignment: .trailing, spacing: 2) {
                Text(updater.current ?? "?")
                Text(updater.usingUpdate ? "Updated" : "Built in")
                    .font(.footnote)
            }
        }

        switch updater.state {
        case .checking:
            LabeledContent("Checking for Updates…") { ProgressView() }
        case .available(let release):
            Button {
                Task { await updater.install(release) }
            } label: {
                Label("Update to \(release.version)", systemImage: "arrow.down.circle.fill")
            }
        case .downloading(let release, let fraction):
            ProgressView(value: fraction) {
                Text("Downloading \(release.version)…")
            } currentValueLabel: {
                Text(fraction, format: .percent.precision(.fractionLength(0)))
            }
        case .installing(let release):
            LabeledContent("Installing \(release.version)…") { ProgressView() }
        case .switchingBack:
            LabeledContent("Switching to Built-In Version…") { ProgressView() }
        case .idle, .upToDate, .updated, .failed:
            Button {
                Task { await updater.check() }
            } label: {
                LabeledContent {
                    if let note { Text(note) }
                } label: {
                    Label("Check for Updates", systemImage: "arrow.triangle.2.circlepath")
                }
            }
            if case .failed(let message) = updater.state {
                Text(message).font(.footnote).foregroundStyle(.red)
            }
        }

        if updater.usingUpdate, !updater.isBusy, let builtIn = updater.builtinVersion {
            Button("Use Built-In Version (\(builtIn))") { confirmBuiltIn = true }
                .confirmationDialog("Go back to yt-dlp \(builtIn)?", isPresented: $confirmBuiltIn, titleVisibility: .visible) {
                    Button("Use Built-In Version") { Task { await updater.useBuiltIn() } }
                } message: {
                    Text("Try this if downloads stopped working after an update. The downloaded version is deleted.")
                }
        }
    }

    private var note: String? {
        switch updater.state {
        case .upToDate: "Up to date"
        case .updated: "Updated"
        default:
            updater.lastChecked.map { "Checked \($0.formatted(.relative(presentation: .named)))" }
        }
    }
}
