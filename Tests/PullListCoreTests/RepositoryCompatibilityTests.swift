import AppKit
import SwiftUI
import Testing
@testable import PullListCore

@Test func newIssueRequiresAnExactRepositoryAndNonblankTitle() throws {
    for repository in ["*", "owner", "owner/repo/issues", "owner/..", "owner/repo?x"] {
        #expect(GitHubClient.NewIssue(repository: repository, title: "Bug", body: "", assignToMe: false) == nil)
    }
    #expect(GitHubClient.NewIssue(repository: "team/project", title: " \n", body: "Bug", assignToMe: true) == nil)
    let issue = try #require(GitHubClient.NewIssue(repository: " Team/Project ", title: " Bug ", body: "    code\n", assignToMe: true))
    #expect(issue.repository == "Team/Project")
    #expect(issue.title == "Bug")
    #expect(issue.body == "    code\n")
}

@Test func issueCreationKeepsTheLinkWhenGitHubIgnoresAssignment() throws {
    let data = Data(#"{"number":7,"html_url":"https://github.com/team/project/issues/7","assignees":[]}"#.utf8)
    let issue = try GitHubClient.CreatedIssue(data: data, repository: "team/project", login: "me")
    #expect(issue.reference == "team/project#7")
    #expect(issue.url.absoluteString == "https://github.com/team/project/issues/7")
    #expect(!issue.assignedToMe)
    let assigned = Data(#"{"number":8,"html_url":"https://github.com/team/project/issues/8","assignees":[{"login":"me"}]}"#.utf8)
    #expect(try GitHubClient.CreatedIssue(data: assigned, repository: "team/project", login: "me").assignedToMe)
}

@MainActor
func checkNewIssueSheet(state: AppState, repository: String, search: String? = nil,
                        collapsed: Set<String> = []) async throws {
    let board = NSHostingView(rootView: ContentView(state: state, collapsed: collapsed))
    let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 420),
                          styleMask: .titled, backing: .buffered, defer: false)
    parent.contentView = board
    parent.makeKeyAndOrderFront(nil)
    defer {
        if let sheet = parent.attachedSheet { parent.endSheet(sheet) }
        parent.orderOut(nil)
    }

    func controls<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        if let control = view as? T { return [control] }
        return view.subviews.flatMap { controls(type, in: $0) }
    }
    @MainActor func waitForLayout(_ ready: @MainActor () -> Bool) async throws {
        for _ in 0..<100 {
            parent.layoutIfNeeded()
            parent.attachedSheet?.layoutIfNeeded()
            if ready() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(ready())
    }

    func replaceText(in field: NSTextField, with text: String, window: NSWindow) throws {
        try #require(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        window.makeFirstResponder(nil)
    }

    if let search {
        try await waitForLayout { controls(NSTableView.self, in: board).first?.numberOfRows == 2 }
        let field = try #require(controls(NSTextField.self, in: board).first {
            $0.placeholderString == "Search title or number"
        })
        try replaceText(in: field, with: search, window: parent)
    }
    try await waitForLayout { controls(NSTableView.self, in: board).first?.numberOfRows == 1 }
    // The + button is drawn by SwiftUI. Click its center in the wide board fixture.
    let point = NSPoint(x: 957, y: board.bounds.height - 25)
    func clickEvent(_ type: NSEvent.EventType) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                        timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: parent.windowNumber, context: nil,
                                        eventNumber: 0, clickCount: 1, pressure: 1))
    }
    let down = try clickEvent(.leftMouseDown)
    let up = try clickEvent(.leftMouseUp)
    NSApp.postEvent(up, atStart: true)
    parent.sendEvent(down)
    if let release = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true) {
        NSApp.sendEvent(release)
    }
    try await waitForLayout { parent.attachedSheet?.contentView != nil }
    let window = try #require(parent.attachedSheet)
    let host = try #require(window.contentView)
    try await waitForLayout { !controls(NSPopUpButton.self, in: host).isEmpty }
    let popup = try #require(controls(NSPopUpButton.self, in: host).first)
    // SwiftUI populates the menu on click. End tracking without waiting for user input.
    RunLoop.main.add(Timer(timeInterval: 0.2, repeats: false) { _ in
        MainActor.assumeIsolated { popup.menu?.cancelTracking() }
    }, forMode: .common)
    popup.performClick(nil)
    let menu = try #require(popup.menu)
    let index = try #require(menu.items.firstIndex { $0.title == repository })
    menu.performActionForItem(at: index)

    let field = try #require(controls(NSTextField.self, in: host).first {
        $0.placeholderString == "Repository (owner/repo)"
    })
    try await waitForLayout { field.stringValue == repository }
    try replaceText(in: field, with: "other/unlisted", window: window)

    state.pullRequests = []
    try await waitForLayout { controls(NSPopUpButton.self, in: host).isEmpty }
    #expect(field.isDescendant(of: host))
    #expect(field.stringValue == "other/unlisted")
}

