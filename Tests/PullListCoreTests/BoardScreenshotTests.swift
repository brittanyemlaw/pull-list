import AppKit
import SwiftUI
import Testing
import Vision
import WebKit
@testable import PullListCore

func item(_ number: Int, _ title: String, _ checks: CheckState, _ review: ReviewState,
          issue: Bool = false, parent: String? = nil, draft: Bool = false,
          repo: String = "sample/atlas", head: String? = nil, queued: Bool = false,
          updatedAt: Date = Date(timeIntervalSince1970: 1_700_000_000), lastFeedbackAt: Date? = nil,
          mergeable: String = "MERGEABLE") -> WorkItem {
    WorkItem(id: "\(number)", kind: issue ? .issue : .pullRequest, number: number, title: title,
             repo: repo, url: "https://example.org/\(number)", isDraft: draft,
             updatedAt: updatedAt, checks: checks, review: review,
             copilot: .absent, lastFeedbackAt: lastFeedbackAt, mergeable: issue ? nil : mergeable, lanes: [:],
             queueState: queued ? "QUEUED" : nil, queuePosition: queued ? 2 : nil, headOid: head, checksDeferred: false, headCommittedAt: nil,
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

@Test func boardFallsBackToPreviousRowWhenNoSuccessorRemains() {
    func order(_ ids: [String]) -> BoardOrder {
        BoardOrder(ids: ids, search: "", collapsed: [], sort: .custom, move: 0)
    }

    let old = order(["a", "b", "c", "d"])
    #expect(old.targetRow(for: 2, in: order(["b", "a", "e"])) == 0)
    #expect(old.targetRow(for: 2, in: order(["e"])) == nil)
}

@MainActor private func checkScrollPosition(width: Int? = nil) async throws {
    _ = NSApplication.shared
    let items = (100..<180).map {
        item($0, "Change \($0)", .pending, .none, updatedAt: Date(timeIntervalSince1970: 1_700_000_000 - Double($0)))
    }
    let state = AppState(previewItems: items)
    let savedSort = UserDefaults.standard.object(forKey: "sortMode")
    if width == nil { state.sortMode = .updated }
    defer {
        if width == nil { UserDefaults.standard.set(savedSort, forKey: "sortMode") }
    }
    let inlineWidth = ChipMetrics.total(lanes: state.visibleLanes) - ChipMetrics.budget(listWidth: 0)
    let frame = NSRect(x: 0, y: 0, width: width.map { CGFloat($0) } ?? (inlineWidth + ChipMetrics.companion / 2), height: 480)
    let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
    let host = NSHostingView(rootView: ContentView(state: state))
    window.contentView = host
    window.setContentSize(frame.size)
    try await waitForRows(items.count, in: host, window: window)
    let list = try #require(table(in: host))

    func scroll(to row: Int, clipped: CGFloat = 11) {
        list.scroll(NSPoint(x: 0, y: list.rect(ofRow: row).minY + clipped))
        window.layoutIfNeeded()
    }

    func check(_ id: String, _ phase: String, expectedClip: CGFloat = 11) async throws {
        let rows = state.boardRows()
        for sample in 0..<6 {
            try await Task.sleep(for: .milliseconds(20))
            window.layoutIfNeeded()
            await Task.yield()
            if sample < 5, list.numberOfRows != rows.count { continue }
            try #require(list.numberOfRows == rows.count)
            try #require(table(in: host) === list)
            let row = list.rows(in: list.visibleRect).location
            try #require(rows.indices.contains(row))
            let clipped = list.visibleRect.minY - list.rect(ofRow: row).minY
            #expect(rows[row].id == id && abs(clipped - expectedClip) <= 1,
                    "\(phase), sample \(sample): expected \(id) clipped by \(expectedClip), got \(rows[row].id) clipped by \(clipped), row \(list.rect(ofRow: row))")
        }
    }

    if state.sortMode == .custom {
        func reviewed(_ start: Int) -> [WorkItem] {
            items.map { item($0.number, $0.title, .pending, .changesRequested, issue: $0.number < start) }
        }
        state.pullRequests = reviewed(105)
        try await waitForRows(items.count, in: host, window: window)
        scroll(to: 32)
        try await check(items[32].id, "before filtering")
        state.setUnreadOnly(true, in: nil)
        try #require(state.boardRows().count == items.count - 5)
        try await check(items[32].id, "unread only")
        await state.refresh {
            .init(account: "preview", items: reviewed(106), details: [:], warnings: [])
        }
        try #require(state.boardRows().count == items.count - 6)
        try await check(items[32].id, "refresh while filtered")
        state.setUnreadOnly(false, in: nil)
        try await check(items[32].id, "restored full board")
        state.pullRequests = items
    }

    scroll(to: 32)
    let anchor = items[32].id
    try await check(anchor, "initial scroll")
    let changed = item(110, "Change 110", .failure, .none, updatedAt: items[10].updatedAt)
    state.pullRequests[10] = changed
    try await check(anchor, "checks failed")
    let ids = state.boardRows().map(\.id)
    let originalHeight = list.rect(ofRow: 32).height
    state.codespaceTests[changed.key] = CodespaceTest(status: .queued, startedAt: .now, updatedAt: .now)
    try #require(state.pill(for: changed)?.companion != nil)
    try #require(state.boardRows().map(\.id) == ids)
    try await check(anchor, "second pill appeared")
    if width == nil { try #require(list.rect(ofRow: 32).height > originalHeight) }
    state.codespaceTests[changed.key] = nil
    try #require(state.boardRows().map(\.id) == ids)
    try await check(anchor, "second pill disappeared")
    if width == nil {
        try #require(list.rect(ofRow: 32).height == originalHeight)
        var refreshed = items
        refreshed[60] = item(160, "Change 160", .success, .none, updatedAt: items[0].updatedAt.addingTimeInterval(1))
        await state.refresh {
            .init(account: "preview", items: refreshed, details: [:], warnings: [])
        }
        try #require(state.boardRows().count == ids.count)
        try #require(state.boardRows()[33].id == anchor)
        try await check(anchor, "updated item moved above viewport")
        return
    }
    for _ in 0..<2 {
        await state.refresh {
            try await check(anchor, "refreshing")
            return .init(account: "preview", items: items, details: [:], warnings: ["partial results"])
        }
        try await check(anchor, "warning")
    }
    await state.refresh {
        scroll(to: 45)
        try await check(items[45].id, "scrolled during refresh")
        return .init(account: "preview", items: Array(items.dropFirst(5)), details: [:], warnings: [])
    }
    try await check(items[45].id, "removed rows above viewport")
    await state.refresh {
        .init(account: "preview", items: items, details: [:], warnings: [])
    }
    try await check(items[45].id, "restored rows above viewport")
    state.pullRequests.removeAll { $0.id == items[45].id }
    try await check(items[46].id, "removed visible row")
    await state.refresh {
        let remaining = Array(items[5..<45]) + Array(items[48...])
        return .init(account: "preview", items: remaining, details: [:], warnings: [])
    }
    try await check(items[48].id, "removed rows above and at the viewport")

    let parent = items[40].id
    for index in state.pullRequests.indices where (141...143).contains(state.pullRequests[index].number) {
        state.pullRequests[index].parentID = parent
    }
    for child in items[42...43] {
        state.annotations[child.key, default: Annotation()].priority = .blocked
    }
    state.pullRequests.removeAll { $0.id == items[39].id }
    try await check(items[48].id, "replaced an item above the viewport with a heading")

    let heading = "blocked:\(parent)"
    let rows = BoardRow.rows(state.sorted, annotations: state.annotations)
    let row = try #require(rows.firstIndex { $0.id == items[41].id })
    try #require(rows[row + 1].id == heading)
    // AppKit estimates offscreen frames. Lay out both rows before positioning the viewport.
    list.scrollRowToVisible(row)
    window.layoutIfNeeded()
    await Task.yield()
    window.layoutIfNeeded()
    try #require(list.rows(in: list.visibleRect).contains(row))
    try #require(list.rows(in: list.visibleRect).contains(row + 1))
    let headingHeight = list.rect(ofRow: row + 1).height
    let deepClip = list.rect(ofRow: row).height - 2
    try #require(deepClip > headingHeight)
    scroll(to: row, clipped: deepClip)
    try await check(items[41].id, "deeply clipped item", expectedClip: deepClip)
    state.pullRequests.removeAll { $0.id == items[41].id }
    try await check(heading, "shorter replacement heading", expectedClip: headingHeight - 1)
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

@Suite(.serialized) @MainActor
struct MacInterfaceTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" ||
                   ProcessInfo.processInfo.environment["PULL_LIST_HOVER"] == "1"))
    func agentDiskTooltip() async {
        // AppKit owns the event loop. A normal exit before the tooltip appears isn't a pass.
        await #expect(processExitsWith: .exitCode(42)) {
            try await showDiskTooltip()
        }
    }

    @Test(arguments: [false, true])
    func boardRespectsScrollBeforeQueuedCorrection(userScrolled: Bool) async throws {
        @MainActor final class Rows: NSObject, NSTableViewDataSource {
            var ids = (0..<50).map { String($0) }
            func numberOfRows(in tableView: NSTableView) -> Int { ids.count }
            func tableView(_ tableView: NSTableView, objectValueFor tableColumn: NSTableColumn?, row: Int) -> Any? {
                ids[row]
            }
        }

        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 0, width: 400, height: 200)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        let scrollView = NSScrollView(frame: frame)
        window.contentView = scrollView
        let list = NSTableView(frame: frame)
        list.addTableColumn(NSTableColumn(identifier: .init("item")))
        let rows = Rows()
        defer { withExtendedLifetime((window, rows)) {} }
        list.dataSource = rows
        scrollView.documentView = list
        list.reloadData()
        window.layoutIfNeeded()
        list.scroll(NSPoint(x: 0, y: list.rect(ofRow: 10).minY + 5))
        let origin = list.visibleRect.origin
        let height = list.frame.height
        try #require(origin.y > 0)

        let viewport = BoardViewport()
        viewport.table = list
        let old = BoardOrder(ids: rows.ids, search: "", collapsed: [], sort: .custom, move: 0)
        let new = BoardOrder(ids: rows.ids + ["50"], search: "", collapsed: [], sort: .custom, move: 0)
        viewport.preserve(from: old, to: new)
        // Stay on the main actor without yielding until both changes are visible.
        rows.ids = new.ids
        list.reloadData()
        window.layoutIfNeeded()
        let growth = list.frame.height - height
        try #require(growth > 0)
        let y = origin.y + growth + (userScrolled ? 40 : 0)
        list.scroll(NSPoint(x: origin.x, y: y))
        try #require(list.visibleRect.minY == y)

        try await Task.sleep(for: .milliseconds(20))
        #expect(list.visibleRect.minY == (userScrolled ? y : origin.y))
    }

    @Test func boardKeepsScrollPositionAcrossPillLayoutsAndReordering() async throws {
        try await checkScrollPosition()
    }

    @Test(arguments: [610, 800, 1180])
    func boardKeepsScrollPosition(width: Int) async throws {
        try await checkScrollPosition(width: width)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PULL_LIST_SCREENSHOTS"] != nil))
    func rowContextMenuKeepsWorkingElsewhere() async throws {
        _ = NSApplication.shared
        let pr = item(42, "Offline maps", .success, .none)
        let state = AppState(previewItems: [pr])
        let frame = NSRect(x: 100, y: 100, width: 900, height: 60)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: WorkItemRow(pr: pr, state: state, accessory: nil, listWidth: frame.width, inline: true))
        window.contentView = host
        window.setContentSize(frame.size)
        defer { withExtendedLifetime(window) {} }

        for (title, blocked) in [("Working Elsewhere", false), ("Blocked", true), ("Blocked", false)] {
            try await Task.sleep(for: .milliseconds(50))
            window.layoutIfNeeded()
            let click = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: NSPoint(x: 120, y: frame.height / 2),
                                                       modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                       windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                                                       clickCount: 1, pressure: 1))
            let menu = try #require(host.menu(for: click))
            menu.update()
            let index = try #require(menu.items.firstIndex { $0.title == title && $0.isEnabled })
            menu.performActionForItem(at: index)
            try #require(state.annotation(for: pr).workingElsewhere)
            try #require((state.annotation(for: pr).priority == .blocked) == blocked)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PULL_LIST_SCREENSHOTS"] != nil))
    func boardScreenshots() async throws {
        try await captureBoards()
    }

    @Test func webBoardNavigationAndRefresh() async throws {
        try await checkWebBoardNavigation()
    }

    @Test func webRolloutForms() async throws {
        _ = NSApplication.shared
        let issue = item(40, "Offline maps", .none, .none, issue: true)
        let state = AppState(previewItems: [issue])
        state.workflow.rolloutBatching = true
        let report = try #require(BuildPull(["url": "https://github.com/sample/atlas/pull/140", "featureFlags": ["maps&routes", "tiles"]]))
        state.annotations.record([report], issue: issue.key, account: "preview")
        state.annotations[report.key]?.rollouts["preview"]?.merge = VerifiedMerge(url: report.url, mergedAt: .now)
        state.createBatch("Maps", adding: issue)
        for value in ["75", "", "0"] {
            let page = WebPages.list([], repositories: [], rollout: state.rollout, showingRollout: true)
            try await withWebPage(page, appearance: .aqua) { web, width in
                guard width == 390 else { return }
                let command = value.isEmpty ? "confirmRollout" : "recordRollout"
                let body = try await web.evaluateJavaScript("""
                (() => {
                    const form = document.querySelector('input[value="\(command)"]').form;
                    if (form.elements.percentage) form.elements.percentage.value = '\(value)';
                    return form.checkValidity() && new URLSearchParams(new FormData(form)).toString();
                })()
                """)
                let fields = WebPages.form(try #require(body as? String))
                let next = state.runFromWeb(key: fields["key"] ?? "", command: fields["cmd"] ?? "", fields: fields)
                try #require(next == "/?rollout=1")
            }
            let progress = try #require(state.batchPulls.first?.progress)
            #expect((progress.confirmedAt != nil) == value.isEmpty)
            #expect(progress.percentages["maps&routes"] == (value == "0" ? 0 : 75))
        }
        let page = WebPages.list([], repositories: [], rollout: state.rollout, showingRollout: true)
        let web = try await loadWebBoard(page)
        let drafts = try await web.callAsyncJavaScript("""
        const inputs = () => document.querySelectorAll('.progress input[name=percentage]');
        const [first, second] = inputs();
        first.value = '25';
        second.value = '50';
        let url = 'https://board.invalid/?rollout=1';
        window.fetch = async () => ({ok: true, url, text: async () => page});
        await timers[\(AppState.boardRefreshSeconds * 1000)]();
        if (first.isConnected || inputs()[0].value !== '25' || inputs()[1].value !== '50') return 'poll';
        const submit = async () => {
          const input = inputs()[0];
          input.form.requestSubmit();
          await new Promise(resolve => setTimeout(resolve, 0));
          return !input.isConnected;
        };
        url += '&stale=1';
        if (!await submit() || inputs()[0].value !== '25') return 'stale';
        url = 'https://board.invalid/?rollout=1';
        if (!await submit() || inputs()[0].value !== '' || inputs()[1].value !== '50') return 'save';
        return 'ok';
        """, arguments: ["page": page], in: nil, contentWorld: .page)
        #expect(drafts as? String == "ok")
        let fallback = try await web.callAsyncJavaScript("""
        const button = document.querySelector('.watch button[value="start"]');
        let body;
        button.form.submit = () => { body = new URLSearchParams(new FormData(button.form)).toString(); };
        window.fetch = async () => { throw new Error('Offline'); };
        button.click();
        await new Promise(resolve => setTimeout(resolve, 0));
        return body;
        """, arguments: [:], in: nil, contentWorld: .page)
        let body = try #require(fallback as? String)
        try #require(state.watchFromWeb(body))
        #expect(state.rollout?.sections.first?.watch?.active == true)
    }

    @Test func mergedPickerPostsTheSelectedBatch() async throws {
        _ = NSApplication.shared
        var issue = item(40, "Offline maps", .none, .none, issue: true)
        issue.hasMergedPullRequest = true
        let state = AppState(previewItems: [issue])
        state.workflow.rolloutBatching = true
        state.createBatch("First")
        let second = try #require(state.createBatch("Second"))
        let page = WebPages.list(state.webRows(), repositories: state.boardRepositories, rollout: state.rollout)
        try await withWebPage(page, appearance: .aqua) { web, width in
            let body = try await web.evaluateJavaScript("""
            (() => {
              document.querySelector('button[data-batch-picker]').click();
              const picker = document.querySelector('dialog.batch-picker[open]');
              if (!picker || picker.scrollWidth > picker.clientWidth) return null;
              const select = picker.querySelector('select');
              select.selectedIndex = 1;
              return new URLSearchParams(new FormData(select.form)).toString();
            })()
            """)
            let fields = WebPages.form(try #require(body as? String))
            let next = state.runFromWeb(key: try #require(fields["key"]), command: try #require(fields["cmd"]), fields: fields)
            if width == 390 {
                #expect(next == "/#\(WebPages.anchor(issue.key))")
                #expect(state.membership(issue.key)?.batch == second)
                #expect(state.assign(issue.key, to: nil))
            } else {
                #expect(next == "/?stale=1")
                #expect(!state.isBatched(issue))
            }
        }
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
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    var ready = item(42, "Show download progress on the map", .success, .approved, parent: "40", head: "abc")
    ready.baseRef = "main"
    ready.mergeStateStatus = "CLEAN"
    ready.mergeOptions = [.squash]
    let state = AppState(previewItems: [
        item(40, "Make offline maps available on the trail", .none, .none, issue: true),
        item(41, "Keep downloaded regions when the cache fills up", .failure, .none, parent: "40", draft: true),
        ready,
        item(43, "Filter saved routes by difficulty", .pending, .reviewRequired),
        item(44, "Use metric distances in route summaries", .success, .approved, queued: true),
        item(45, "Add a keyboard shortcut to recenter the map", .success, .none, draft: true),
    ], previewDefaults: defaults)

    for name in ["Maps", "Trail maintenance", "Route planning", "Offline downloads"] {
        _ = try #require(state.createTab(name, copying: nil, includeNew: true))
    }
    state.focus.key = "sample/atlas#40"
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
        case 47:
            run.planStatus = .completeWithQuestions
            run.planState = #"""
            {"summary":"Start at the last zoom level when reopening a map.",
             "path":"build","pathReason":"The map already tracks zoom changes.",
             "goal":"Keep the same view between visits.","assessment":"Zoom resets on launch.",
             "questions":[{"id":"default","question":"Which zoom level should new maps use?"},
                          {"id":"scope","question":"Save zoom per map?","answer":"Yes, per map."}],
             "plan":["Read the saved zoom level.","Apply it when opening the map.",
                     "Save changes when leaving the map.","Test switching between maps.",
                     "Check the default for a new map.","Verify the saved zoom after relaunch."]}
            """#
            try await capturePlanReview(row, run: run, state: agents, in: directory)
        case 48:
            run.planStatus = .complete
            agents.annotations[row.key] = Annotation(priority: .blocked)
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
            try await captureWebBoard(board, in: directory, prefix: prefix + "dark-", appearance: .darkAqua)
            try await captureMacBoard(board, in: directory, name: prefix + "board")
        }
    }
    try captureCodespaceSettings(in: directory)

    let pool = CodespacePool(id: UUID(), enabled: true, scope: try #require(RepositoryScope(rawValue: "*")),
                             source: .repository("sample/dev"), tests: true, agents: true, reservation: .automatic)
    state.codespaces.save([pool])
    await state.codespaces.refresh(for: state, force: true, inventory: { _ in
        [.init(name: "agents", displayName: "Agents", repository: "sample/dev", state: "Available", lastUsedAt: nil),
         .init(name: "tests", displayName: "Tests", repository: "sample/dev", state: "Shutdown", lastUsedAt: nil)]
    }, disk: { _ in 8 * 1024 * 1024 })
    try await captureMacBoard(state, in: directory, name: "board-low")

    let watchSuite = UUID().uuidString
    let watchDefaults = try #require(UserDefaults(suiteName: watchSuite))
    defer { watchDefaults.removePersistentDomain(forName: watchSuite) }
    let batch = AppState(previewItems: [
        item(40, "Make offline maps available on the trail", .none, .none, issue: true),
        item(43, "Filter saved routes by difficulty", .none, .none, issue: true),
        item(44, "Use metric distances in route summaries", .none, .none, issue: true),
        item(45, "Add a keyboard shortcut to recenter the map", .none, .none, issue: true),
    ], previewDefaults: watchDefaults)
    batch.workflow.rolloutBatching = true
    batch.createBatch("Offline maps")
    for issue in batch.pullRequests { batch.perform(.batchForRollout, on: issue) }
    let routes = try #require(batch.createBatch("Route filters"))
    let shortcuts = try #require(batch.createBatch("Shortcuts and units"))
    try #require(batch.assign("sample/atlas#43", to: routes))
    try #require(batch.assign("sample/atlas#44", to: shortcuts))
    try #require(batch.assign("sample/atlas#45", to: shortcuts))
    for (number, flags) in [(40, ["offline_maps", "saved_routes"]), (43, ["saved_routes"]), (44, [])] {
        let report = try #require(BuildPull(["url": "https://github.com/sample/atlas/pull/\(number + 100)", "featureFlags": flags]))
        batch.annotations.record([report], issue: "sample/atlas#\(number)", account: "preview")
    }
    batch.annotations["sample/trails#20"] = Annotation()
    batch.annotations["sample/trails#20"]?.rollouts["preview"] = RolloutNote(issue: "sample/atlas#40")
    batch.annotations["sample/trails#21"] = Annotation()
    batch.annotations["sample/trails#21"]?.rollouts["preview"] = RolloutNote(issue: "sample/atlas#43", fromBuild: true)
    let group = try #require(batch.batchPulls.first)
    batch.mergeLookup = { key in
        if key == "sample/trails#21" { throw URLError(.timedOut) }
        return VerifiedMerge(url: "https://github.com/" + key.replacingOccurrences(of: "#", with: "/pull/"), mergedAt: .now)
    }
    try #require(batch.changePull(.addPull, account: "preview", batch: group.batch,
                                 value: "https://github.com/sample/maps/pull/16"))
    await batch.mergeCheck?.task.value
    batch.pullRequests.removeLast()
    await batch.refreshBatch { _ in throw URLError(.timedOut) }?.value
    var watch = WatchWindow(start: Date.now.addingTimeInterval(-2400))
    watch.lastSuccess = Date.now.addingTimeInterval(-720)
    watch.missed = 1
    watch.failure = "Runner disconnected. Showing the last successful check."
    watch.report = WatchReport(findings: [
        WatchFinding(key: "sample/atlas#140", flags: ["offline_maps", "saved_routes"], status: .regression,
                     checked: "Map downloads after deployment", detail: "Timeouts rose from 1% to 6%.",
                     evidence: ["https://example.org/charts/downloads"], gaps: ["No logs for the west region."]),
        WatchFinding(key: "sample/maps#16", flags: [], status: .incomplete,
                     checked: "Flag report", detail: "No flag report.", evidence: [], gaps: ["Missing flags"])
    ])
    var quiet = WatchWindow(start: Date.now.addingTimeInterval(-720))
    quiet.lastSuccess = Date.now.addingTimeInterval(-90)
    quiet.report = WatchReport(findings: [
        WatchFinding(key: "sample/atlas#143", flags: ["saved_routes"], status: .healthy,
                     checked: "Route search latency", detail: "No change.", evidence: ["https://example.org/charts/routes"], gaps: [],
                     verifiedSignals: ["deployment", "metrics", "logs"])
    ])
    watchDefaults.set(try JSONEncoder().encode(["preview": [group.batch.uuidString: watch, routes.uuidString: quiet]]),
                      forKey: WatchSchedule.storageKey)
    try batch.watches.restore()
    let progress = try #require(batch.batchPulls.first?.progress)
    try #require(batch.updateRollout(.record(flag: "saved_routes", percentage: "25"), account: "preview",
                                     batch: progress.id, revision: progress.revision))
    let updated = try #require(batch.batchPulls.first?.progress)
    try #require(batch.updateRollout(.confirm, account: "preview", batch: updated.id, revision: updated.revision))
    try await captureWebBoard(batch, in: directory, rollout: true)
    try await captureMacBoard(batch, in: directory, name: "rollout", rollout: true)
    try await checkRolloutForms(batch)
}

@MainActor private func checkRolloutForms(_ state: AppState) async throws {
    let saved = state.annotations
    let html = WebPages.list([], repositories: [], rollout: state.rollout, showingRollout: true)
    try await withWebPage(html, appearance: .aqua) { web, _ in
        state.annotations = saved
        state.mergeLookup = { key in
            VerifiedMerge(url: "https://github.com/" + key.replacingOccurrences(of: "#", with: "/pull/"), mergedAt: .now)
        }
        @MainActor func submit(_ command: String, value: String = "") async throws {
            let result = try await web.evaluateJavaScript("""
            (() => {
                const form = document.querySelector('input[name=cmd][value=\(command)]').form;
                const input = form.querySelector('input:not([type=hidden])');
                if (input) input.value = '\(value)';
                return new URLSearchParams(new FormData(form)).toString();
            })()
            """)
            let fields = WebPages.form(try #require(result as? String))
            let key = try #require(fields["key"])
            let cmd = try #require(fields["cmd"])
            try #require(state.runFromWeb(key: key, command: cmd, fields: fields) == "/?rollout=1")
            await state.mergeCheck?.task.value
        }
        try await submit("saveFlags", value: "map_v2, saved_routes")
        #expect(state.annotations["sample/atlas#140"]?.rollouts["preview"]?.manualFlags == ["map_v2", "saved_routes"])
        try await submit("retryPull")
        #expect(state.annotations["sample/trails#21"]?.rollouts["preview"]?.merge != nil)
        try await submit("confirmPull")
        try await submit("removePull")
        try await submit("addPull", value: "https://github.com/sample/routes/pull/12")
        let shipped = state.batchPulls.flatMap(\.shipped).map(\.id)
        #expect(shipped.contains("sample/trails#20"))
        #expect(!shipped.contains("sample/maps#16"))
        #expect(shipped.contains("sample/routes#12"))
    }
}

@MainActor private func visibleText(in view: NSView) throws -> [String] {
    let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width) * 3,
                                              pixelsHigh: Int(view.bounds.height) * 3, bitsPerSample: 8,
                                              samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                              colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    bitmap.size = view.bounds.size
    view.cacheDisplay(in: view.bounds, to: bitmap)
    let request = VNRecognizeTextRequest()
    request.usesLanguageCorrection = false
    try VNImageRequestHandler(cgImage: #require(bitmap.cgImage)).perform([request])
    return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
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
    let list = try #require(table(in: host))
    try #require(list.numberOfRows == 1)
    try runHover(window: window, board: #require(list.enclosingScrollView))
}

@MainActor private func runHover(window: NSWindow, board: NSScrollView) throws {
    let original = try #require(CGEvent(source: nil)?.location)
    let screenHeight = try #require(NSScreen.screens.first).frame.maxY
    // The lone warning sits one caption above the board, regardless of the tab strip height.
    let frame = board.convert(board.bounds, to: nil)
    let point = NSPoint(x: frame.midX, y: frame.maxY + 8 + NSFont.smallSystemFontSize / 2)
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
            CGWarpMouseCursorPosition(original)
            do {
                let panel = try #require(NSApp.windows.first { $0 !== window && $0.isVisible }?.contentView)
                let lines = try visibleText(in: panel)
                let expected = ["alpha: 8 GiB free", "beta: 18 GiB free", "failed: Check failed", "offline: Stopped"]
                if expected.allSatisfy(lines.contains) { exit(42) }
                Issue.record("Unexpected disk tooltip: \(lines)")
            } catch {
                Issue.record(error)
            }
            exit(1)
        }
    }
    NSApp.run()
}

@MainActor private func loadWebBoard(_ board: String) async throws -> WKWebView {
    let html = board.replacingOccurrences(of: "\"/logo.svg\"", with: "\"data:,\"")
        .replacingOccurrences(of: "<script src=\"/app.js\"></script>", with: """
        <script>
        Object.defineProperty(document, 'hidden', {value: false});
        window.timers = {};
        window.setInterval = (callback, delay) => timers[delay] = callback;
        \(WebPages.script)
        </script>
        """)
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 2560, height: 700), configuration: configuration)
    _ = try #require(web.loadHTMLString(html, baseURL: URL(string: "https://board.invalid/")))
    for _ in 0..<250 {
        if !web.isLoading { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    try #require(!web.isLoading)
    return web
}

@MainActor private func checkWebBoardNavigation() async throws {
    _ = NSApplication.shared
    let pr = item(42, String(repeating: "Keep downloaded maps available offline ", count: 5), .success, .none)
    let state = AppState(previewItems: [pr])
    state.chats[pr.key] = ChatThread(base: "chat")
    state.codespaceTests[pr.key] = CodespaceTest(status: .running, startedAt: Date(), updatedAt: Date())
    let row = state.webRow(pr)
    let panel = WebItem(row: row, menu: [], notes: "", run: nil, test: nil, chat: state.chats[pr.key],
                        canRunAgent: false, buildDisabled: false, pane: .chat, canChat: true)
    let tabs = (1...20).map { BoardTab(id: UUID(), name: "Region \($0)", includeNew: true, visible: []) }
    let board = WebPages.list([
        BoardEntry(id: "group", depth: 0, content: .heading("Maps")),
        BoardEntry(id: "nested", depth: 1, content: .heading("Regions")),
        BoardEntry(id: pr.key, depth: 2, content: .item(row, childCount: 0))
    ], repositories: state.boardRepositories, rollout: RolloutSnapshot(revision: UUID(), sections: []), boardTabs: tabs)
    let web = try await loadWebBoard(board)
    let boardVisible = try await web.callAsyncJavaScript("""
    const strip = document.querySelector('.tabs section');
    const board = strip.querySelector('a[aria-current]').getBoundingClientRect();
    return strip.scrollWidth > strip.clientWidth && board.left >= strip.getBoundingClientRect().left;
    """, arguments: [:], in: nil, contentWorld: .page)
    #expect(boardVisible as? Bool == true)
    for width in [390, 768, 1180, 1600] {
        web.setFrameSize(NSSize(width: width, height: 700))
        let fits = try await web.callAsyncJavaScript("""
        const rect = selector => document.querySelector(selector).getBoundingClientRect();
        const title = rect('.title'), pills = rect('.pillcell');
        return location.pathname === '/' && innerWidth === width &&
          document.documentElement.scrollWidth <= width &&
          document.querySelectorAll('.pillcell .pill').length >= 2 &&
          rect('.board').width === rect('.tabs').width && rect('.tabs').width === rect('header').width &&
          rect('.board').width <= 1100 &&
          (width < 800 ? pills.top >= title.bottom : title.width > 400 && pills.left >= title.right);
        """, arguments: ["width": width], in: nil, contentWorld: .page)
        #expect(fits as? Bool == true, "Board width \(width)")
    }
    let result = try await web.callAsyncJavaScript("""
    const refresh = timers[\(AppState.boardRefreshSeconds * 1000)];
    const poll = timers[3000];
    const response = text => ({ok: true, url: location.href, text: async () => text});
    const wait = () => new Promise(resolve => setTimeout(resolve, 300));
    const repos = document.querySelector('.repos');
    const link = document.querySelector('.board a[href*="pane=chat"]');
    const drafts = document.createElement('section');
    drafts.className = 'rollout-pulls';
    drafts.innerHTML = '<input name="pullURL"><input name="pullFlags" value="gate">';
    document.body.append(drafts);
    let fetched = false;
    window.fetch = async () => { fetched = true; return response(''); };
    for (const input of drafts.querySelectorAll('input')) {
      input.focus();
      input.value = input.name === 'pullURL' ? 'https://github.com/team/app/pull/2' : '';
      input.dispatchEvent(new Event('input', {bubbles: true}));
      input.blur();
      await refresh();
      if (fetched) return 'polled with unsaved ' + input.name;
      input.remove();
    }
    drafts.remove();
    let release;
    window.fetch = () => new Promise(resolve => release = resolve);
    const pending = refresh();
    repos.querySelector('summary').click();
    release(response(''));
    await pending;
    if (!repos.isConnected || !repos.open) return 'lost picker';
    document.dispatchEvent(new KeyboardEvent('keydown', {key: 'Escape'}));
    if (repos.open || document.activeElement !== repos.querySelector('summary')) return 'picker focus';
    document.activeElement.blur();
    let intercepted;
    window.addEventListener('click', e => { intercepted = e.defaultPrevented; e.preventDefault(); }, {once: true});
    link.dispatchEvent(new MouseEvent('click', {bubbles: true, cancelable: true, metaKey: true}));
    if (intercepted !== false) return 'modified click';
    const navigating = refresh();
    link.focus();
    release(response(''));
    await navigating;
    if (document.activeElement !== link) return 'lost keyboard focus';
    link.blur();
    release = null;
    const updating = refresh();
    window.fetch = async href => response(href.startsWith('/actions') ? actions : detail);
    link.click();
    await wait();
    release(response(''));
    await updating;
    const layer = document.querySelector('.layer:modal');
    // Offscreen WebKit can pause the slide-in transform. Check the final layout box.
    if (!layer || layer.offsetWidth !== 740 || layer.offsetLeft + layer.offsetWidth !== innerWidth ||
        getComputedStyle(document.documentElement).overflowY !== 'hidden') return 'desktop panel';
    link.focus();
    if (document.activeElement !== layer.querySelector('.back')) return 'modal focus';
    const previous = layer.querySelector('main');
    await poll();
    if (previous.isConnected) return 'idle panel did not refresh';
    const box = layer.querySelector('textarea');
    window.fetch = () => new Promise(resolve => release = resolve);
    release = null;
    const polling = poll();
    box.value = 'unfinished';
    release(response(detail));
    await polling;
    if (!box.isConnected || box.value !== 'unfinished') return 'lost draft';
    window.fetch = async () => response(actions);
    layer.querySelector('.more').click();
    await wait();
    const menu = document.querySelector('.layer:last-child .menu');
    if (!menu || getComputedStyle(menu).columnCount !== 'auto') return 'actions';
    menu.closest('.layer').querySelector('.back').click();
    await wait();
    if (document.activeElement !== layer.querySelector('.more') || !box.isConnected) return 'nested back';
    return 'ok';
    """, arguments: ["actions": WebPages.actions(panel), "detail": WebPages.detail(panel)], in: nil, contentWorld: .page)
    try #require(result as? String == "ok", "\(String(describing: result))")
    web.setFrameSize(NSSize(width: 390, height: 700))
    let closed = try await web.callAsyncJavaScript("""
    const layer = document.querySelector('.layer');
    if (layer.offsetWidth !== 390 || layer.scrollWidth > 390) return false;
    layer.dispatchEvent(new Event('cancel', {cancelable: true}));
    await new Promise(resolve => setTimeout(resolve, 300));
    return !document.querySelector('.layer') && document.activeElement === document.querySelector('.board a[href*="pane=chat"]');
    """, arguments: [:], in: nil, contentWorld: .page)
    #expect(closed as? Bool == true)

    for (title, blocked) in [("Working Elsewhere", false), ("Blocked", true), ("Blocked", false)] {
        let actions = WebPages.actions(try #require(state.webItem(key: pr.key)))
        let submission = try await web.callAsyncJavaScript("""
        let posted;
        window.fetch = async (href, options) => {
          if (href === '/menu' && options.method === 'POST') posted = options.body.toString();
          const html = href === '/actions?key=' + key ? actions : board;
          return {ok: true, url: location.href, text: async () => html};
        };
        document.querySelector('.board a.more').click();
        await new Promise(resolve => setTimeout(resolve, 0));
        const buttons = document.querySelectorAll('.layer:modal .menu button');
        const button = [...buttons].find(b => b.firstChild.textContent === title);
        button.click();
        await new Promise(resolve => setTimeout(resolve, 0));
        return posted;
        """, arguments: ["actions": actions, "board": board, "key": WebPages.query(pr.key), "title": title],
             in: nil, contentWorld: .page)
        let fields = WebPages.form(try #require(submission as? String))
        let key = try #require(fields["key"])
        let command = try #require(fields["cmd"])
        try #require(state.runFromWeb(key: key, command: command, fields: fields) != nil)
        try #require(state.annotation(for: pr).workingElsewhere)
        try #require((state.annotation(for: pr).priority == .blocked) == blocked)
    }
}

@MainActor private func capturePlanReview(_ issue: WorkItem, run: AgentRun, state: AppState, in directory: URL) async throws {
    for (theme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
        let frame = NSRect(x: 0, y: 0, width: 820, height: 740)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = try #require(NSAppearance(named: appearance))
        let host = NSHostingView(rootView: AgentResults(pr: issue, run: run, state: state)
            .background(Color(nsColor: .windowBackgroundColor)))
        window.contentView = host
        window.setContentSize(frame.size)
        try capture(host, in: window, to: directory.appendingPathComponent("plan-\(theme).png"))
        let lines = try visibleText(in: host)
        #expect(lines.contains { $0.contains("Save zoom per map") })
    }

    let item = WebItem(row: state.webRow(issue), menu: [], notes: "", run: run, test: nil, chat: nil,
                       canRunAgent: true, buildDisabled: false, pane: .agent, canChat: false)
    try await withWebPage(WebPages.detail(item), appearance: .aqua) { web, width in
        try await capture(web, to: directory.appendingPathComponent("plan-web-\(width).png"))
        let visible = try await web.evaluateJavaScript("""
        document.querySelector('textarea[name="a_default"]').getBoundingClientRect().top < innerHeight &&
        document.querySelector('textarea[name="a_scope"]').getBoundingClientRect().bottom <
          document.querySelector('ol').getBoundingClientRect().top
        """)
        #expect(visible as? Bool == true)
    }
}

@MainActor private func withWebPage(_ source: String, appearance: NSAppearance.Name,
                                    check: @MainActor (WKWebView, Int) async throws -> Void) async throws {
    // Serve the same assets from disk without starting a listener or pairing a device.
    let assets = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: assets) }
    let html = source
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
        web.appearance = try #require(NSAppearance(named: appearance))
        _ = try #require(web.loadFileURL(page, allowingReadAccessTo: assets))
        for _ in 0..<250 {
            if !web.isLoading { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(!web.isLoading)
        let dark = try await web.evaluateJavaScript("matchMedia('(prefers-color-scheme: dark)').matches")
        #expect(dark as? Bool == (appearance == .darkAqua))
        try await check(web, width)
    }
}

@MainActor private func capture(_ web: WKWebView, to url: URL) async throws {
    let image = try await web.takeSnapshot(configuration: nil)
    let bitmap = try #require(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
    let png = try #require(bitmap.representation(using: .png, properties: [:]))
    try png.write(to: url)
}

@MainActor private func captureWebBoard(_ state: AppState, in directory: URL, prefix: String = "", rollout: Bool = false,
                                        appearance: NSAppearance.Name = .aqua) async throws {
    let html = WebPages.list(state.webRows(), repositories: state.boardRepositories, autoOnAllowed: false,
                             rollout: state.rollout, showingRollout: rollout, boardTabs: state.boardTabs)
    try await withWebPage(html, appearance: appearance) { web, width in
        let rows = try await web.evaluateJavaScript("document.querySelectorAll('.\(rollout ? "rollout" : "board") > li').length")
        try #require(rows as? Int == (rollout ? 3 : state.pullRequests.count))
        let ordered = try await web.evaluateJavaScript("""
        [...document.querySelectorAll('main > ul > li')].every((row, i, rows) =>
          !i || row.getBoundingClientRect().top >= rows[i - 1].getBoundingClientRect().bottom) &&
          document.documentElement.scrollWidth <= innerWidth
        """)
        #expect(ordered as? Bool == true)
        if rollout {
            let fits = try await web.evaluateJavaScript("""
            document.documentElement.scrollWidth <= innerWidth &&
              document.querySelectorAll('.progress input[type=number]').length === 3 &&
              document.querySelectorAll('.watch form').length === 3 &&
              document.querySelectorAll('.watch .problem a').length === 1 &&
              document.querySelectorAll('.watch .quiet').length === 1 &&
              document.body.innerText.includes('Last reported: 25%') && document.body.innerText.includes('Full rollout confirmed') &&
              !!document.querySelector('input[name=pullURL]') && document.querySelectorAll('input[name=pullFlags]').length === 4 &&
              !!document.querySelector('input[value=confirmPull]') && !!document.querySelector('input[value=removePull]') &&
              document.querySelectorAll('.rollout strong').length === 2 &&
              document.querySelectorAll('.rollout .member').length === 4 &&
              !document.querySelector('.rollout li:last-child code') &&
              document.querySelector('.rollout li:last-child').innerText.includes("No flags needed") &&
              document.querySelector('.rollout li:last-child').innerText.includes("Couldn't verify issue")
            """)
            try #require(fits as? Bool == true)
            try await capture(web, to: directory.appendingPathComponent("\(prefix)rollout-web-\(width).png"))
            let posted = try await web.evaluateJavaScript("""
            (() => {
              let body;
              window.fetch = (_, options) => { body = options.body.toString(); return new Promise(() => {}); };
              document.querySelector('.watch button[value="extend"]').click();
              return body;
            })()
            """)
            let oldEnd = try #require(state.rollout?.sections.first?.watch?.end)
            let body = try #require(posted as? String)
            try #require(state.watchFromWeb(body))
            #expect(state.rollout?.sections.first?.watch?.end == oldEnd.addingTimeInterval(7200))
            return
        } else if let blocked = state.pullRequests.first(where: { state.annotation(for: $0).priority == .blocked }) {
            let opacity = try await web.evaluateJavaScript("""
            (() => {
                const next = new DOMParser().parseFromString(document.documentElement.outerHTML, 'text/html');
                document.head.querySelectorAll('style').forEach(style => style.remove());
                document.body.replaceChildren(...next.body.childNodes);
                const row = document.getElementById('\(WebPages.anchor(blocked.key))');
                const effective = el => el ? Number(getComputedStyle(el).opacity) * effective(el.parentElement) : 1;
                return ['.main', '.pill', '.more'].map(selector => effective(row.querySelector(selector)));
            })()
            """)
            let expected = [0.55, state.boardColorScheme == .classic ? 0.55 : 1.0, 0.33]
            #expect(opacity as? [Double] == expected)
        }
        try await capture(web, to: directory.appendingPathComponent("\(prefix)web-\(width).png"))
        let creation = try await web.evaluateJavaScript("""
        (() => {
          const plus = document.querySelector('.tabs summary');
          if (plus.getBoundingClientRect().right > innerWidth || document.documentElement.scrollWidth > innerWidth) return null;
          plus.click();
          const form = document.querySelector('.tabs details[open] form');
          form.elements.name.value = 'Routes';
          const fields = new URLSearchParams(new FormData(form)).toString();
          plus.click();
          return fields;
        })()
        """)
        let fieldsForTab = WebPages.form(try #require(creation as? String))
        let preview = AppState(previewItems: state.pullRequests)
        for field in ["unread", "hideRequested"] {
            let submission = try await web.evaluateJavaScript("""
            (() => {
              const button = document.querySelector('button.\(field)[aria-pressed=false]');
              if (!button || button.getBoundingClientRect().right > innerWidth) return null;
              return new URLSearchParams(new FormData(button.form)).toString();
            })()
            """)
            let fields = WebPages.form(try #require(submission as? String))
            #expect(preview.filterFromWeb(fields))
        }
        #expect(preview.unreadOnly(in: nil))
        #expect(preview.hideRequested(in: nil))
        preview.setUnreadOnly(false, in: nil)
        preview.setHideRequested(false, in: nil)
        let location = preview.editTabFromWeb(fieldsForTab, target: nil)
        let created = try #require(preview.boardTabs.first)
        #expect(location == "/?tab=\(created.id)")
        #expect(created.includeNew && created.name == "Routes")
        if state.pullRequests.contains(where: { $0.number == 42 }) {
            let cancelled = try await web.evaluateJavaScript("""
            (() => {
              const button = document.querySelector('button.merge');
              button.focus();
              button.click();
              const dialog = document.querySelector('dialog[open]');
              if (!dialog || !dialog.textContent.includes('sample/atlas#42 into main')) return false;
              const submit = dialog.querySelector('form[method=post] button');
              if (submit.value !== 'SQUASH' || !submit.textContent.includes('Merge now')) return false;
              let posted = false;
              submit.form.addEventListener('submit', event => { event.preventDefault(); posted = true; });
              dialog.querySelector('[autofocus]').click();
              return !dialog.open && !posted && document.activeElement === button;
            })()
            """)
            #expect(cancelled as? Bool == true)
        }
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
        #expect(preview.filterFromWeb(fields, in: created.id))
        #expect(preview.boardRows(in: created.id).isEmpty)
        #expect(!preview.boardRows().isEmpty)
        let dialogs = ["a-b/c#42", "a/b-c#42"].enumerated().map { index, key in
            WebPages.mergeButton(MergeOffer(id: "\(index)", key: key, head: "abc", base: "main", actions: [.squash]))
        }.joined()
        let labelled = try await web.callAsyncJavaScript("""
        document.body.innerHTML = html;
        const dialogs = [...document.querySelectorAll('dialog')];
        return dialogs.length === 2 && dialogs.every(dialog =>
          dialog.contains(document.getElementById(dialog.getAttribute('aria-labelledby'))));
        """, arguments: ["html": dialogs], in: nil, contentWorld: .page)
        #expect(labelled as? Bool == true)
    }
}

@MainActor private func captureMacBoard(_ state: AppState, in directory: URL, name: String, rollout: Bool = false) async throws {
    let expected = rollout ? 3 : state.pullRequests.count
    for (theme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
        for (size, width, height) in [("wide", 1180, 420), ("narrow", 610, 565)] {
            let frame = NSRect(x: 0, y: 0, width: width, height: rollout ? 940 : height)
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = try #require(NSAppearance(named: appearance))
            let host = NSHostingView(rootView: ContentView(state: state, showingRollout: rollout).background(Color(nsColor: .windowBackgroundColor)))
            window.contentView = host
            window.setContentSize(frame.size)

            try await waitForRows(expected, in: host, window: window)
            try capture(host, in: window, to: directory.appendingPathComponent("\(name)-\(size)-\(theme).png"))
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
