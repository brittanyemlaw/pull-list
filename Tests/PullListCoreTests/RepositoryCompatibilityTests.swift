import Foundation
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

@Test func reviewFeedbackIncludesEarlierEditsAndHumanRepliesAcrossPages() async throws {
    let result = try await GitHubClient.search(filter: "author:@me", limit: 5) { _, variables in
        if variables["q"] != nil {
            let json = """
            {"data":{"results":{"pageInfo":{"hasNextPage":false},"nodes":[{"id":"pr","reviewThreads":{
              "pageInfo":{"hasNextPage":true,"endCursor":"more-threads"},"nodes":[{"id":"first","isResolved":true}]
            }}]}}}
            """
            return (Data(json.utf8), [])
        }
        if variables["id"] as? String == "pr" {
            #expect(variables["after"] as? String == "more-threads")
            let json = """
            {"data":{"node":{"reviewThreads":{"pageInfo":{"hasNextPage":false},"nodes":[
              {"id":"thread","isResolved":false,"comments":{"pageInfo":{"hasNextPage":true,"endCursor":"next"},"nodes":[
                {"id":"root","author":{"login":"copilot-pull-request-reviewer","__typename":"Bot"}},
                {"id":"older","lastEditedAt":"2026-12-19T12:00:00Z","author":{"login":"reviewer","__typename":"User"}}
              ]}}
            ]}}}}
            """
            return (Data(json.utf8), ["thread warning"])
        }
        #expect(variables["id"] as? String == "thread")
        #expect(variables["after"] as? String == "next")
        let json = """
        {"data":{"node":{"comments":{"pageInfo":{"hasNextPage":false},"nodes":[
          {"id":"agent","body":" (copilot): waiting","author":{"login":"owner","__typename":"User"}},
          {"id":"reply","body":"Dependency merged","author":{"login":"owner","__typename":"User"}}
        ]}}}}
        """
        return (Data(json.utf8), [])
    }
    let page = try #require(result.pages.first)
    #expect(result.warnings == ["thread warning"])
    let threads = try #require(page.data.results.nodes[0]?.reviewThreads?.nodes)
    #expect(threads.map(\.id) == ["first", "thread"])
    let thread = try #require(threads.last)
    #expect(thread.feedbackVersions == ["root:", "older:2026-12-19T12:00:00Z", "reply:"])
    #expect(!thread.awaitsAgent)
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
