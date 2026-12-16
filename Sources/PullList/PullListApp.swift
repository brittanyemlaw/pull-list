import SwiftUI
import PullListCore

@main
struct PullListApp: App {
    @NSApplicationDelegateAdaptor(PullListAppDelegate.self) var delegate

    init() {
        AppState.shared.install([])
    }

    var body: some Scene { PullListWindow() }
}