@MainActor
@Test func issueRepositorySuggestionsCountEachBoardItemOnce() {
    let other = pull(repo: "team/alpha")
    let state = AppState(previewItems: [
        other, other,
        pull(repo: "team/beta", number: 2),
        pull(repo: "team/beta", number: 3),
        pull(repo: "Team/Zebra", number: 4),
        pull(repo: "team/zebra", number: 5, kind: .issue),
        pull(repo: "TEAM/Zebra", number: 6, kind: .issue, relation: .subIssue),
    ])
    #expect(state.issueRepositorySuggestions == ["team/zebra", "team/beta", "team/alpha"])
}

@MainActor
@Test func issueRepositorySuggestionsBreakTiesAlphabeticallyBeforeLimiting() {
    let repos = (0...10).map { "team/repo-\($0)" }
    let state = AppState(previewItems: repos.reversed().map { pull(repo: $0) })
    #expect(state.issueRepositorySuggestions == Array(repos.sorted().prefix(10)))
}

@MainActor
@Test func issueRepositorySuggestionsSkipInvalidRepositories() {
    let state = AppState(previewItems: [])
    #expect(state.issueRepositorySuggestions.isEmpty)
    state.pullRequests = ["", "*", "owner", "owner/..", "owner/repo/issues"].map { pull(repo: $0) }
    #expect(state.issueRepositorySuggestions.isEmpty)
}

private func pull(
    repo: String = "team/project", number: Int = 7, kind: ItemKind = .pullRequest, relation: Relation = .assigned,
    checks: CheckState = .none, review: ReviewState = .none, mergeable: String? = "MERGEABLE",
    oid: String? = nil, fork: Bool? = false
) -> WorkItem {
    var item = WorkItem(
        id: "\(repo)#\(number)", kind: kind, number: number, title: "", repo: repo, url: "",
        isDraft: false, updatedAt: .distantPast, checks: checks, review: review, copilot: .absent,
        lastFeedbackAt: nil, mergeable: mergeable, lanes: [:], queueState: nil, queuePosition: nil,
        headOid: oid, checksDeferred: false, headCommittedAt: nil, copilotReviewedAt: nil, relations: [relation]
    )
    item.baseRef = "release/next"
    item.headRef = "topic"
    item.isCrossRepository = fork
    item.mergeStateStatus = "CLEAN"
    return item
}

@Test func missingGatesNeedPositiveMergeEvidence() {
    #expect(pull().readyToShip)
    #expect(pull(checks: .success).readyToShip)
    #expect(pull(review: .approved).readyToShip)
    #expect(!pull(checks: .unknown).readyToShip)
    #expect(!pull(review: .unknown).readyToShip)
    #expect(!pull(review: .reviewRequired).readyToShip)
    #expect(!pull(review: .changesRequested).readyToShip)
    #expect(!pull(checks: .pending).readyToShip)
    #expect(!pull(mergeable: "UNKNOWN").readyToShip)
    #expect(!pull(mergeable: "CONFLICTING").readyToShip)
    var item = pull()
    item.mergeStateStatus = nil
    #expect(!item.readyToShip)
    item.mergeStateStatus = "BLOCKED"
    #expect(!item.readyToShip)
    item.mergeStateStatus = "CLEAN"
    item.pendingWorkflowRuns = [12]
    #expect(!item.readyToShip)
}

