import Foundation
import Testing
@testable import PullListCore

@MainActor
private func withWorkflowStorage(_ body: (UserDefaults, URL) throws -> Void) throws {
    let suite = "WorkflowTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
    try body(defaults, directory)
}

@Test @MainActor func cleanWorkflowStaysOptInAfterFirstLaunch() throws {
    try withWorkflowStorage { defaults, directory in
        let first = WorkflowPreferences.load(defaults: defaults, directory: directory)
        #expect(!first.requestsCopilot && !first.groupsEmojiTests && !first.rolloutBatching)
        #expect(first.hiddenTypeNames.isEmpty)
        #expect(!defaults.bool(forKey: "autoMode"))

        defaults.set("cloud", forKey: AgentDispatch.environmentKey(.plan))
        try Data("{}".utf8).write(to: directory.appendingPathComponent("annotations.json"))
        let next = WorkflowPreferences.load(defaults: defaults, directory: directory)
        #expect(next == first)
    }
}

@Test @MainActor func legacyWorkflowUpgradesOnceAndKeepsUserChoices() throws {
    try withWorkflowStorage { defaults, directory in
        defaults.set("cloud", forKey: AgentDispatch.environmentKey(.plan))
        var preferences = WorkflowPreferences.load(defaults: defaults, directory: directory)
        #expect(preferences.requestsCopilot && preferences.groupsEmojiTests && preferences.rolloutBatching)
        #expect(preferences.hiddenTypeNames == ["epic", "initiative"])
        preferences.requestsCopilot = false
        preferences.rolloutBatching = false
        preferences.hiddenIssueTypes = " Feature Request, BUG, , bug "
        preferences.save(to: defaults)
        defaults.set(true, forKey: "autoMode")
        let next = WorkflowPreferences.load(defaults: defaults, directory: directory)
        #expect(next == preferences)
        #expect(next.hiddenTypeNames == ["feature request", "bug"])
        #expect(defaults.bool(forKey: "autoMode"))
    }
}

