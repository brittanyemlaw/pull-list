import AppKit
import SwiftUI
import Testing
import WebKit
@testable import PullListCore

func item(_ number: Int, _ title: String, _ checks: CheckState, _ review: ReviewState,
          issue: Bool = false, parent: String? = nil, draft: Bool = false,
          repo: String = "sample/atlas") -> WorkItem {
    WorkItem(id: "\(number)", kind: issue ? .issue : .pullRequest, number: number, title: title,
             repo: repo, url: "https://example.org/\(number)", isDraft: draft,
             updatedAt: Date(timeIntervalSince1970: 1_700_000_000), checks: checks, review: review,
             copilot: .absent, lastFeedbackAt: nil, mergeable: issue ? nil : "MERGEABLE", lanes: [:],
             queueState: nil, queuePosition: nil, headOid: nil, checksDeferred: false, headCommittedAt: nil,
             copilotReviewedAt: nil, relations: [issue ? .assigned : .authored], parentID: parent)
}

@Test(arguments: [CodespaceTest.Status.blocked, .interrupted], [true, false])
@MainActor func blockedTestOpensDetails(status: CodespaceTest.Status, autofix: Bool) throws {
    var pr = item(41, "Offline maps", .success, .none, draft: true)
    pr.baseRef = autofix ? "main" : nil
    pr.headRef = "maps"
    pr.isCrossRepository = false
    let state = AppState(previewItems: [pr])
    state.codespaceTests[pr.key] = CodespaceTest(status: status, startedAt: Date(), updatedAt: Date())
    var input = state.progressInput(for: pr)
    // The hosted runner doesn't need a local Copilot CLI or a configured Codespace pool.
    input.testable = true
    let step = try #require(Progression.step(for: .review, input))
    let pill = state.reviewPill(pr, step: step)
    let html = WebPages.pillCell(pill, key: pr.key, url: pr.url)
    #expect(html.contains("test blocked"))
    #expect(html.contains("href=\"/item?key=\(WebPages.query(pr.key))&amp;pane=test\""))
    #expect(!html.contains("<form"))
    for action in [Step.Action.testCodespace, .fixTest, .skipTest] {
        #expect(pill.webAction(action.rawValue) == nil)
    }

    let detail = WebItem(row: state.webRow(pr), menu: [RowMenuItem(command: .retest, title: "Test Again")],
                         notes: "", run: nil, test: input.test, chat: nil, canRunAgent: state.canRunAgent(pr),
                         buildDisabled: false, pane: .test, canChat: false)
    let panel = WebPages.detail(detail)
    #expect(panel.contains("Fix with Autofix"))
    #expect(panel.contains("disabled>Fix with Autofix") == !autofix)
    #expect(panel.contains("Test Again"))
    #expect(panel.contains("Skip Test"))
}

@Test @MainActor func runningTestAlongsideChatGetsCompanionPill() throws {
    let pr = item(42, "Offline maps", .success, .none)
    let state = AppState(previewItems: [pr])
    state.chats[pr.key] = ChatThread(base: "chat")
    state.codespaceTests[pr.key] = CodespaceTest(status: .running, startedAt: Date(), updatedAt: Date())
    let pill = try #require(state.webRow(pr).pill)
    let html = WebPages.pillCell(pill, key: pr.key, url: pr.url)
    #expect(html.contains("pane=chat"))
    #expect(html.contains("class=\"pill companion "))
    #expect(html.contains("pane=test"))
}

@MainActor private func table(in view: NSView) -> NSTableView? {
    if let table = view as? NSTableView { return table }
    for child in view.subviews {
        if let table = table(in: child) { return table }
    }
    return nil
}

@MainActor private func waitForRows(_ count: Int, in host: NSView, window: NSWindow) async throws {
    // SwiftUI populates the native list after the initial layout pass.
    for _ in 0..<100 {
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(20))
        if table(in: host)?.numberOfRows == count { break }
    }
    try #require(table(in: host)?.numberOfRows == count)
}

// Menu tracking runs a nested event loop and must not overlap WebKit snapshots.
@Suite(.serialized) @MainActor
struct MacInterfaceTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PULL_LIST_SCREENSHOTS"] != nil))
    func boardScreenshots() async throws {
        try await captureBoards()
    }

    @Test func newIssueSheetAllowsEditingSuggestedRepository() async throws {
        _ = NSApplication.shared
        let visible = item(1, "Visible", .none, .none)
        let hidden = item(2, "Hidden", .none, .none, repo: "team/hidden")
        let state = AppState(previewItems: [visible, hidden])
        let search = "#1"
        try #require(BoardRow.rows(state.sorted, search: search).map(\.id) == [visible.id])
        try await checkNewIssueSheet(state: state, repository: hidden.repo, search: search)
    }

    @Test func newIssueSheetSuggestsRepositoryInCollapsedGroup() async throws {
        _ = NSApplication.shared
        let parent = item(1, "Parent", .none, .none, issue: true)
        let child = item(2, "Child", .none, .none, parent: parent.id, repo: "team/hidden")
        let state = AppState(previewItems: [parent, child])
        let expanded = BoardRow.rows(state.sorted)
        try #require(expanded.map(\.id) == [parent.id, child.id])
        try #require(expanded.last?.depth == 1)

        try await checkNewIssueSheet(state: state, repository: child.repo, collapsed: [parent.id])
    }
}

