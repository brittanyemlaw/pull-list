import AppKit
import SwiftUI
import Testing
import WebKit
@testable import PullListCore

func item(_ number: Int, _ title: String, _ checks: CheckState, _ review: ReviewState,
                  issue: Bool = false, parent: String? = nil, draft: Bool = false) -> WorkItem {
    WorkItem(id: "\(number)", kind: issue ? .issue : .pullRequest, number: number, title: title,
             repo: "sample/atlas", url: "https://example.org/\(number)", isDraft: draft,
             updatedAt: Date(timeIntervalSince1970: 1_700_000_000), checks: checks, review: review,
             copilot: .absent, lastFeedbackAt: nil, mergeable: issue ? nil : "MERGEABLE", lanes: [:],
             queueState: nil, queuePosition: nil, headOid: nil, checksDeferred: false, headCommittedAt: nil,
             copilotReviewedAt: nil, relations: [issue ? .assigned : .authored], parentID: parent)
}

@MainActor private func table(in view: NSView) -> NSTableView? {
    if let table = view as? NSTableView { return table }
    for child in view.subviews {
        if let table = table(in: child) { return table }
    }
    return nil
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["PULL_LIST_SCREENSHOTS"] != nil))
@MainActor func boardScreenshots() async throws {
    let path = try #require(ProcessInfo.processInfo.environment["PULL_LIST_SCREENSHOTS"])
    let directory = URL(fileURLWithPath: path, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    _ = NSApplication.shared
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let state = AppState(previewItems: [
        item(40, "Make offline maps available on the trail", .none, .none, issue: true),
        item(41, "Keep downloaded regions when the cache fills up", .failure, .none, parent: "40", draft: true),
        item(42, "Show download progress on the map", .success, .approved, parent: "40"),
        item(43, "Filter saved routes by difficulty", .pending, .reviewRequired),
        item(44, "Use metric distances in route summaries", .success, .reviewRequired),
        item(45, "Add a keyboard shortcut to recenter the map", .success, .none, draft: true),
    ], previewDefaults: defaults)

    try await captureWebBoard(state, in: directory)
    try await captureMacBoard(state, in: directory)
    try captureCodespaceSettings(in: directory)
    let pool = CodespacePool(id: UUID(), enabled: true, scope: try #require(RepositoryScope(rawValue: "*")),
                             source: .repository("sample/dev"), tests: true, agents: true, reservation: .automatic)
    state.codespaces.save([pool])
    await state.codespaces.refresh(for: state, force: true, inventory: { _ in
        [.init(name: "agents", displayName: "Agents", repository: "sample/dev", state: "Available", lastUsedAt: nil),
         .init(name: "tests", displayName: "Tests", repository: "sample/dev", state: "Shutdown", lastUsedAt: nil)]
    }, disk: { _ in 8 * 1024 * 1024 })
    try await captureMacBoard(state, in: directory, prefix: "board-low")
}

@MainActor private func tooltipText(in view: NSView) -> [String] {
    if let field = view as? NSTextField { return [field.stringValue] }
    if let text = view as? NSTextView { return [text.string] }
    return view.subviews.flatMap { tooltipText(in: $0) }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" ||
               ProcessInfo.processInfo.environment["PULL_LIST_HOVER"] == "1"))
func agentDiskTooltip() async {
    // AppKit owns the event loop. A normal exit before the tooltip appears isn't a pass.
    await #expect(processExitsWith: .exitCode(42)) {
        try await showDiskTooltip()
    }
}

@MainActor private func showDiskTooltip() async throws {
    _ = NSApplication.shared
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let state = AppState(previewItems: [item(1, "Test board", .none, .none)], previewDefaults: defaults)
    let names = ["alpha", "beta", "offline", "failed"]
    let pools = try names.map { name in
        CodespacePool(id: UUID(), enabled: true, scope: try #require(RepositoryScope(rawValue: name)),
                      source: .repository("sample/dev"), tests: false, agents: true, reservation: .dedicated(name))
    }
    state.codespaces.save(pools)
    await state.codespaces.refresh(for: state, force: true, inventory: { _ in
        names.map { name in
            .init(name: name, displayName: name, repository: "sample/dev",
                  state: name == "offline" ? "Shutdown" : "Available", lastUsedAt: nil)
        }
    }, disk: { name in
        name == "failed" ? nil : (name == "alpha" ? 8 : 18) * 1024 * 1024
    })

    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 610, height: 565),
                          styleMask: .titled, backing: .buffered, defer: false)
    defer { window.orderOut(nil) }
    let host = NSHostingView(rootView: ContentView(state: state))
    window.contentView = host
    window.setContentSize(NSSize(width: 610, height: 565))
    window.center()
    window.acceptsMouseMovedEvents = true
    NSApp.setActivationPolicy(.accessory)
    window.orderFrontRegardless()
    window.layoutIfNeeded()
    for _ in 0..<100 {
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(20))
        if table(in: host)?.numberOfRows == 1 { break }
    }
    try #require(table(in: host)?.numberOfRows == 1)
    try runHover(window: window, host: host)
}