@Test @MainActor func existingAnnotationsAlonePreserveRolloutBatches() throws {
    try withWorkflowStorage { defaults, directory in
        let file = directory.appendingPathComponent("annotations.json")
        let data = Data(#"{"team/repo#1":{"batchedForRollout":true}}"#.utf8)
        try data.write(to: file)
        let preferences = WorkflowPreferences.load(defaults: defaults, directory: directory)
        #expect(preferences.rolloutBatching)
        #expect(try Data(contentsOf: file) == data)
    }
}

@Test func emojiGroupingRequiresOptInAndTheSameOwner() {
    var preferences = WorkflowPreferences()
    #expect(!preferences.groupsTests(in: "team/api", with: "team/web"))
    preferences.groupsEmojiTests = true
    #expect(preferences.groupsTests(in: "TEAM/api", with: "team/web"))
    #expect(!preferences.groupsTests(in: "team/api", with: "other/api"))
    #expect(!preferences.groupsTests(in: "unknown", with: "unknown"))
}

private func workflowItem(_ kind: ItemKind, copilot: CopilotReview = .absent, stale: Bool = false,
                          ready: Bool = false, head: String? = nil) -> WorkItem {
    WorkItem(id: "item", kind: kind, number: 1, title: "Item", repo: "team/repo", url: "",
             isDraft: kind == .pullRequest && !ready, updatedAt: .now, checks: .none, review: ready ? .reviewRequired : .none, copilot: copilot,
             lastFeedbackAt: nil, mergeable: nil, lanes: [:], queueState: nil, queuePosition: nil,
             headOid: head, checksDeferred: false, headCommittedAt: .now,
             copilotReviewedAt: stale ? .distantPast : nil, relations: [.assigned])
}

private func reviewItem(_ feedback: Set<String>, head: String = "abc") -> WorkItem {
    var pr = workflowItem(.pullRequest, ready: true, head: head)
    pr.baseRef = "main"
    pr.headRef = "feature"
    pr.isCrossRepository = false
    pr.humanFeedback = feedback
    return pr
}

@MainActor private func reviewing(_ pr: WorkItem, in state: AppState, lastRound: String? = nil) -> AgentRun {
    var run = AgentRun(phase: .running, kind: .fixhelp, repo: pr.repo, headRef: "feature", baseRef: "main",
                       prompt: "", startedAt: .now, updatedAt: .now, lastRoundInput: lastRound)
    run.captureFeedback(for: pr, note: state.annotation(for: pr))
    state.agentRuns[pr.key] = run
    return run
}

@Test @MainActor func emptyFixhelpReviewAdvancesBothBoardsAfterRestartAndPush() async throws {
    let pr = reviewItem(["first"])
    let state = AppState(previewItems: [pr])
    let run = reviewing(pr, in: state)
    let restored = try JSONDecoder().decode(AgentRun.self, from: JSONEncoder().encode(run))
    state.agentRuns[pr.key] = restored
    await state.finish(key: pr.key, run: restored, content: #"{"issues":[]}"#)
    #expect(state.step(for: pr)?.id == "needs-reviewer")
    #expect(state.webRow(pr).pill?.perform == .markReviewRequested)

    let pushed = reviewItem(["first"], head: "def")
    let restarted = AppState(previewItems: [pushed])
    let data = try JSONEncoder().encode(state.annotations)
    restarted.annotations = try JSONDecoder().decode([String: Annotation].self, from: data)
    #expect(restarted.step(for: pushed)?.id == "needs-reviewer")
    #expect(restarted.webRow(pushed).pill?.perform == .markReviewRequested)
}

@Test @MainActor func fixhelpKeepsProposalsAndLeavesMidRunFeedbackForBothBoards() async {
    let pr = reviewItem(["first", "second"])
    let state = AppState(previewItems: [pr])
    #expect(state.step(for: .review, of: pr)?.commentLabel == "2 comments")
    #expect(state.webRow(pr).pill?.text == "2 comments")
    let run = reviewing(pr, in: state)
    let updated = reviewItem(["first", "reply"])
    state.pullRequests = [updated]
    await state.finish(key: pr.key, run: run, content: #"{"issues":[{"title":"Change it","status":"proposal"}]}"#)
    #expect(state.step(for: updated)?.id == "autofix-needs-you")
    #expect(state.agentRuns[pr.key]?.openIssues.first?.status == .proposal)
    let apply = reviewing(updated, in: state, lastRound: "Accepted")
    await state.finish(key: pr.key, run: apply, content: #"{"issues":[]}"#)
    state.agentRuns[pr.key] = nil
    #expect(state.step(for: .review, of: updated)?.commentLabel == "1 comment")
    #expect(state.webRow(updated).pill?.text == "1 comment")
    let next = reviewing(updated, in: state)
    await state.finish(key: pr.key, run: next, content: #"{"issues":[]}"#)
    #expect(state.step(for: updated)?.id == "needs-reviewer")
    #expect(state.webRow(updated).pill?.perform == .markReviewRequested)
}

@Test @MainActor func resumedFixhelpReviewFailsOnNonzeroExitWithoutSnapshot() throws {
    try withWorkflowStorage { _, directory in
        let pr = reviewItem(["first"])
        let state = AppState(previewItems: [pr])
        let base = directory.appendingPathComponent("review").path
        var run = reviewing(pr, in: state)
        run.feedbackAtStart = nil
        run.cliBase = base
        state.agentRuns[pr.key] = try JSONDecoder().decode(AgentRun.self, from: JSONEncoder().encode(run))
        let event = #"{"type":"assistant.message","data":{"content":"{\"issues\":[]}"}}"#
        try event.write(toFile: base + ".jsonl", atomically: true, encoding: .utf8)
        try "1".write(toFile: base + ".exit", atomically: true, encoding: .utf8)
        state.checkCLIPlan(key: pr.key, base: base)
        #expect(state.agentRuns[pr.key]?.phase == .failed)
        #expect(state.step(for: .review, of: pr)?.commentLabel == "1 comment")
    }
}

@Test @MainActor func failedAndDismissedFixhelpRunsDoNotConsumeFeedback() async {
    let pr = reviewItem(["first"])
    let state = AppState(previewItems: [pr])
    let run = reviewing(pr, in: state)
    await state.finish(key: pr.key, run: run, content: "interrupted")
    #expect(state.step(for: pr)?.id == "autofix-failed")
    #expect(state.step(for: .review, of: pr)?.commentLabel == "1 comment")
    let malformed = reviewing(pr, in: state)
    await state.finish(key: pr.key, run: malformed, content: #"{"issues":[{"title":"Done","status":"complete"},{"status":"proposal"}]}"#)
    #expect(state.agentRuns[pr.key]?.phase == .failed)
    #expect(state.step(for: .review, of: pr)?.commentLabel == "1 comment")
    let interrupted = reviewing(pr, in: state)
    state.agentRuns[pr.key] = nil
    await state.finish(key: pr.key, run: interrupted, content: #"{"issues":[]}"#)
    #expect(state.step(for: pr)?.commentLabel == "1 comment")
}

@Test func reviewThreadsIncludeFeedbackFromLaterPages() async throws {
    let first = #"{"nodes":[{"id":"old","isResolved":true}],"pageInfo":{"hasNextPage":true,"endCursor":"next"}}"#
    let page = try JSONDecoder().decode(GitHubClient.Response.ReviewThreads.self, from: Data(first.utf8))
    let threads = try await page.allEntries(pullRequestID: "pr") { _, variables in
        #expect(variables["id"] as? String == "pr")
        #expect(variables["after"] as? String == "next")
        return Data(#"{"data":{"node":{"reviewThreads":{"nodes":[{"id":"new","isResolved":false}],"pageInfo":{"hasNextPage":false}}}}}"#.utf8)
    }
    #expect(threads.map(\.id) == ["old", "new"])
}

private func paginatedReview() throws -> GitHubClient.Response.ReviewThreads {
    let comments = (1...100).map { index in
        #"{"id":"\#(index)","createdAt":"2026-12-19T08:00:00Z","author":{"__typename":"User","login":"reviewer"}}"#
    }.joined(separator: ",")
    let json = """
    {"nodes":[{"id":"thread","isResolved":false,"comments":{
      "nodes":[\(comments)],"pageInfo":{"hasNextPage":true,"endCursor":"comments"}
    }}],"pageInfo":{"hasNextPage":true,"endCursor":"threads"}}
    """
    return try JSONDecoder().decode(GitHubClient.Response.ReviewThreads.self, from: Data(json.utf8))
}

@Test func laterReviewCommentsCanCloseAndReopenFeedback() async throws {
    let thread = try paginatedReview().nodes[0]
    func version(edited: String) async throws -> String? {
        try await thread.feedbackVersion { _, variables in
            #expect(variables["id"] as? String == "thread")
            #expect(variables["after"] as? String == "comments")
            let json = """
            {"data":{"node":{"comments":{"pageInfo":{"hasNextPage":false},"nodes":[
              {"id":"101","createdAt":"2026-12-19T09:00:00Z","lastEditedAt":"\(edited)","author":{"__typename":"User","login":"reviewer"}},
              {"id":"102","createdAt":"2026-12-19T10:00:00Z","body":"(copilot): done","author":{"__typename":"User","login":"author"}}
            ]}}}}
            """
            return Data(json.utf8)
        }
    }
    let answered = try await version(edited: "2026-12-19T09:30:00Z")
    let reopened = try await version(edited: "2026-12-19T11:00:00Z")
    #expect(answered == nil)
    #expect(reopened != nil)
}

@Test(arguments: ["null", "\"\"", "\"threads\""])
func reviewThreadsRejectMissingOrRepeatedCursors(cursor: String) async throws {
    let page = try paginatedReview()
    var requests = 0
    await #expect(throws: GitHubError.self) {
        try await page.allEntries(pullRequestID: "pr") { _, _ in
            requests += 1
            try #require(requests == 1)
            return Data("""
            {"data":{"node":{"reviewThreads":{"nodes":[{"id":"another"}],
              "pageInfo":{"hasNextPage":true,"endCursor":\(cursor)}}}}}
            """.utf8)
        }
    }
    #expect(requests == 1)
}

@Test(arguments: ["null", "\"\"", "\"comments\""])
func reviewCommentsRejectMissingOrRepeatedCursors(cursor: String) async throws {
    let thread = try paginatedReview().nodes[0]
    var requests = 0
    await #expect(throws: GitHubError.self) {
        try await thread.feedbackVersion { _, _ in
            requests += 1
            try #require(requests == 1)
            return Data("""
            {"data":{"node":{"comments":{"nodes":[{"id":"101","createdAt":"2026-12-19T09:00:00Z"}],
              "pageInfo":{"hasNextPage":true,"endCursor":\(cursor)}}}}}
            """.utf8)
        }
    }
    #expect(requests == 1)
}

@Test func failedReviewPagesDoNotReturnPartialFeedback() async throws {
    let page = try paginatedReview()
    await #expect(throws: URLError.self) {
        try await page.allEntries(pullRequestID: "pr") { _, _ in throw URLError(.timedOut) }
    }
    await #expect(throws: URLError.self) {
        try await page.nodes[0].feedbackVersion { _, _ in throw URLError(.timedOut) }
    }
}

@Test(arguments: [
    #""body":"(copilot): done","author":{"__typename":"User","login":"author"}"#,
    #""body":"done","author":{"__typename":"Bot","login":"review-bot"}"#,
    #""body":"done","author":{"__typename":"User","login":"Copilot"}"#,
])
func onlyHumanEditsAfterAnAgentReplyReopenFeedback(reply: String) async throws {
    func version(_ edited: String) async throws -> String? {
        let json = """
        {"id":"thread","comments":{"nodes":[
          {"id":"root","createdAt":"2026-12-19T08:00:00Z","lastEditedAt":"\(edited)","author":{"__typename":"User","login":"reviewer"}},
          {"id":"reply","createdAt":"2026-12-19T10:00:00Z","lastEditedAt":"2026-12-19T12:00:00Z",
           \(reply)}]}}
        """
        let thread = try JSONDecoder().decode(GitHubClient.Response.ReviewThreads.Entry.self, from: Data(json.utf8))
        return try await thread.feedbackVersion()
    }
    let before = try await version("2026-12-19T09:00:00Z")
    let after = try await version("2026-12-19T11:00:00Z")
    let again = try await version("2026-12-19T13:00:00Z")
    #expect(before == nil)
    #expect(after != nil)
    #expect(again != nil && again != after)
}

@Test @MainActor func fixhelpAutoTracksRepliesAndEditsInsteadOfCommits() async throws {
    func version(_ id: String, edited: String? = nil) async throws -> String {
        func edit(_ comment: String) -> String {
            edited == comment ? #""2026-12-19T10:00:00Z""# : "null"
        }
        let json = """
        {"id":"thread","comments":{"nodes":[
          {"id":"root","createdAt":"2026-12-19T07:00:00Z","lastEditedAt":\(edit("root")),"author":{"__typename":"User","login":"author"}},
          {"id":"middle","createdAt":"2026-12-19T08:00:00Z","lastEditedAt":\(edit("middle")),"author":{"__typename":"User","login":"reviewer"}},
          {"id":"\(id)","createdAt":"2026-12-19T09:00:00Z","lastEditedAt":\(edit(id)),"author":{"__typename":"User","login":"reviewer"}}]}}
        """
        let thread = try JSONDecoder().decode(GitHubClient.Response.ReviewThreads.Entry.self, from: Data(json.utf8))
        let version = try await thread.feedbackVersion()
        return try #require(version)
    }
    let original = try await version("one")
    let reply = try await version("two")
    let pr = reviewItem([original])
    let state = AppState(previewItems: [pr])
    func stamp(_ item: WorkItem) throws -> String {
        let step = try #require(state.step(for: item))
        try #require(step.auto && step.id == "human-threads")
        return step.autoStamp(for: item)
    }
    let first = try stamp(pr)
    #expect(try stamp(reviewItem([original], head: "def")) == first)
    state.annotations[pr.key] = Annotation()
    state.annotations[pr.key]?.reviewedFeedback = [original]
    let second = try stamp(reviewItem([reply]))
    #expect(second != first)
    state.annotations[pr.key]?.reviewedFeedback.insert(reply)
    for comment in ["root", "middle", "two"] {
        let edited = try await version("two", edited: comment)
        let updated = reviewItem([edited])
        #expect(try stamp(updated) != second)
        #expect(state.webRow(updated).pill?.text == "1 comment")
    }
}

@Test func optionalRequestsDoNotBlockTheNextStep() {
    for review in [CopilotReview.absent, .finished(.complete)] {
        let pr = workflowItem(.pullRequest, copilot: review, stale: true)
        var input = ProgressInput(pr: pr, review: .draft)
        #expect(Progression.current(input)?.action == .openPR)
        #expect(Progression.step(for: .copilot, input) == nil)
        input.workflow.requestsCopilot = true
        #expect(Progression.current(input)?.action == .requestCopilot)
        #expect(Progression.current(input)?.auto == true)
    }
}

@Test func turningOffRequestsKeepsExistingReviews() throws {
    let pending = ProgressInput(pr: workflowItem(.pullRequest, copilot: .running), review: .draft)
    #expect(Progression.current(pending)?.id == "copilot-running")
    for stale in [true, false] {
        let pr = workflowItem(.pullRequest, copilot: .finished(.notes), stale: stale)
        let findings = ProgressInput(pr: pr, review: .draft)
        let step = try #require(Progression.current(findings))
        #expect(step.action == .autofix)
        #expect(PillDisplay.copilot(pr, step: step).perform == .autofix)
    }
}

@Test func rolloutDoesNotReplacePlanningOrBypassBuildApprovalWhenOff() {
    var issue = workflowItem(.issue)
    issue.hasMergedPullRequest = true
    var input = ProgressInput(pr: issue, review: .state(.none))
    #expect(Progression.current(input)?.action == .plan)
    input.workflow.rolloutBatching = true
    #expect(Progression.current(input)?.action == .batchForRollout)
    input.batchedForRollout = true
    #expect(Progression.current(input)?.action == .unbatchForRollout)
    input.workflow.rolloutBatching = false
    input.run = AgentRun(phase: .done, kind: .plan, repo: issue.repo, headRef: "", baseRef: "trunk",
                         prompt: "", startedAt: .now, updatedAt: .now, planStatus: .complete, planState: "{}")
    #expect(Progression.current(input)?.id == "plan-unapproved")
    input.run?.planApproved = true
    #expect(Progression.current(input)?.action == .build)
    #expect(Progression.current(input)?.auto == false)
    input.workflow.rolloutBatching = true
    #expect(Progression.current(input)?.action == .unbatchForRollout)
}

@Test func hidesOpenedPRPillWithoutHidingADRsOrActiveBuilds() {
    var run = AgentRun(phase: .done, kind: .plan, repo: "owner/repo", headRef: "", baseRef: "trunk",
                       prompt: "", startedAt: .now, updatedAt: .now,
                       buildTaskURL: "https://github.com/owner/repo/pull/42", buildStartedAt: .now)
    #expect(run.hidesOpenedPRPill)

    run.pathOverride = .adr
    #expect(!run.hidesOpenedPRPill)

    run.pathOverride = .build
    run.buildTaskURL = "https://github.com/owner/repo/agents/tasks/42"
    #expect(!run.hidesOpenedPRPill)
}
