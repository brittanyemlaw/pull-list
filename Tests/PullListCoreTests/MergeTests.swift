import Foundation
import Testing
@testable import PullListCore

private func eligible(_ actions: [MergeAction] = [.squash], head: String? = "abc", queued: Bool = false) -> WorkItem {
    var pr = item(42, "Map", .success, .approved, head: head, queued: queued)
    pr.mergeStateStatus = "CLEAN"
    pr.mergeOptions = actions
    pr.baseRef = "release/next"
    return pr
}

@Test func mergeRequiresMoreThanTheReadyBadge() {
    var pr = eligible()
    #expect(pr.mergeOffer != nil)
    for status in ["BLOCKED", "UNKNOWN", "BEHIND", "DIRTY", nil] {
        pr.mergeStateStatus = status
        #expect(pr.readyToShip && pr.mergeOffer == nil)
    }
    pr.mergeStateStatus = "CLEAN"
    pr.pendingWorkflowRuns = [10]
    #expect(pr.mergeOffer == nil)
    pr.pendingWorkflowRuns = []
    pr.baseRef = nil
    #expect(pr.mergeOffer == nil)
    #expect(eligible(head: nil).mergeOffer == nil)
    #expect(eligible([.queue], queued: true).mergeOffer == nil)
    #expect(eligible([]).mergeOffer == nil)
}