@Test func graphqlNullIsDifferentFromMissingOrErroredFields() throws {
    let json = """
    {"data":{"results":{"pageInfo":{"hasNextPage":false},"nodes":[null,
      {"baseRef":{"name":"trunk","branchProtectionRule":null,"refUpdateRule":null},"reviewDecision":null,
       "commits":{"nodes":[{"commit":{"status":null,"statusCheckRollup":null}}]}},
      {"baseRef":{"name":"trunk","branchProtectionRule":null,"refUpdateRule":null},
       "commits":{"nodes":[{"commit":{"status":null}}]}},
      {"baseRef":{"name":"trunk","branchProtectionRule":null,"refUpdateRule":null},"reviewDecision":null},
      {"baseRef":{"name":"trunk","branchProtectionRule":{"requiresApprovingReviews":true,
        "requiresStatusChecks":false,"requiredStatusCheckContexts":null},"refUpdateRule":null},"reviewDecision":null}
    ]}},"errors":[{"path":["results","nodes",3,"reviewDecision"]}]}
    """
    let response = try JSONDecoder().decode(GitHubClient.Response.self, from: Data(json.utf8))
    let nodes = response.data.results.nodes
    let simple = try #require(nodes[1])
    #expect(simple.reviewState(complete: response.isComplete(at: 1)) == .none)
    #expect(simple.hasCompleteChecks)
    let missing = try #require(nodes[2])
    #expect(missing.reviewState(complete: response.isComplete(at: 2)) == .unknown)
    #expect(!missing.hasCompleteChecks)
    let errored = try #require(nodes[3])
    #expect(errored.reviewState(complete: response.isComplete(at: 3)) == .unknown)
    let protected = try #require(nodes[4])
    #expect(protected.reviewState(complete: response.isComplete(at: 4)) == .reviewRequired)
}

