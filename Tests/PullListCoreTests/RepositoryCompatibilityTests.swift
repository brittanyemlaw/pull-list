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
    {"data":{"results":{"issueCount":5,"pageInfo":{"hasNextPage":false},"nodes":[null,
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
    let result = try await GitHubClient.search(filter: "author:@me") { _, variables in
        sizes.append(try #require(variables["first"] as? Int))
        if sizes.count == 1 {
            #expect(variables["after"] == nil)
            return (Data(#"{"data":{"results":{"issueCount":6,"pageInfo":{"hasNextPage":true,"endCursor":"next"},"nodes":[{},{},{},{},{}]}}}"#.utf8), [])
        }
        #expect(variables["after"] as? String == "next")
        let json = """
        {"data":{"results":{"issueCount":6,"pageInfo":{"hasNextPage":false},"nodes":[{"number":6}]}},
         "errors":[{"path":["results","nodes",0,"reviewDecision"]}]}
        """
        return (Data(json.utf8), ["missing review"])
    }
    #expect(sizes == [5, 5])
    #expect(result.warnings == ["missing review"])
    let first = try #require(result.pages.first)
    let last = try #require(result.pages.last)
    #expect(first.isComplete(at: 0))
    #expect(!last.isComplete(at: 0))
    #expect(last.data.results.nodes.compactMap { $0?.number } == [6])
}

@Test func boardCombinesAllSearchPagesBeforeLinkingIssues() async throws {
    let board = try await GitHubClient.fetch { _, variables in
        if let ids = variables["ids"] as? [String] {
            #expect(ids == ["child"])
            let json = #"{"data":{"results":[{"id":"child","number":32,"state":"OPEN","parent":{"id":"i31"}}]}}"#
            return (Data(json.utf8), [])
        }
        let filter = try #require(variables["q"] as? String)
        let issues = filter.contains("is:issue")
        let authored = filter.contains("author:@me")
        let size = try #require(variables["first"] as? Int)
        #expect(size == (issues ? 30 : 5))
        let start = try #require(Int(variables["after"] as? String ?? "0"))
        let count = issues ? 32 : authored ? 31 : 16
        let end = min(start + size, count)
        let nodes = (start..<end).map { index -> String in
            if issues && index == 31 {
                return """
                {"id":"i31","number":31,"subIssues":{"nodes":[{"id":"child","state":"OPEN","assignees":{"nodes":[]}}]},
                 "timelineItems":{"nodes":[{"source":{"id":"p31","state":"OPEN"}}]}}
                """
            }
            let number = issues ? min(index + 1, 30) : index + (authored ? 1 : 16)
            return #"{"id":"\#(issues ? "i" : "p")\#(number)","number":\#(number)}"#
        }
        let json = """
        {"data":{"results":{"issueCount":\(count),"pageInfo":{"hasNextPage":\(end < count),"endCursor":"\(end)"},
        "nodes":[\(nodes.joined(separator: ","))]}}}
        """
        return (Data(json.utf8), issues && start > 0 ? ["partial issue detail"] : [])
    }
    #expect(board.items.count == 63)
    #expect(board.details.count == 32)
    let child = try #require(board.items.first { $0.id == "child" })
    #expect(child.relations == [.subIssue])
    #expect(child.parentID == "i31")
    let pull = try #require(board.items.first { $0.id == "p31" })
    #expect(pull.relations == [.authored, .assigned])
    #expect(pull.parentID == "i31")
    #expect(board.warnings == ["partial issue detail"])
}

@Test func boardLinksPullRequestsFromLaterChildBatches() async throws {
    let board = try await GitHubClient.fetch { _, variables in
        if let ids = variables["ids"] as? [String] {
            #expect(ids.count <= 100)
            let children = ids.map { id in
                let link = id == "c101" ? #"{"source":{"id":"pull","state":"OPEN"}}"# : ""
                return #"{"id":"\#(id)","number":\#(id.dropFirst()),"timelineItems":{"nodes":[\#(link)]}}"#
            }
            let json = #"{"data":{"results":[\#(children.joined(separator: ","))]}}"#
            return (Data(json.utf8), [])
        }
        let filter = try #require(variables["q"] as? String)
        guard filter.contains("is:issue") else {
            let json = #"{"data":{"results":{"issueCount":1,"pageInfo":{"hasNextPage":false},"nodes":[{"id":"pull","number":300}]}}}"#
            return (Data(json.utf8), [])
        }
        let start = try #require(Int(variables["after"] as? String ?? "0"))
        let end = min(start + 30, 101)
        let parents = (start..<end).map { index in
            #"{"id":"i\#(index)","number":\#(index + 102),"subIssues":{"nodes":[{"id":"c\#(index + 1)","state":"OPEN"}]}}"#
        }
        let json = """
        {"data":{"results":{"issueCount":101,"pageInfo":{"hasNextPage":\(end < 101),"endCursor":"\(end)"},
        "nodes":[\(parents.joined(separator: ","))]}}}
        """
        return (Data(json.utf8), [])
    }
    #expect(board.items.filter { $0.relations == [.subIssue] }.count == 101)
    let pull = try #require(board.items.first { $0.id == "pull" })
    #expect(pull.parentID == "c101")
}

@Test(arguments: [1000, 1001])
func searchWarnsOnlyWhenGitHubExcludesMatches(count: Int) async throws {
    var offset = 0
    let result = try await GitHubClient.search(filter: "author:@me") { _, _ in
        offset += 5
        let json = """
        {"data":{"results":{"issueCount":\(count),"pageInfo":{"hasNextPage":\(offset < 1000),"endCursor":"\(offset)"},
        "nodes":[{},{},{},{},{}]}}}
        """
        return (Data(json.utf8), [])
    }
    #expect(offset == 1000)
    #expect(result.warnings.isEmpty == (count == 1000))
}

@Test @MainActor func boardRejectsFailedSecondIssuePage() async throws {
    let state = AppState(previewItems: [])
    await state.refresh {
        try await GitHubClient.fetch { _, variables in
            let filter = try #require(variables["q"] as? String)
            let node = filter.contains("is:issue")
                ? #"{"id":"issue","number":1,"timelineItems":{"nodes":[{"source":{"id":"pull","state":"OPEN"}}]}}"#
                : #"{"id":"pull","number":2}"#
            let json = """
            {"data":{"viewer":{"id":"me"},"results":{"issueCount":1,"pageInfo":{"hasNextPage":false},"nodes":[\(node)]}}}
            """
            return (Data(json.utf8), [])
        }
    }
    let previous = state.pullRequests
    try #require(previous.map(\.id).sorted() == ["issue", "pull"])
    try #require(previous.first { $0.id == "pull" }?.parentID == "issue")

    await state.refresh {
        try await GitHubClient.fetch { _, variables in
            let filter = try #require(variables["q"] as? String)
            if !filter.contains("is:issue") {
                return (Data(#"{"data":{"results":{"issueCount":0,"pageInfo":{"hasNextPage":false},"nodes":[]}}}"#.utf8), [])
            }
            if variables["after"] as? String == "next" { throw GitHubError(message: "page failed") }
            let json = """
            {"data":{"viewer":{"id":"me"},"results":{"issueCount":2,"pageInfo":{"hasNextPage":true,"endCursor":"next"},
             "nodes":[{"id":"newIssue","number":3}]}}}
            """
            return (Data(json.utf8), [])
        }
    }
    #expect(state.errorMessage == "page failed")
    #expect(state.pullRequests == previous)
    #expect(state.pullRequests.first { $0.id == "pull" }?.parentID == "issue")
}

@Test(arguments: [[nil], [""], ["a", "b", "a"]] as [[String?]])
func pullSearchRejectsAnIncompleteBoardWhenPaginationStalls(cursors: [String?]) async {
    await #expect(throws: GitHubError.self) {
        var index = 0
        return try await GitHubClient.search(filter: "author:@me") { _, _ in
            try #require(index < cursors.count)
            let cursor = cursors[index].map { "\"\($0)\"" } ?? "null"
            index += 1
            let json = """
            {"data":{"results":{"issueCount":20,"pageInfo":{"hasNextPage":true,"endCursor":\(cursor)},"nodes":[{}]}}}
            """
            return (Data(json.utf8), [])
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