@Test func mergePolicyRequiresPermissionAndExplicitQueueStatus() throws {
    let json = """
    {"state":"OPEN","isMergeQueueEnabled":false,"mergeQueueEntry":null,
     "repository":{"nameWithOwner":"sample/atlas","viewerPermission":"WRITE","viewerDefaultMergeMethod":"SQUASH",
       "mergeCommitAllowed":true,"squashMergeAllowed":true,"rebaseMergeAllowed":false},
     "reviews":{"nodes":[]},"reviewThreads":{"pageInfo":{"hasNextPage":false},"nodes":[]},"reviewRequests":{"nodes":[]},
     "baseRef":{"name":"main","branchProtectionRule":null,"refUpdateRule":null,
       "rules":{"pageInfo":{"hasNextPage":false},"nodes":[RULES]}},
     "commits":{"nodes":[{"commit":{"status":null,"statusCheckRollup":null}}]}}
    """
    func options(_ from: String, _ to: String, rules: String = "") throws -> [MergeAction]? {
        let data = Data(json.replacingOccurrences(of: from, with: to).replacingOccurrences(of: "RULES", with: rules).utf8)
        return try JSONDecoder().decode(GitHubClient.Response.Node.self, from: data).mergeOptions
    }
    #expect(try options("WRITE", "MAINTAIN") == [.squash])
    #expect(try options("SQUASH", "REBASE") == [.merge, .squash])
    #expect(try options("hasNextPage\":false", "hasNextPage\":true") == nil)
    #expect(try options(#""branchProtectionRule":null"#, """
        "branchProtectionRule":{"requiresLinearHistory":true,"requiresApprovingReviews":false,
        "requiresStatusChecks":false,"requiredStatusCheckContexts":[]}
        """, rules: #"{"type":"PULL_REQUEST","parameters":{"allowedMergeMethods":["MERGE"]}}"#) == [])
    #expect(try options("SQUASH", "MERGE", rules: #"{"type":"REQUIRED_LINEAR_HISTORY"}"#) == [.squash])
    #expect(try options("WRITE", "ADMIN", rules: """
        {"type":"PULL_REQUEST","parameters":{"allowedMergeMethods":["MERGE","REBASE"]}}
        """) == [.merge])
    #expect(try options("WRITE", "READ") == nil)
    #expect(try options("viewerPermission", "missing") == nil)
    #expect(try options("mergeCommitAllowed", "missing") == nil)
    #expect(try options("OPEN", "CLOSED") == nil)
    #expect(try options("isMergeQueueEnabled", "missing") == nil)
    #expect(try options("mergeQueueEntry", "missing") == nil)
    #expect(try options("mergeQueueEntry\":null", "mergeQueueEntry\":{\"state\":\"QUEUED\"}") == nil)
    #expect(try options("isMergeQueueEnabled\":false", "isMergeQueueEnabled\":true") == [.queue])
}

@Test func mergeWritesPinTheHeadAndCheckTheResult() async throws {
    let direct = try #require(eligible().mergeOffer)
    try await GitHubClient.submitMerge(direct, action: .squash) { query, input in
        #expect(query.contains("mergePullRequest("))
        #expect(input == ["pullRequestId": "42", "expectedHeadOid": "abc", "mergeMethod": "SQUASH"])
        return Data(#"{"data":{"result":{"pullRequest":{"id":"42","merged":true}}}}"#.utf8)
    }
    let queued = try #require(eligible([.queue]).mergeOffer)
    try await GitHubClient.submitMerge(queued, action: .queue) { query, input in
        #expect(query.contains("enqueuePullRequest("))
        #expect(input == ["pullRequestId": "42", "expectedHeadOid": "abc"])
        return Data(#"{"data":{"result":{"mergeQueueEntry":{"id":"entry","pullRequest":{"id":"42"}}}}}"#.utf8)
    }
    for reply in ["", #"{"data":{"result":null}}"#,
                  #"{"errors":[{"message":"blocked"}],"data":{"result":{"mergeQueueEntry":{"id":"entry","pullRequest":{"id":"42"}}}}}"#] {
        var attempts = 0
        await #expect(throws: (any Error).self) {
            try await GitHubClient.submitMerge(queued, action: .queue) { query, _ in
                attempts += 1
                #expect(query.contains("enqueuePullRequest("))
                return Data(reply.utf8)
            }
        }
        #expect(attempts == 1)
    }
    await #expect(throws: GitHubError.self) {
        try await GitHubClient.submitMerge(direct, action: .squash) { _, _ in
            Data(#"{"data":{"result":{"pullRequest":{"id":"42","merged":false}}}}"#.utf8)
        }
    }
}

@MainActor @Test func staleWebAndAutoActionsCannotMerge() async throws {
    for action in [MergeAction.queue, .squash] {
        let pr = eligible([action])
        let state = AppState(previewItems: [pr])
        let offer = try #require(state.webRow(pr).mergeOffer)
        let form = ["key": pr.key, "action": "merge", "id": pr.id, "head": "abc",
                    "base": "release/next", "method": action.rawValue]
        #expect(offer.confirmedAction(form) == action)
        for field in ["head", "base", "key", "id", "method", "extra"] {
            var stale = form
            stale[field] = field == "method" ? "REBASE" : "changed"
            let failure = await state.mergeFromWeb(stale)
            #expect(failure != nil)
        }
        #expect(!state.performFromWeb(key: pr.key, action: "merge"))
        let step = try #require(state.step(for: pr))
        #expect(!step.auto && step.action == nil)
    }
}

@MainActor @Test func recheckRejectsChangesAndSerializesBothClients() async throws {
    let pr = eligible()
    let state = AppState(previewItems: [pr])
    let offer = try #require(pr.mergeOffer)
    var retargeted = pr
    retargeted.baseRef = "main"
    var writes = 0
    let failedRead = await state.merge(offer, action: .squash, recheck: { _, _ in
        throw URLError(.timedOut)
    }, submit: { _, _ in writes += 1 }, recorded: { _, _ in
        Issue.record("No write to reconcile after a failed preflight")
        return false
    })
    #expect(failedRead != nil)
    for latest in [nil, eligible(head: "new").mergeOffer, retargeted.mergeOffer,
                   eligible([.queue]).mergeOffer, eligible([.rebase]).mergeOffer] {
        let error = await state.merge(offer, action: .squash, recheck: { _, _ in latest },
                                      submit: { _, _ in writes += 1 })
        #expect(error != nil)
    }
    #expect(writes == 0)
    let result = await state.merge(offer, action: .squash, recheck: { _, _ in
        #expect(state.webRow(pr).mergeOffer == nil)
        let duplicate = await state.mergeFromWeb(["key": pr.key, "action": "merge", "id": pr.id,
                                                  "head": "abc", "base": "release/next", "method": "SQUASH"])
        #expect(duplicate != nil)
        return offer
    }, submit: { _, _ in writes += 1 })
    #expect(result == nil && writes == 1)
    #expect(state.merging.isEmpty)
}

@MainActor @Test func ambiguousQueueWriteIsReadBackNotRetried() async throws {
    let pr = eligible([.queue])
    let state = AppState(previewItems: [pr])
    let offer = try #require(pr.mergeOffer)
    for recorded in [true, false] {
        var writes = 0
        let failure = await state.merge(offer, action: .queue, recheck: { _, _ in offer }, submit: { _, action in
            #expect(action == .queue)
            writes += 1
            throw URLError(.timedOut)
        }, recorded: { _, _ in recorded })
        #expect((failure == nil) == recorded)
        #expect(writes == 1)
    }
}
