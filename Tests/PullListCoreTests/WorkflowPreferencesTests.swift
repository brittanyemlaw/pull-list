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
    pr.humanThreads = 1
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