@MainActor private func captureBoards() async throws {
    let path = try #require(ProcessInfo.processInfo.environment["PULL_LIST_SCREENSHOTS"])
    let directory = URL(fileURLWithPath: path, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    _ = NSApplication.shared
    let state = AppState(previewItems: [
        item(40, "Make offline maps available on the trail", .none, .none, issue: true),
        item(41, "Keep downloaded regions when the cache fills up", .failure, .none, parent: "40", draft: true),
        item(42, "Show download progress on the map", .success, .approved, parent: "40"),
        item(43, "Filter saved routes by difficulty", .pending, .reviewRequired),
        item(44, "Use metric distances in route summaries", .success, .reviewRequired),
        item(45, "Add a keyboard shortcut to recenter the map", .success, .none, draft: true),
    ])

    for pr in state.pullRequests where pr.number == 41 || pr.number == 44 {
        state.agentRuns[pr.key] = blockedRun(pr, kind: pr.isDraft ? .autofix : .fixhelp)
    }

    let agents = AppState(previewItems: [
        item(46, "Clarify which routes to keep", .success, .none),
        item(47, "Choose a default zoom level", .none, .none, issue: true),
        item(48, "Support route exports", .none, .none, issue: true),
        item(49, "Plan a multi-day trip", .none, .none, issue: true),
        item(50, "Add offline search", .none, .none, issue: true),
        item(51, "Sync trail notes", .success, .none),
    ])
    for row in agents.pullRequests {
        var run = AgentRun(phase: .done, kind: row.isIssue ? .plan : .fixhelp, repo: row.repo,
                           headRef: "", baseRef: "main", prompt: "", startedAt: .now, updatedAt: .now)
        switch row.number {
        case 47: run.planStatus = .completeWithQuestions
        case 48:
            run.planStatus = .complete
            agents.annotations[row.key] = Annotation(priority: .low)
        case 49: run.planStatus = .needsWork
        case 50: run.phase = .running
        default:
            if row.number == 51 { run.kind = .autofix }
            run.issues = [AgentIssue(id: 1, title: "Confirm change", description: "", status: .proposal)]
        }
        agents.agentRuns[row.key] = run
    }

    for (board, name) in [(state, ""), (agents, "agents-")] {
        for scheme in [BoardColorScheme.interactionBased, .classic] {
            board.boardColorScheme = scheme
            let prefix = (scheme == .interactionBased ? "interaction-based-" : "") + name
            try await captureWebBoard(board, in: directory, prefix: prefix)
            try await captureMacBoard(board, in: directory, prefix: prefix)
        }
    }
    try captureCodespaceSettings(in: directory)
}

@MainActor private func captureWebBoard(_ state: AppState, in directory: URL, prefix: String) async throws {
    // Serve the same assets from disk without starting a listener or pairing a device.
    let assets = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: assets) }
    let html = WebPages.list(state.webRows(), repositories: state.boardRepositories, autoOnAllowed: false)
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
        if let low = state.pullRequests.first(where: { state.annotation(for: $0).priority == .low }) {
            let opacity = try await web.evaluateJavaScript("""
            (() => {
                const next = new DOMParser().parseFromString(document.documentElement.outerHTML, 'text/html');
                document.head.querySelectorAll('style').forEach(style => style.remove());
                document.body.replaceChildren(...next.body.childNodes);
                const row = document.getElementById('\(WebPages.anchor(low.key))');
                const effective = el => el ? Number(getComputedStyle(el).opacity) * effective(el.parentElement) : 1;
                return ['.main', '.pill', '.more'].map(selector => effective(row.querySelector(selector)));
            })()
            """)
            let expected = [0.55, state.boardColorScheme == .classic ? 0.55 : 1.0, 0.33]
            #expect(opacity as? [Double] == expected)
        }
        let image = try await web.takeSnapshot(configuration: nil)
        let bitmap = try #require(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: directory.appendingPathComponent("\(prefix)web-\(width).png"))
        let submission = try await web.evaluateJavaScript("""
        (() => {
          document.querySelector('.repos summary').click();
          const button = document.querySelector('.repos[open] button[aria-pressed=true]');
          if (!button || button.getBoundingClientRect().right > innerWidth) return null;
          return new URLSearchParams(new FormData(button.form)).toString();
        })()
        """)
        let fields = WebPages.form(try #require(submission as? String))
        #expect(fields == ["repo": "sample/atlas", "visible": "0"])
    }
}

@MainActor private func captureMacBoard(_ state: AppState, in directory: URL, prefix: String) async throws {
    for (theme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
        for (size, width, height) in [("wide", 1180, 420), ("narrow", 610, 565)] {
            let frame = NSRect(x: 0, y: 0, width: width, height: height)
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = try #require(NSAppearance(named: appearance))
            let host = NSHostingView(rootView: ContentView(state: state).background(Color(nsColor: .windowBackgroundColor)))
            window.contentView = host
            window.setContentSize(frame.size)

            try await waitForRows(state.pullRequests.count, in: host, window: window)
            try capture(host, in: window, to: directory.appendingPathComponent("\(prefix)board-\(size)-\(theme).png"))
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
