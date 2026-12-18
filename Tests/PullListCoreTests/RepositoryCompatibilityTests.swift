import Foundation
import Testing
@testable import PullListCore

private func pull(
    checks: CheckState = .none, review: ReviewState = .none, mergeable: String? = "MERGEABLE",
    oid: String? = nil, fork: Bool? = false
) -> WorkItem {
    var item = WorkItem(
        id: "pull", kind: .pullRequest, number: 7, title: "", repo: "team/project", url: "",
        isDraft: false, updatedAt: .distantPast, checks: checks, review: review, copilot: .absent,
        lastFeedbackAt: nil, mergeable: mergeable, lanes: [:], queueState: nil, queuePosition: nil,
        headOid: oid, checksDeferred: false, headCommittedAt: nil, copilotReviewedAt: nil, relations: [.assigned]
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

@Test @MainActor func pairedRequestsCannotUseDesktopControlsOrSendLocalInstructions() async throws {
    let state = AppState()
    state.signedIn = true
    var item = pull()
    item.pendingWorkflowRuns = [42]
    state.pullRequests = [item]
    func request(_ path: String, method: String = "GET", desktop: Bool = false,
                 fields: [String: String] = [:]) async throws -> PageResponse {
        try await DesktopHost.route(PageRequest(id: 1, desktop: desktop, method: method, path: path, fields: fields), state: state)
    }
    let local = try await request("/", desktop: true)
    let paired = try await request("/", fields: ["desktop": "true"])
    #expect(local.body.contains("/desktop/settings"))
    #expect(!paired.body.contains("/desktop/settings"))
    #expect(local.body.contains("value=\"approveWorkflows\""))
    #expect(!paired.body.contains("value=\"approveWorkflows\""))
    let forbidden = try await request("/desktop/export")
    #expect(forbidden.status == 404)
    let text = try await request("/panel", method: "POST", fields: ["key": item.key, "cmd": "send", "text": "Local instruction"])
    #expect(text.location == "/?refused=text")
    let auto = try await request("/auto", method: "POST", fields: ["on": "1"])
    #expect(auto.location == "/?refused=auto")
    #expect(!state.autoMode)
}

@Test func draggingRowsReordersOnlySiblingsAndKeepsChildrenTogether() {
    func issue(_ number: Int, parent: String? = nil) -> WorkItem {
        WorkItem(id: "\(number)", kind: .issue, number: number, title: "Example", repo: "team/project", url: "",
                 isDraft: false, updatedAt: .distantPast, checks: .none, review: .none, copilot: .absent,
                 lastFeedbackAt: nil, mergeable: nil, lanes: [:], queueState: nil, queuePosition: nil,
                 headOid: nil, checksDeferred: false, headCommittedAt: nil, copilotReviewedAt: nil, relations: [.assigned], parentID: parent)
    }
    var items = [issue(1), issue(2, parent: "1"), issue(3), issue(4, parent: "3"), issue(5, parent: "1")]
    let rows = BoardRow.rows(items)
    BoardRow.move(&items, visible: rows, from: IndexSet(integer: 1), to: 3)
    #expect(BoardRow.rows(items).map(\.id) == ["1", "5", "2", "3", "4"])
    BoardRow.move(&items, visible: BoardRow.rows(items), from: IndexSet(integer: 3), to: 0)
    #expect(BoardRow.rows(items).map(\.id) == ["3", "4", "1", "5", "2"])
}

@Test func graphqlNullIsDifferentFromMissingOrErroredFields() throws {
    let json = """
    {"data":{"results":{"nodes":[null,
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
        let git = try #require(CLIRunner.tool("git"))
        process.executableURL = git
        process.currentDirectoryURL = root
        process.arguments = Array(args)
        process.environment = CLIRunner.cleanEnvironment.merging([
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": root.appendingPathComponent("no-config").path
        ]) { _, value in value }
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
