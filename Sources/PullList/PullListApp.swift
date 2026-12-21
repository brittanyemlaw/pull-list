import SwiftUI
import PullListCore
import Sparkle

@main
struct PullListApp: App {
    @NSApplicationDelegateAdaptor(PullListAppDelegate.self) var delegate
    private let updater: SPUStandardUpdaterController?

    init() {
        if Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil {
            updater = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        } else {
            updater = nil
        }
        AppState.shared.install([])
    }

    var body: some Scene {
        PullListWindow()
            .commands {
                CommandGroup(after: .appInfo) {
                    if let updater {
                        UpdateMenu(updater: updater.updater)
                    }
                }
            }
    }
}

private struct UpdateMenu: View {
    let updater: SPUUpdater
    @State private var canCheck = false
    @State private var downloads = false

    var body: some View {
        Button("Check for Updates…") { updater.checkForUpdates() }
            .disabled(!canCheck)
            .onReceive(updater.publisher(for: \.canCheckForUpdates)) { canCheck = $0 }
        Toggle("Automatically Update Pull List", isOn: Binding(
            get: { downloads },
            set: {
                updater.automaticallyChecksForUpdates = $0
                updater.automaticallyDownloadsUpdates = $0
            }
        ))
        .onReceive(updater.publisher(for: \.automaticallyDownloadsUpdates)) { downloads = $0 }
    }
}
