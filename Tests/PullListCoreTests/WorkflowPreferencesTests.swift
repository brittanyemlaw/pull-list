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

private func workflowItem(_ kind: ItemKind, copilot: CopilotReview = .absent, stale: Bool = false) -> WorkItem {
    WorkItem(id: "item", kind: kind, number: 1, title: "Item", repo: "team/repo", url: "",
             isDraft: kind == .pullRequest, updatedAt: .now, checks: .none, review: .none, copilot: copilot,
             lastFeedbackAt: nil, mergeable: nil, lanes: [:], queueState: nil, queuePosition: nil,
             headOid: nil, checksDeferred: false, headCommittedAt: .now,
             copilotReviewedAt: stale ? .distantPast : nil, relations: [.assigned])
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
