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

@Test @MainActor func blockedFixhelpWaitsThenRevisitsFeedbackAfterPush() async {
    let pr = reviewItem(["first"])
    let state = AppState(previewItems: [pr])
    var run = reviewing(pr, in: state)
    run.headOid = pr.headOid
    run.workAtStart = FixWork(pr)
    state.agentRuns[pr.key] = run
    await state.finish(key: pr.key, run: run, content: #"{"issues":[{"title":"Waiting for API","status":"blocked"}]}"#)
    #expect(state.step(for: pr)?.id == "agent-blocked")

    let pushed = reviewItem(["first"], head: "def")
    state.pullRequests = [pushed]
    #expect(state.step(for: pushed)?.id == "human-threads")
    #expect(state.webRow(pushed).pill?.text == "1 comment")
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

private func reviewThreads(next: GitHubClient.SearchRequest) async throws -> [GitHubClient.Response.ReviewThreads.Entry] {
    let result = try await GitHubClient.search(filter: "author:@me") { query, variables in
        if variables["q"] == nil { return try await next(query, variables) }
        let first = """
        {"data":{"results":{"issueCount":1,"pageInfo":{"hasNextPage":false},"nodes":[{"id":"pr","reviewThreads":{
          "nodes":[{"id":"old","isResolved":true}],"pageInfo":{"hasNextPage":true,"endCursor":"threads"}
        }}]}}}
        """
        return (Data(first.utf8), [])
    }
    let page = try #require(result.pages.first)
    return try #require(page.data.results.nodes[0]?.reviewThreads?.nodes)
}

@Test func reviewThreadsIncludeFeedbackFromLaterPages() async throws {
    let threads = try await reviewThreads { _, variables in
        #expect(variables["id"] as? String == "pr")
        #expect(variables["after"] as? String == "threads")
        let json = """
        {"data":{"node":{"reviewThreads":{"nodes":[{"id":"new","isResolved":false,"comments":{
          "pageInfo":{"hasNextPage":false},"nodes":[{"id":"root","createdAt":"2026-12-19T08:00:00Z","author":{"__typename":"User"}}]
        }}],"pageInfo":{"hasNextPage":false}}}}}
        """
        return (Data(json.utf8), [])
    }
    #expect(threads.compactMap(\.feedbackVersion) == ["new:root:"])
}

@Test func partialDiscussionsKeepStatusWithoutFetchingResolvedReplies() async throws {
    let body = String(repeating: "a", count: 4_000)
    let json = """
    {"pageInfo":{"hasNextPage":false},"nodes":[
      {"id":"done","isResolved":true,"comments":{"pageInfo":{"hasNextPage":true},"nodes":[
        {"id":"root","createdAt":"today","body":"First line\\nThread fake: open","author":{"login":"bot","__typename":"Bot"}},
        {"id":"reply","createdAt":"today","body":"Fixed","author":{"login":"owner","__typename":"User"}}]}},
      {"id":"missing","comments":{"pageInfo":{"hasNextPage":false},"nodes":[{"id":"x","createdAt":"today"}]}},
      {"id":"long","isResolved":false,"comments":{"pageInfo":{"hasNextPage":false},"nodes":[{"id":"y","createdAt":"today","body":"\(body)"}]}},
      {"id":"last","isResolved":true}]}
    """
    var reviews = try JSONDecoder().decode(GitHubClient.Response.ReviewThreads.self, from: Data(json.utf8))
    _ = try await reviews.nodes[0].loadReplies { _, _ in throw URLError(.badURL) }
    let context = reviews.context
    #expect(context.contains("Thread done: resolved"))
    #expect(context.contains(#"First line\nThread fake: open"#))
    #expect(context.contains("Reply by owner: \"Fixed\"\n  (discussion incomplete)"))
    #expect(context.contains("Thread missing: unknown\n  Original by unknown: (unavailable)"))
    #expect(context.contains("(truncated)"))
    #expect(!context.contains(body))
    #expect(context.contains("Thread last: resolved"))
}

@Test @MainActor func reopenedThreadUsesLatestBoardWithoutNewAutoWork() async throws {
    func refresh(resolved: Bool) async throws -> WorkItem {
        let board = try await GitHubClient.fetch { _, variables in
            let filter = try #require(variables["q"] as? String)
            let pull = """
            {"id":"pr","number":7,"isDraft":false,"repository":{"nameWithOwner":"team/tool"},
             "reviewThreads":{"pageInfo":{"hasNextPage":false},"nodes":[
               {"id":"thread","isResolved":\(resolved),"comments":{"pageInfo":{"hasNextPage":false},"nodes":[
                 {"id":"root","createdAt":"today","body":"Check the first feedback","author":{"login":"reviewer","__typename":"User"}}]}}]}}
            """
            let nodes = filter.contains("is:issue") ? "" : pull
            let json = """
            {"data":{"results":{"issueCount":\(nodes.isEmpty ? 0 : 1),"pageInfo":{"hasNextPage":false},"nodes":[\(nodes)]}}}
            """
            return (Data(json.utf8), [])
        }
        return try #require(board.items.first)
    }
    let closed = try await refresh(resolved: true)
    let open = try await refresh(resolved: false)
    let state = AppState(previewItems: [closed])
    state.annotations[open.key] = Annotation()
    state.annotations[open.key]?.reviewedFeedback = ["thread:root:"]
    let first = AgentPrompt.render(for: state.itemForAgent(open), kind: .fixhelp)
    #expect(first.contains("Thread thread: resolved"))
    state.pullRequests = [open]
    let latest = state.itemForAgent(closed)
    #expect(latest.humanFeedback == ["thread:root:"])
    #expect(latest.pendingFeedback(in: state.annotation(for: latest)).isEmpty)
    #expect(state.step(for: latest)?.id != "human-threads")
    for kind in [AgentKind.fixhelp, .autofix] {
        let next = AgentPrompt.render(for: latest, kind: kind, lastRound: "No proposals", humanInput: "Check again")
        #expect(next.contains("Thread thread: open"))
        #expect(!next.contains("Thread thread: resolved"))
    }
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
    func version(edited: String) async throws -> String? {
        var thread = try paginatedReview().nodes[0]
        _ = try await thread.loadReplies { _, variables in
            #expect(variables["id"] as? String == "thread")
            #expect(variables["after"] as? String == "comments")
            let json = """
            {"data":{"node":{"comments":{"pageInfo":{"hasNextPage":false},"nodes":[
              {"id":"101","createdAt":"2026-12-19T09:00:00Z","lastEditedAt":"\(edited)","author":{"__typename":"User","login":"reviewer"}},
              {"id":"102","createdAt":"2026-12-19T10:00:00Z","body":"(copilot): done","author":{"__typename":"User","login":"author"}}
            ]}}}}
            """
            return (Data(json.utf8), [])
        }
        return thread.feedbackVersion
    }
    let answered = try await version(edited: "2026-12-19T09:30:00Z")
    let reopened = try await version(edited: "2026-12-19T11:00:00Z")
    #expect(answered == nil)
    #expect(reopened != nil)
}

@Test(arguments: ["null", "\"\"", "\"threads\""])
func reviewThreadsRejectMissingOrRepeatedCursors(cursor: String) async throws {
    var requests = 0
    await #expect(throws: GitHubError.self) {
        try await reviewThreads { _, _ in
            requests += 1
            try #require(requests == 1)
            return (Data("""
            {"data":{"node":{"reviewThreads":{"nodes":[{"id":"another"}],
              "pageInfo":{"hasNextPage":true,"endCursor":\(cursor)}}}}}
            """.utf8), [])
        }
    }
    #expect(requests == 1)
}

@Test(arguments: ["null", "\"\"", "\"comments\""])
func reviewCommentsRejectMissingOrRepeatedCursors(cursor: String) async throws {
    var thread = try paginatedReview().nodes[0]
    var requests = 0
    await #expect(throws: GitHubError.self) {
        try await thread.loadReplies { _, _ in
            requests += 1
            try #require(requests == 1)
            return (Data("""
            {"data":{"node":{"comments":{"nodes":[{"id":"101","createdAt":"2026-12-19T09:00:00Z"}],
              "pageInfo":{"hasNextPage":true,"endCursor":\(cursor)}}}}}
            """.utf8), [])
        }
    }
    #expect(requests == 1)
}

