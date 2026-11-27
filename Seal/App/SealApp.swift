import SwiftUI

@main
struct SealApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .onOpenURL { model.handle($0) }
                .task {
                    await model.startEngine()
                    // Test hook: launch with `-SealOpen "seal://open?url=...&choice=720p"`.
                    if let s = UserDefaults.standard.string(forKey: "SealOpen"), let link = URL(string: s) {
                        model.handle(link)
                    }
                }
                .onChange(of: scenePhase, initial: true) { _, phase in
                    if phase == .active {
                        model.refreshClipboard()
                        model.store.watchPhotos()
                        model.store.pruneMissing()
                    }
                }
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        TabView {
            Tab("Downloads", systemImage: "arrow.down.circle") {
                DownloadsView()
            }
            Tab("Settings", systemImage: "gearshape") {
                SettingsView()
            }
            .badge(model.updater.availableRelease == nil ? 0 : 1)   // a yt-dlp update is waiting
        }
        .sheet(item: $model.flow, onDismiss: { model.flowDismissed() }) { flow in
            LinkFlowView(flow: flow)
        }
        .sheet(item: $model.clipJob) { job in
            ClipJobView(job: job)
        }
    }
}
