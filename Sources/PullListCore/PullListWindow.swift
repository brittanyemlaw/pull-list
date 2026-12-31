import SwiftUI
import AppKit

public final class PullListAppDelegate: NSObject, NSApplicationDelegate {
    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let state = AppState.shared
        let commands = state.commands
        let checks = Array(state.watches.tasks.values)
        guard !checks.isEmpty || commands.hasPendingCancellations else { return .terminateNow }
        state.watches.cancel(shuttingDown: true)
        state.saveWatches()
        Task {
            for check in checks { await check.value }
            await commands.waitForCancellations()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

public struct PullListWindow: Scene {
    public init() {}

    public var body: some Scene {
        WindowGroup("Pull List") {
            ContentView(state: .shared, collapsed: Set(UserDefaults.standard.stringArray(forKey: "collapsedIssues") ?? []))
                .task { await AppState.shared.autoRefresh() }
                .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: UserDefaults.standard)
                    .receive(on: RunLoop.main)) { _ in
                    AppState.shared.focusSettingsChanged()
                }
        }
        .defaultSize(width: 1440, height: 620)
        .commands { PullListCommands(state: AppState.shared) }

        Settings {
            AgentSettings()
        }
    }
}

struct PullListCommands: Commands {
    @Bindable var state: AppState

    var body: some Commands {
        CommandGroup(after: .toolbar) {
            Picker("Sort By", selection: $state.sortMode) {
                ForEach(SortMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
        }
        CommandGroup(after: .appSettings) {
            Button("Sign Out of GitHub") { state.signOut() }
                .disabled(!state.signedIn)
        }
        CommandMenu("Developer") {
            Toggle("Redact for Screenshots", isOn: $state.redacted)
                .keyboardShortcut("h", modifiers: [.command, .shift])
        }
    }
}

public enum Storage {
    public static let directory: URL = {
        let url = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PullList", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()
}