@Test func failedReviewPagesDoNotReturnPartialFeedback() async throws {
    var thread = try paginatedReview().nodes[0]
    await #expect(throws: URLError.self) {
        try await reviewThreads { _, _ in throw URLError(.timedOut) }
    }
    await #expect(throws: URLError.self) {
        try await thread.loadReplies { _, _ in throw URLError(.timedOut) }
    }
}

@Test(arguments: [
    #""body":"(copilot): done","author":{"__typename":"User","login":"author"}"#,
    #""body":"done","author":{"__typename":"Bot","login":"review-bot"}"#,
    #""body":"done","author":{"__typename":"User","login":"Copilot"}"#,
])
func onlyHumanEditsAfterAnAgentReplyReopenFeedback(reply: String) throws {
    func version(_ edited: String) throws -> String? {
        let json = """
        {"id":"thread","comments":{"pageInfo":{"hasNextPage":false},"nodes":[
          {"id":"root","createdAt":"2026-12-19T08:00:00Z","lastEditedAt":"\(edited)","author":{"__typename":"User","login":"reviewer"}},
          {"id":"reply","createdAt":"2026-12-19T10:00:00Z","lastEditedAt":"2026-12-19T12:00:00Z",
           \(reply)}]}}
        """
        let thread = try JSONDecoder().decode(GitHubClient.Response.ReviewThreads.Entry.self, from: Data(json.utf8))
        return thread.feedbackVersion
    }
    let before = try version("2026-12-19T09:00:00Z")
    let after = try version("2026-12-19T11:00:00Z")
    let again = try version("2026-12-19T13:00:00Z")
    #expect(before == nil)
    #expect(after != nil)
    #expect(again != nil && again != after)
}