@Test func pullSearchFollowsCursorsAndKeepsErrorsOnTheirPage() async throws {
    var sizes: [Int] = []
    let result = try await GitHubClient.search(filter: "author:@me", limit: 7) { _, variables in
        sizes.append(try #require(variables["first"] as? Int))
        if sizes.count == 1 {
            #expect(variables["after"] == nil)
            return (Data(#"{"data":{"results":{"pageInfo":{"hasNextPage":true,"endCursor":"next"},"nodes":[{},{},{},{},{}]}}}"#.utf8), [])
        }
        #expect(variables["after"] as? String == "next")
        let json = """
        {"data":{"results":{"pageInfo":{"hasNextPage":false},"nodes":[{"number":6}]}},
         "errors":[{"path":["results","nodes",0,"reviewDecision"]}]}
        """
        return (Data(json.utf8), ["missing review"])
    }
    #expect(sizes == [5, 2])
    #expect(result.warnings == ["missing review"])
    let first = try #require(result.pages.first)
    let last = try #require(result.pages.last)
    #expect(first.isComplete(at: 0))
    #expect(!last.isComplete(at: 0))
    #expect(last.data.results.nodes.compactMap { $0?.number } == [6])
}

@Test func pullSearchStopsAtTheBoardLimitEvenWhenMorePagesExist() async throws {
    let result = try await GitHubClient.search(filter: "assignee:@me", limit: 5) { _, _ in
        (Data(#"{"data":{"results":{"pageInfo":{"hasNextPage":true,"endCursor":"next"},"nodes":[{},{},{},{},{}]}}}"#.utf8), [])
    }
    #expect(result.pages.count == 1)
    #expect(result.warnings == ["only the first 5 results for assignee:@me are shown"])
}

@Test func pullSearchRejectsAnIncompleteBoardWhenPaginationStalls() async {
    await #expect(throws: GitHubError.self) {
        try await GitHubClient.search(filter: "author:@me", limit: 15) { _, _ in
            (Data(#"{"data":{"results":{"pageInfo":{"hasNextPage":true,"endCursor":"same"},"nodes":[{}]}}}"#.utf8), [])
        }
    }
}

@Test func emptyCIRequiresCompleteRulesAndChecks() {
    let rules = GitHubClient.rulesetChecks(from: Data("[]".utf8))
    #expect(ChecksSummary.rollup([], required: [], confirmedEmpty: rules?.isEmpty == true).state == .none)
    let broken = GitHubClient.rulesetChecks(from: Data(#"[{"type":"required_status_checks"}]"#.utf8))
    #expect(ChecksSummary.rollup([], required: [], confirmedEmpty: broken?.isEmpty == true).state == .unknown)
    #expect(ChecksSummary.rollup([], required: [], truncated: true, confirmedEmpty: true).state == .unknown)
    #expect(ChecksSummary.rollup([], required: ["build"]).state == .pending)
    let cancelled = CheckContext(name: "build", status: "COMPLETED", conclusion: "CANCELLED", url: nil)
    #expect(ChecksSummary.rollup([cancelled], required: [], confirmedEmpty: true).state == .unknown)
}

@Test func forkChatUsesAPullRefAndCannotTargetAnOriginBranch() throws {
    let oid = String(repeating: "a", count: 40)
    let fork = pull(oid: oid, fork: true)
    #expect(fork.originHead == nil)
    #expect(fork.readOnlyChat)
    #expect(pull(oid: oid, fork: nil).originHead == nil)
    #expect(pull(oid: oid).originHead == "topic")
    var ambiguous = pull(oid: oid)
    ambiguous.headRef = ambiguous.baseRef
    #expect(ambiguous.originHead == nil)
    let permissions = CLIRunner.permissions(readOnly: fork.readOnlyChat)
    #expect(!permissions.contains("--allow-all-tools"))
    #expect(permissions.contains("--deny-tool=shell"))
    #expect(permissions.contains("--deny-tool=write"))
    let spec = try CodespaceRunner.chatSpec(fork, scope: "test")
    guard case .pull(let head) = spec.mode else {
        Issue.record("Expected a read-only PR checkout")
        return
    }
    #expect(!spec.needsWrite)
    #expect(head.ref == "refs/pull/7/head")
    #expect(head.oid == oid)
    #expect(throws: CLIRunner.Failure.self) { try CodespaceRunner.chatSpec(pull(fork: true), scope: "test") }
}

@Test func localCheckoutUsesRemoteDefaultAndVerifiedForkCommit() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    @discardableResult
    func git(_ args: String...) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.currentDirectoryURL = root
        process.arguments = Array(args)
        process.environment = ["GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"]
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CLIRunner.Failure(message: "git \(args)") }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
    }
    try git("init", "-q", "-b", "release/next", "remote")
    try git("-C", "remote", "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-q", "--allow-empty", "-m", "base")
    try git("-C", "remote", "branch", "topic")
    try git("clone", "-q", "remote", "clone")
    try git("-C", "clone", "remote", "set-head", "origin", "topic")
    let clone = root.appendingPathComponent("clone").path
    let tree = root.appendingPathComponent("chat").path
    let branch = try CLIRunner.defaultBranch(of: clone, hint: nil)
    #expect(branch == "release/next")
    try git("-C", "remote", "checkout", "-q", "-b", "fork")
    try git("-C", "remote", "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-q", "--allow-empty", "-m", "fork")
    let oid = try git("-C", "remote", "rev-parse", "HEAD")
    try git("-C", "remote", "update-ref", "refs/pull/7/head", oid)
    let head = try CLIRunner.PullHead(pull(oid: oid, fork: true))
    try CLIRunner.pullCheckout(head, in: clone, path: tree)
    let actual = try git("-C", tree, "rev-parse", "HEAD")
    let detached = try git("-C", tree, "rev-parse", "--abbrev-ref", "HEAD")
    #expect(actual == oid)
    #expect(detached == "HEAD")
    try git("-C", "remote", "update-ref", "refs/pull/7/head", "topic")
    #expect(throws: CLIRunner.Failure.self) { try CLIRunner.pullCheckout(head, in: clone, path: tree) }
    try git("-C", "remote", "symbolic-ref", "HEAD", "refs/heads/deleted")
    #expect(throws: CLIRunner.Failure.self) { try CLIRunner.defaultBranch(of: clone, hint: nil) }
}