@MainActor private func runHover(window: NSWindow, host: NSView) throws {
    let original = try #require(CGEvent(source: nil)?.location)
    let screenHeight = try #require(NSScreen.screens.first).frame.maxY
    // With no test pool the warning is centered on the narrow board's second row.
    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: bitmap)
    let row = try #require((0..<bitmap.pixelsHigh).first { y in
        (bitmap.pixelsWide / 2 - 30...bitmap.pixelsWide / 2 + 30).contains { x in
            guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
            return color.redComponent > 0.9 && color.greenComponent < 0.8 && color.blueComponent < 0.3
        }
    })
    let point = NSPoint(x: host.bounds.midX, y: host.bounds.height * (1 - CGFloat(row) / CGFloat(bitmap.pixelsHigh)) - 5)
    let target = window.convertPoint(toScreen: point)
    Timer.scheduledTimer(withTimeInterval: 0.2, repeats: false) { _ in
        MainActor.assumeIsolated {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
    }
    Timer.scheduledTimer(withTimeInterval: 1, repeats: false) { _ in
        MainActor.assumeIsolated {
            CGWarpMouseCursorPosition(CGPoint(x: target.x, y: screenHeight - target.y))
            if let move = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil,
                                             eventNumber: 0, clickCount: 0, pressure: 0) {
                NSApp.postEvent(move, atStart: false)
            }
        }
    }
    Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { _ in
        MainActor.assumeIsolated {
            let panels = NSApp.windows.filter { $0 !== window && $0.isVisible }
            let help = panels.compactMap(\.contentView).flatMap { tooltipText(in: $0) }.joined(separator: "\n")
            CGWarpMouseCursorPosition(original)
            let expected = [
                "Agent disk space on /workspaces", "alpha: 8 GiB free", "beta: 18 GiB free",
                "failed: Check failed", "offline: Stopped",
            ]
            if help.components(separatedBy: "\n") == expected { exit(42) }
            Issue.record("Expected the disk tooltip at \(point), got \(help) in \(panels), \(panels.map { $0.contentView?.subviews as Any }), \(host.accessibilityHitTest(target) as Any)")
            exit(1)
        }
    }
    NSApp.run()
}

@MainActor private func captureWebBoard(_ state: AppState, in directory: URL) async throws {
    // Serve the same assets from disk without starting a listener or pairing a device.
    let assets = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: assets) }
    let html = WebPages.list(state.webRows(), autoOnAllowed: false)
        .replacingOccurrences(of: "\"/logo.svg\"", with: "\"logo.svg\"")
        .replacingOccurrences(of: "\"/app.js\"", with: "\"app.js\"")
    let page = assets.appendingPathComponent("web.html")
    try html.write(to: page, atomically: true, encoding: .utf8)
    try WebLogo.svg().write(to: assets.appendingPathComponent("logo.svg"), atomically: true, encoding: .utf8)
    try WebPages.script.write(to: assets.appendingPathComponent("app.js"), atomically: true, encoding: .utf8)
    for (width, height) in [(390, 844), (1180, 700)] {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: width, height: height), configuration: configuration)
        web.appearance = NSAppearance(named: .aqua)
        _ = try #require(web.loadFileURL(page, allowingReadAccessTo: assets))
        for _ in 0..<250 {
            if !web.isLoading { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(!web.isLoading)
        let rows = try await web.evaluateJavaScript("document.querySelectorAll('.board > li').length")
        try #require(rows as? Int == state.pullRequests.count)
        let image = try await web.takeSnapshot(configuration: nil)
        let bitmap = try #require(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: directory.appendingPathComponent("web-\(width).png"))
    }
}

@MainActor private func captureMacBoard(_ state: AppState, in directory: URL, prefix: String = "board") async throws {
    for (theme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
        for (size, width, height) in [("wide", 1180, 420), ("narrow", 610, 565)] {
            let frame = NSRect(x: 0, y: 0, width: width, height: height)
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = try #require(NSAppearance(named: appearance))
            let host = NSHostingView(rootView: ContentView(state: state).background(Color(nsColor: .windowBackgroundColor)))
            window.contentView = host
            window.setContentSize(frame.size)

            // SwiftUI populates the native list after the initial layout pass.
            for _ in 0..<100 {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
                if table(in: host)?.numberOfRows == state.pullRequests.count { break }
            }
            try #require(table(in: host)?.numberOfRows == state.pullRequests.count)
            try capture(host, in: window, to: directory.appendingPathComponent("\(prefix)-\(size)-\(theme).png"))
        }
    }
}

@MainActor private func captureCodespaceSettings(in directory: URL) throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    for (name, enabled, agents) in [("disabled", false, false), ("tests", true, false), ("both", true, true)] {
        let state = AppState(previewItems: [], previewDefaults: defaults)
        var draft = PoolDraft()
        draft.scope = "*"
        draft.source = "sample/atlas"
        draft.enabled = enabled
        draft.agents = agents
        let pool = try draft.pool()
        state.codespaces.save([pool])
        try #require(state.codespaces.pools == [pool])

        for (theme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let frame = NSRect(x: 0, y: 0, width: 620, height: 620)
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = try #require(NSAppearance(named: appearance))
            let settings = CodespaceSettings(state: state).frame(width: frame.width).fixedSize(horizontal: false, vertical: true)
            let host = NSHostingView(rootView: settings.frame(height: frame.height, alignment: .top)
                .background(Color(nsColor: .windowBackgroundColor)))
            window.contentView = host
            window.setContentSize(frame.size)
            window.layoutIfNeeded()
            try #require(NSHostingView(rootView: settings).fittingSize.height <= frame.height)
            try capture(host, in: window, to: directory.appendingPathComponent("codespaces-\(name)-\(theme).png"))
        }
    }
}

@MainActor private func capture(_ host: NSView, in window: NSWindow, to url: URL) throws {
    window.displayIfNeeded()
    host.layoutSubtreeIfNeeded()
    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: bitmap)
    let png = try #require(bitmap.representation(using: .png, properties: [:]))
    try png.write(to: url)
}