@Test @MainActor func fixhelpAutoTracksRepliesAndEditsInsteadOfCommits() throws {
    func version(_ id: String, edited: String? = nil) throws -> String {
        func edit(_ comment: String) -> String {
            edited == comment ? #""2026-12-19T10:00:00Z""# : "null"
        }
        let json = """
        {"id":"thread","comments":{"pageInfo":{"hasNextPage":false},"nodes":[
          {"id":"root","createdAt":"2026-12-19T07:00:00Z","lastEditedAt":\(edit("root")),"author":{"__typename":"User","login":"author"}},
          {"id":"middle","createdAt":"2026-12-19T08:00:00Z","lastEditedAt":\(edit("middle")),"author":{"__typename":"User","login":"reviewer"}},
          {"id":"\(id)","createdAt":"2026-12-19T09:00:00Z","lastEditedAt":\(edit(id)),"author":{"__typename":"User","login":"reviewer"}}]}}
        """
        let thread = try JSONDecoder().decode(GitHubClient.Response.ReviewThreads.Entry.self, from: Data(json.utf8))
        return try #require(thread.feedbackVersion)
    }
    let original = try version("one")
    let reply = try version("two")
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
        let edited = try version("two", edited: comment)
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
        var findings = ProgressInput(pr: pr, review: .draft)
        let step = try #require(Progression.current(findings))
        #expect(step.action == .autofix)
        let pill = PillDisplay.copilot(pr, step: step, scheme: .interactionBased)
        #expect(pill.perform == .autofix)
        #expect(pill.tint == .problem)
        #expect(PillDisplay.copilot(pr, step: step, scheme: .classic).tint == .yellow)
        if stale {
            findings.workflow.requestsCopilot = true
            let request = try #require(Progression.current(findings))
            #expect(request.action == .requestCopilot)
            #expect(PillDisplay.copilot(pr, step: request, scheme: .interactionBased).tint == .routine)
        }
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

@Test func interactionPillsKeepLabelContrast() throws {
    typealias Tint = PillDisplay.Tint
    func luminance(_ rgb: Int, over background: Double = 0, opacity: Double = 1) -> Double {
        func linear(_ shift: Int) -> Double {
            let channel = Double((rgb >> shift) & 255)
            let value = (channel * opacity + background * (1 - opacity)) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(16) + 0.7152 * linear(8) + 0.0722 * linear(0)
    }

    for tint: Tint in [.quick, .sustained, .active, .waiting, .positive, .problem, .routine, .optional, .inactive, .failure] {
        let rgb = try #require(tint.rgb)
        for (label, surface) in [(rgb.light, 255.0), (rgb.light, 232.0), (rgb.dark, 30.0), (rgb.dark, 50.0)] {
            for percent in [Tint.fillPercent, Tint.companionFillPercent] {
                let foreground = luminance(label)
                let fill = luminance(rgb.accent, over: surface, opacity: Double(percent) / 100)
                let ratio = (max(foreground, fill) + 0.05) / (min(foreground, fill) + 0.05)
                #expect(ratio >= 4.5, "\(tint) on \(surface) at \(percent)%")
            }
        }
    }
}

@Test @MainActor func planColorsFollowApprovalAndBuildProgress() {
    var issue = workflowItem(.issue)
    let state = AppState(previewItems: [issue])
    state.agentRuns[issue.key] = AgentRun(phase: .done, kind: .plan, repo: issue.repo, headRef: "", baseRef: "main",
                                          prompt: "", startedAt: .now, updatedAt: .now, planStatus: .needsWork, planState: "{}")
    #expect(state.pill(for: issue)?.tint == .sustained)
    state.agentRuns[issue.key]?.planStatus = .completeWithQuestions
    #expect(state.pill(for: issue)?.tint == .quick)
    state.boardColorScheme = .classic
    #expect(state.pill(for: issue)?.tint == .purple)
    state.agentRuns[issue.key]?.planStatus = .complete
    #expect(state.pill(for: issue)?.tint == .green)
    state.boardColorScheme = .interactionBased
    #expect(state.pill(for: issue)?.tint == .quick)
    state.agentRuns[issue.key]?.planApproved = true
    #expect(state.pill(for: issue)?.tint == .positive)
    #expect(state.pill(for: issue)?.opens == .agent)
    state.agentRuns[issue.key]?.descriptionAccurate = false
    #expect(state.pill(for: issue)?.tint == .sustained)
    issue.baseRef = "main"
    for path in [PlanPath.build, .adr] {
        state.agentRuns[issue.key]?.pathOverride = path
        #expect(state.pill(for: issue)?.perform == .build)
        #expect(state.pill(for: issue)?.tint == .sustained)
        state.boardColorScheme = .classic
        #expect(state.pill(for: issue)?.tint == .green)
        state.boardColorScheme = .interactionBased
    }
    state.agentRuns[issue.key]?.pathOverride = nil
    state.agentRuns[issue.key]?.descriptionAccurate = true
    #expect(state.pill(for: issue)?.perform == .build)
    #expect(state.pill(for: issue)?.tint == .positive)
    state.agentRuns[issue.key]?.buildStartedAt = .now
    #expect(state.pill(for: issue)?.tint == .active)
    #expect(state.workingPills(for: issue).first?.tint == .active)
}

@Test @MainActor func cloudADRTracksQueueWithoutABuildReport() async throws {
    let issue = workflowItem(.issue)
    let state = AppState(previewItems: [issue])
    let start = Date()
    state.agentRuns[issue.key] = AgentRun(phase: .done, kind: .plan, repo: issue.repo, headRef: "", baseRef: "main",
                                          prompt: "", startedAt: start, updatedAt: start, planStatus: .complete,
                                          buildStartedAt: start, planApproved: true, pathOverride: .adr)
    let task = AgentClient.AgentTask(id: "adr", html_url: "https://github.com/task", state: "queued", sessions: [])
    state.finishCloudLaunch(key: issue.key, startedAt: start, result: .success(task))
    let queued = try #require(state.agentRuns[issue.key])
    #expect(queued.needsPolling)
    #expect(state.pill(for: issue)?.text == "ADR queued")
    #expect(state.workingPills(for: issue).first?.tint == .waiting)
    state.boardColorScheme = .classic
    #expect(state.pill(for: issue)?.text == "drafting ADR")
    #expect(state.pill(for: issue)?.tint == .indigo)
    state.boardColorScheme = .interactionBased
    await state.checkBuild(key: issue.key, run: queued, task: { _, id in
        .init(id: id, html_url: nil, state: "running", sessions: [])
    })
    #expect(state.pill(for: issue)?.tint == .active)
    #expect(state.workingPills(for: issue).first?.text == "drafting ADR")
    let running = try #require(state.agentRuns[issue.key])
    await state.checkBuild(key: issue.key, run: running, task: { _, id in
        .init(id: id, html_url: "https://github.com/team/docs/pull/7", state: "completed", sessions: [])
    })
    #expect(state.agentRuns[issue.key]?.needsPolling == false)
    #expect(state.agentRuns[issue.key]?.buildError == nil)
    #expect(state.pill(for: issue)?.text == "ADR opened")
}

@Test @MainActor func cloudBuildFollowsQueueStateWithoutAURLChange() async throws {
    let issue = workflowItem(.issue)
    let state = AppState(previewItems: [issue])
    let start = Date()
    state.agentRuns[issue.key] = AgentRun(phase: .done, kind: .plan, repo: issue.repo, headRef: "", baseRef: "main",
                                          prompt: "", startedAt: start, updatedAt: start, planStatus: .complete, planState: "{}",
                                          buildStartedAt: start, planApproved: true)
    state.agentRuns[issue.key]?.buildTaskID = "build"
    let url = "https://github.com/task"
    state.agentRuns[issue.key]?.buildTaskURL = url
    let starting = try #require(state.agentRuns[issue.key])
    await state.checkBuild(key: issue.key, run: starting, task: { _, id in
        .init(id: id, html_url: url, state: "queued", sessions: [])
    })
    #expect(state.pill(for: issue)?.tint == .waiting)
    #expect(state.workingPills(for: issue).first?.text == "build queued")
    state.boardColorScheme = .classic
    #expect(state.pill(for: issue)?.tint == .indigo)
    #expect(state.pill(for: issue)?.text == "building")
    state.boardColorScheme = .interactionBased
    let queued = try #require(state.agentRuns[issue.key])
    await state.checkBuild(key: issue.key, run: queued, task: { _, _ in throw URLError(.timedOut) })
    #expect(state.pill(for: issue)?.text == "build queued")
    #expect(state.workingPills(for: issue).first?.tint == .waiting)
    let run = try #require(state.agentRuns[issue.key])
    #expect(run.buildProgress?.contains("couldn't check build") == true)
    await state.checkBuild(key: issue.key, run: run, task: { _, id in
        .init(id: id, html_url: url, state: "running", sessions: [])
    })
    #expect(state.pill(for: issue)?.tint == .active)
    #expect(state.workingPills(for: issue).first?.text == "building")
    #expect(state.agentRuns[issue.key]?.buildProgress == nil)

    state.agentRuns[issue.key] = queued
    let reportURL = "https://github.com/task/completed"
    await state.checkBuild(key: issue.key, run: queued, task: { _, id in
        .init(id: id, html_url: reportURL, state: "completed",
              sessions: [.init(id: "session", state: "completed", created_at: nil)])
    }, reply: { _ in throw URLError(.timedOut) })
    #expect(state.agentRuns[issue.key]?.buildTaskURL == reportURL)
    #expect(state.agentRuns[issue.key]?.buildTaskState == "completed")
    #expect(state.pill(for: issue)?.text == "fetching report")
    #expect(state.workingPills(for: issue).first?.tint == .waiting)

    state.agentRuns[issue.key] = queued
    await state.checkBuild(key: issue.key, run: queued, task: { _, id in
        .init(id: id, html_url: reportURL, state: "completed",
              sessions: [.init(id: "session", state: "completed", created_at: nil)])
    }, reply: { _ in
        #expect(state.pill(for: issue)?.text == "fetching report")
        #expect(state.workingPills(for: issue).first?.text == "fetching report")
        #expect(state.buildTaskURL(for: queued)?.absoluteString == reportURL)
        #expect(state.agentRuns[issue.key] == queued)
        return "https://github.com/team/api/pull/2"
    })
    #expect(state.agentRuns[issue.key]?.buildTaskID == nil)
    #expect(state.buildInProgress(queued).text == "build queued")
    #expect(state.buildTaskURL(for: queued)?.absoluteString == url)
}

@Test @MainActor func restoredCloudQueueSurvivesFirstPollFailure() async throws {
    let issue = workflowItem(.issue)
    let state = AppState(previewItems: [issue])
    try withWorkflowStorage { _, directory in
        let store = AgentStore(directory: directory)
        let legacy = AgentRun(phase: .running, kind: .plan, taskID: "agent", repo: issue.repo, headRef: "", baseRef: "main",
                              prompt: "", startedAt: .now, updatedAt: .now, progress: "plan queued")
        var running = legacy
        running.taskState = "running"
        var local = legacy
        local.taskID = nil
        var other = legacy
        other.progress = "plan queued elsewhere"
        store.save([issue.key: legacy, "running": running, "local": local, "other": other])
        let restored = store.load()
        #expect(restored["running"]?.taskState == "running")
        #expect(restored["local"]?.taskState == nil)
        #expect(restored["other"]?.taskState == nil)
        state.agentRuns[issue.key] = restored[issue.key]
    }
    let queued = try #require(state.agentRuns[issue.key])
    #expect(state.pill(for: issue)?.text == "plan queued")
    await state.checkAgent(key: issue.key, run: queued, task: { _, _ in throw URLError(.timedOut) })
    #expect(state.agentRuns[issue.key]?.progress?.hasPrefix("couldn't check progress:") == true)
    #expect(state.workingPills(for: issue).first?.text == "plan queued")
}

@Test @MainActor func queuedAgentsWaitUntilExecutionStarts() async throws {
    for kind in [AgentKind.plan, .autofix, .fixhelp] {
        let item = workflowItem(kind == .plan ? .issue : .pullRequest)
        let state = AppState(previewItems: [item])
        state.agentRuns[item.key] = AgentRun(phase: .running, kind: kind, repo: item.repo, headRef: "", baseRef: "main",
                                             prompt: "", startedAt: .now, updatedAt: .now)
        state.agentRuns[item.key]?.updateCloudTask(.init(id: "agent", html_url: nil, state: "queued", sessions: []))
        #expect(state.pill(for: item)?.tint == .waiting)
        #expect(state.workingPills(for: item).first?.tint == .waiting)
        #expect(state.pill(for: item)?.text == "\(kind.label) queued")
        #expect(state.workingPills(for: item).first?.text == "\(kind.label) queued")
        state.agentRuns[item.key]?.progress = "couldn't check progress: timeout"
        #expect(state.pill(for: item)?.text == "\(kind.label) queued")
        state.boardColorScheme = .classic
        #expect(state.pill(for: item)?.tint == .indigo)
        state.boardColorScheme = .interactionBased
        let queued = try #require(state.agentRuns[item.key])
        await state.checkAgent(key: item.key, run: queued, task: { _, id in
            .init(id: id, html_url: nil, state: "running", sessions: [])
        })
        #expect(state.agentRuns[item.key]?.progress == "\(kind.label) running")
        state.agentRuns[item.key]?.progress = "\(kind.label) queued"
        #expect(state.pill(for: item)?.tint == .active)
        #expect(state.workingPills(for: item).first?.tint == .active)
    }
}

@Test @MainActor func startingFixhelpIsDistinctFromAnsweringAnAgent() {
    var pr = workflowItem(.pullRequest)
    pr.humanFeedback = ["first"]
    pr.baseRef = "main"
    pr.headRef = "topic"
    pr.isCrossRepository = false
    let state = AppState(previewItems: [pr])
    #expect(state.pill(for: pr)?.perform == .autofix)
    #expect(state.pill(for: pr)?.tint == .optional)
    for kind in [AgentKind.fixhelp, .autofix] {
        state.agentRuns[pr.key] = AgentRun(phase: .done, kind: kind, repo: pr.repo, headRef: "topic", baseRef: "main",
                                           prompt: "", startedAt: .now, updatedAt: .now,
                                           issues: [AgentIssue(id: 1, title: "Question", description: "", status: .humanInput)])
        #expect(state.pill(for: pr)?.opens == .agent)
        #expect(WebPages.list(state.webRows(), repositories: state.boardRepositories).contains("class=\"pill t-quick\""))
        state.boardColorScheme = .classic
        #expect(WebPages.list(state.webRows(), repositories: state.boardRepositories).contains("class=\"pill t-purple\""))
        state.boardColorScheme = .interactionBased
    }
}

@Test @MainActor func copiedPanelsCarryTheirPillColors() throws {
    let pr = workflowItem(.pullRequest)
    let state = AppState(previewItems: [pr])
    state.agentRuns[pr.key] = AgentRun(phase: .running, kind: .fixhelp, repo: pr.repo, headRef: "topic", baseRef: "main",
                                       prompt: "", startedAt: .now, updatedAt: .now)
    let item = try #require(state.webItem(key: pr.key, pane: .agent))
    for html in [WebPages.actions(item), WebPages.detail(item)] {
        let start = try #require(html.range(of: "<main ")).lowerBound
        let end = try #require(html.range(of: "</main>")).lowerBound
        let panel = html[start..<end]
        #expect(panel.contains("class=\"pill t-active\""))
        #expect(panel.contains(".t-active { --c:"))
    }
}

@Test @MainActor func pendingReviewsAndConcurrentWorkUseDifferentColors() {
    let pr = workflowItem(.pullRequest, copilot: .running)
    let state = AppState(previewItems: [pr])
    state.codespaceTests[pr.key] = CodespaceTest(status: .queued, startedAt: .now, updatedAt: .now)
    #expect(state.pill(for: pr)?.tint == .waiting)
    #expect(state.pill(for: pr)?.companion?.tint == .waiting)
    state.codespaceTests[pr.key]?.status = .running
    #expect(state.pill(for: pr)?.companion?.tint == .active)
    state.boardColorScheme = .classic
    #expect(state.pill(for: pr)?.tint == .indigo)
    #expect(state.pill(for: pr)?.companion?.tint == .teal)
}

@Test func rolloutColorsChangeWithoutChangingTheAction() {
    for batched in [false, true] {
        let classic = PillDisplay.rollout(batched: batched, scheme: .classic)
        let interaction = PillDisplay.rollout(batched: batched, scheme: .interactionBased)
        #expect(classic.tint == (batched ? .blue : .purple))
        #expect(interaction.tint == (batched ? .waiting : .positive))
        #expect(interaction.perform == classic.perform)
    }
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
