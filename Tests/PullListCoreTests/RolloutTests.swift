import Foundation
import os
import Testing
@testable import PullListCore

@Suite(.serialized) @MainActor
struct RolloutTests {
    let issue = "team/app#1"
    let report = """
    ```json
    {"pullRequests":[{"url":"https://github.com/team/app/pull/2","featureFlags":[" gate ","gate","Gate"]},
                     {"url":"https://github.com/team/api/pull/2","featureFlags":["gate"]}]}
    ```
    """

    func run(_ kind: AgentKind = .plan) -> AgentRun {
        AgentRun(phase: .done, kind: kind, repo: "team/app", headRef: "", baseRef: "main",
                 prompt: "", startedAt: .now, updatedAt: .now, rolloutAccount: "preview")
    }

    func item(_ number: Int, issue: Bool = true, parent: String? = nil) -> WorkItem {
        WorkItem(id: String(number), kind: issue ? .issue : .pullRequest, number: number, title: "Issue \(number)",
                 repo: "team/app", url: "https://github.com/team/app/issues/\(number)", isDraft: true, updatedAt: .now,
                 checks: .none, review: .none, copilot: .absent, lastFeedbackAt: nil, mergeable: nil, lanes: [:],
                 queueState: nil, queuePosition: nil, headOid: nil, checksDeferred: false, headCommittedAt: nil,
                 copilotReviewedAt: nil, relations: [], parentID: parent)
    }

    func verifyMerges(_ state: AppState) async {
        await state.refreshMerges { key in
            VerifiedMerge(url: "https://github.com/" + key.replacingOccurrences(of: "#", with: "/pull/"), mergedAt: .now)
        }?.value
    }

    @Test func reportsSurviveMergeAndRunCleanup() async throws {
        let state = AppState(previewItems: [item(1), item(2, issue: false, parent: "1")])
        state.agentRuns[issue] = run()
        state.finishBuild(key: issue, message: report)
        #expect(state.agentRuns[issue]?.buildTaskURL == "https://github.com/team/app/pull/2")
        state.clearAgentRun(item(1))
        state.annotations.linkPulls([item(3), item(2, issue: false, parent: "3"), item(4, issue: false, parent: "3")], account: "preview")
        state.annotations.linkPulls([], account: "preview")
        state.pullRequests = []
        let data = try JSONEncoder().encode(state.annotations)
        state.annotations = try JSONDecoder().decode([String: Annotation].self, from: data)
        #expect(state.annotations["team/app#4"]?.rollouts["preview"]?.issue == "team/app#3")
        state.workflow.rolloutBatching = true
        state.createBatch("Release", adding: item(1))
        await verifyMerges(state)
        func flags() -> [String]? {
            state.rollout?.sections.first?.flags.map(\.id)
        }
        #expect(flags() == ["Gate", "gate"])
        let key = "team/app#2"
        var fix = run(.fixhelp)
        fix.phase = .running
        fix.feedbackAtStart = ["first"]
        state.agentRuns[key] = fix
        await state.finish(key: key, run: fix, content: #"{"issues":[],"featureFlags":["renamed"]}"#)
        #expect(state.annotations[key]?.reviewedFeedback.contains("first") == true)
        for reply in [#"{"issues":[]}"#, #"{"issues":[],"featureFlags":[1]}"#, #"{"featureFlags":[]}"#] {
            state.agentRuns[key] = fix
            await state.finish(key: key, run: fix, content: reply)
            #expect(flags() == ["gate", "renamed"])
        }
        state.agentRuns[key] = fix
        await state.finish(key: key, run: fix, content: #"{"issues":[],"featureFlags":[]}"#)
        #expect(flags() == ["gate"])
        #expect(state.rollout?.sections.first?.rows.first?.exceptions.first?.flags == [])
        #expect(try JSONDecoder().decode(Annotation.self, from: Data("{}".utf8)).rollouts.isEmpty)
    }

    @Test func cliAndSyncedCodespaceOutput() throws {
        let state = AppState(previewItems: [])
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let line = try JSONSerialization.data(withJSONObject: ["type": "assistant.message", "data": ["content": report]])
        for code in ["1", "0"] {
            state.agentRuns[issue] = run()
            state.agentRuns[issue]?.buildCLIBase = base
            try line.write(to: URL(fileURLWithPath: base + ".jsonl"))
            try code.write(toFile: base + ".exit", atomically: true, encoding: .utf8)
            state.checkCLIBuild(key: issue, base: base)
            #expect(state.annotations.count == (code == "0" ? 2 : 0))
            #expect(state.agentRuns[issue]?.buildCLIBase == nil)
        }
        state.agentRuns[issue]?.pathOverride = .adr
        state.finishBuild(key: issue, message: "https://github.com/team/docs/pull/7")
        #expect(state.agentRuns[issue]?.buildTaskURL == "https://github.com/team/docs/pull/7")
        #expect(state.annotations["team/docs#7"] == nil)
    }

    private func remoteRun() throws -> String {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let remote = CodespaceRunner.Remote(codespace: "test", base: "/runs/example")
        try JSONEncoder().encode(remote).write(to: URL(fileURLWithPath: base + ".remote"))
        try Data().write(to: URL(fileURLWithPath: base + ".jsonl"))
        return base
    }

    private struct DelayedCommand: Sendable {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)

        func block() {
            started.signal()
            #expect(release.wait(timeout: .now() + 30) == .success)
        }

        @MainActor func waitForStart() async {
            let entered = await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    continuation.resume(returning: started.wait(timeout: .now() + 30) == .success)
                }
            }
            #expect(entered)
        }
    }

    @Test func refreshWhileRemoteBuildCleanupIsBlocked() async throws {
        let base = try remoteRun()
        let cleanup = DelayedCommand()
        let state = AppState(previewItems: []) { _, script, _ in
            #expect(script.hasPrefix("rm -f "))
            cleanup.block()
            return Data()
        }
        state.agentRuns[issue] = run()
        state.agentRuns[issue]?.buildCLIBase = base
        let line = try JSONSerialization.data(withJSONObject: ["type": "assistant.message", "data": ["content": report]])
        try line.write(to: URL(fileURLWithPath: base + ".jsonl"))
        try "0".write(toFile: base + ".exit", atomically: true, encoding: .utf8)
        state.checkCLIBuild(key: issue, base: base)
        await cleanup.waitForStart()
        #expect(!state.commands.hasPendingCancellations)
        #expect(state.agentRuns[issue]?.buildTaskURL == "https://github.com/team/app/pull/2")
        await state.refresh { .init(account: "preview", items: [item(1)], details: [:], warnings: []) }
        #expect(state.pullRequests.first?.key == issue)
        cleanup.release.signal()
        await state.commands.pending[base]?.value
        #expect(CLIRunner.outcome(base) == nil)
        #expect(CodespaceRunner.remote(base) == nil)
    }

    @Test func cancellationWaitsForSyncAndLeavesReplacementAlone() async throws {
        let base = try remoteRun()
        let syncing = DelayedCommand()
        let stopping = DelayedCommand()
        let events = OSAllocatedUnfairLock(initialState: [String]())
        let state = AppState(previewItems: []) { _, script, _ in
            if script.hasPrefix("B=") {
                syncing.block()
                events.withLock { $0.append("synced") }
                return Data("dead\n0\n\n".utf8)
            }
            if script.hasPrefix("P=") {
                #expect(CLIRunner.outcome(base)?.exitCode == 0)
                stopping.block()
                events.withLock { $0.append("stopped") }
            } else if script.hasPrefix("rm -f ") {
                events.withLock { $0.append("removed") }
            }
            return Data()
        }
        state.agentRuns[issue] = run()
        state.agentRuns[issue]?.cliBase = base
        let sync = Task { await state.commands.sync(base) }
        await syncing.waitForStart()
        #expect(!state.commands.hasPendingCancellations)
        state.clearAgentRun(item(1))
        #expect(state.agentRuns[issue] == nil)
        #expect(state.commands.hasPendingCancellations)
        let quit = Task { await state.commands.waitForCancellations() }
        syncing.release.signal()
        await stopping.waitForStart()
        #expect(state.commands.hasPendingCancellations)
        var replacement = run()
        replacement.cliBase = "replacement"
        state.agentRuns[issue] = replacement
        stopping.release.signal()
        await quit.value
        #expect(!state.commands.hasPendingCancellations)
        await sync.value
        state.checkCLIPlan(key: issue, base: base)
        #expect(state.agentRuns[issue] == replacement)
        #expect(events.withLock { $0 } == ["synced", "stopped", "removed"])
        for suffix in [".remote", ".pid", ".jsonl", ".log", ".exit"] {
            #expect(!FileManager.default.fileExists(atPath: base + suffix))
        }
    }

    @Test func clearingChatReusesPendingStop() async throws {
        let base = try remoteRun()
        let stopping = DelayedCommand()
        let events = OSAllocatedUnfairLock(initialState: [String]())
        let state = AppState(previewItems: []) { _, script, _ in
            if script.hasPrefix("P=") {
                if events.withLock({ $0.isEmpty }) { stopping.block() }
                events.withLock { $0.append("stopped") }
            } else if script.hasPrefix("rm -f ") {
                events.withLock { $0.append("removed") }
            }
            return Data()
        }
        state.chats[issue] = ChatThread(base: base)
        state.stopChat(item(1))
        await stopping.waitForStart()
        state.stopChat(item(1))
        state.clearChat(item(1))
        stopping.release.signal()
        await state.commands.waitForCancellations()
        #expect(events.withLock { $0 } == ["stopped", "removed"])
        #expect(CodespaceRunner.remote(base) == nil)
    }

    @Test func stoppingRemoteChatKeepsFilesUntilClear() async throws {
        let base = try remoteRun()
        let stops = OSAllocatedUnfairLock(initialState: 0)
        let state = AppState(previewItems: []) { _, script, _ in
            if script.hasPrefix("P=") { stops.withLock { $0 += 1 } }
            return Data()
        }
        state.chats[issue] = ChatThread(base: base)
        state.stopChat(item(1))
        await state.commands.pending[base]?.value
        #expect(stops.withLock { $0 } == 1)
        #expect(state.chats[issue]?.base == base)
        #expect(CodespaceRunner.remote(base) != nil)
        state.clearChat(item(1))
        await state.commands.pending[base]?.value
        #expect(state.chats[issue] == nil)
        #expect(CodespaceRunner.remote(base) == nil)
    }

    @Test func reportsWaitForVerifiedAccountAndApplyOnce() async throws {
        let state = AppState(previewItems: [])
        state.rolloutAccount = nil
        var build = run()
        build.rolloutAccount = nil
        state.agentRuns[issue] = build
        state.finishBuild(key: issue, message: report)
        let key = "team/app#2"
        var fix = run(.autofix)
        fix.phase = .running
        fix.rolloutAccount = nil
        state.agentRuns[key] = fix
        await state.finish(key: key, run: fix, content: #"{"issues":[],"featureFlags":[]}"#)
        state.agentRuns = [:]
        let saved = try JSONEncoder().encode(state.annotations)
        state.annotations = try JSONDecoder().decode([String: Annotation].self, from: saved)
        await state.refresh { throw URLError(.timedOut) }
        #expect(state.rolloutAccount == nil)
        await state.refresh { .init(account: "verified", items: [], details: [:], warnings: []) }
        let claimed = try #require(state.annotations[key]?.rollouts["verified"])
        #expect(claimed.links == [issue: .build])
        #expect(claimed.flags == [])
        #expect(state.annotations["team/api#2"]?.rollouts["verified"]?.flags == ["gate"])
        #expect(state.annotations[key]?.rollouts.count == 1)
    }

    @Test func newSignInDoesNotClaimUnverifiedReports() async {
        let state = AppState(previewItems: [])
        state.rolloutAccount = nil
        var fix = run(.fixhelp)
        fix.phase = .running
        fix.rolloutAccount = nil
        let key = "team/app#2"
        state.agentRuns[key] = fix
        await state.finish(key: key, run: fix, content: #"{"issues":[],"featureFlags":["old"]}"#)
        state.signedIn = false
        state.signedIn = true
        await state.refresh { .init(account: "new", items: [], details: [:], warnings: []) }
        #expect(state.annotations[key]?.rollouts["new"] == nil)
    }

    @Test func newSignInRefreshesWhileOldFetchIsPending() async {
        let state = AppState(previewItems: [])
        await state.refresh {
            state.signedIn = false
            state.signedIn = true
            await state.refresh {
                .init(account: "new", items: [item(2)], details: [:], warnings: [])
            }
            return .init(account: "old", items: [item(1)], details: [:], warnings: [])
        }
        #expect(state.rolloutAccount == "new")
        #expect(state.pullRequests.map(\.number) == [2])
        #expect(!state.isLoading)
    }

    @Test func staleCloudErrorsLeaveReplacementAndSignInAlone() async {
        let state = AppState(previewItems: [])
        var original = run()
        original.buildTaskID = "old"
        var replacement = run()
        replacement.buildTaskID = "new"
        replacement.buildTaskState = "running"
        state.agentRuns[issue] = original
        await state.checkBuild(key: issue, run: original, task: { _, _ in
            state.agentRuns[issue] = replacement
            throw URLError(.timedOut)
        })
        #expect(state.agentRuns[issue] == replacement)

        await state.checkBuild(key: issue, run: replacement, task: { _, id in
            .init(id: id, html_url: "https://github.com/task", state: "completed",
                  sessions: [.init(id: "session", state: "completed", created_at: nil)])
        }, reply: { _ in
            #expect(state.buildTaskURL(for: replacement)?.absoluteString == "https://github.com/task")
            state.signedIn = false
            state.signedIn = true
            #expect(state.buildTaskURL(for: replacement) == nil)
            throw URLError(.notConnectedToInternet)
        })
        #expect(state.signedIn)
        #expect(state.agentRuns[issue] == replacement)
    }

    @Test func clearedCloudLaunchCannotReplaceOrFailRestartedBuild() {
        let state = AppState(previewItems: [])
        let original = Date()
        var replacement = run()
        replacement.buildStartedAt = original.addingTimeInterval(1)
        replacement.buildTaskID = "new"
        replacement.buildTaskURL = "https://github.com/new"
        state.agentRuns[issue] = replacement

        let old = AgentClient.AgentTask(id: "old", html_url: "https://github.com/old", state: "queued", sessions: [])
        state.finishCloudLaunch(key: issue, startedAt: original, result: .success(old))
        #expect(state.agentRuns[issue] == replacement)
        state.finishCloudLaunch(key: issue, startedAt: original, result: .failure(URLError(.timedOut)))
        #expect(state.agentRuns[issue] == replacement)
    }

    @Test func appFileAndCloudSession() async throws {
        let state = AppState(previewItems: [])
        var app = run()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        app.buildResultPath = file.path
        state.agentRuns[issue] = app
        try report.write(to: file, atomically: true, encoding: .utf8)
        await state.checkBuild(key: issue, run: app)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(state.annotations.count == 2)
        state.annotations = [:]
        var cloud = run()
        cloud.buildTaskID = "build"
        state.agentRuns[issue] = cloud
        await state.checkBuild(key: issue, run: cloud, task: { _, id in
            .init(id: id, html_url: "https://github.com/task", state: "completed",
                  sessions: [.init(id: "session", state: "completed", created_at: nil)])
        }, reply: { id in id == "session" ? report : nil })
        #expect(state.agentRuns[issue]?.buildTaskID == nil)
        #expect(state.annotations["team/api#2"]?.rollouts["preview"]?.flags == ["gate"])
    }

    @Test func rolloutProgressIsLocalAndExplicit() async throws {
        let state = AppState(previewItems: [item(1)])
        state.workflow.rolloutBatching = true
        let batch = try #require(state.createBatch("First", adding: item(1)))
        state.agentRuns[issue] = run()
        state.finishBuild(key: issue, message: report)
        await verifyMerges(state)
        func current() throws -> RolloutProgress { try #require(state.batchPulls.first?.progress) }
        func apply(_ action: AppState.RolloutAction) throws -> Bool {
            let progress = try current()
            return state.updateRollout(action, account: "preview", batch: progress.id, revision: progress.revision)
        }
        let initial = try current()
        #expect(initial.percentages.isEmpty)
        for text in ["", "-1", "100.1", "NaN", "inf", "3x", "50%", "0.1.2"] {
            #expect(try !apply(.record(flag: "gate", percentage: text)))
        }
        #expect(try current() == initial)
        try #require(try apply(.confirm))
        #expect(try current().confirmedAt != nil)
        try #require(try apply(.record(flag: "gate", percentage: "0")))
        #expect(try current().percentages == ["gate": 0])
        #expect(try current().confirmedAt == nil)
        try #require(try apply(.record(flag: "Gate", percentage: "72.5")))
        try #require(try apply(.confirm))
        let confirmed = try current()
        #expect(confirmed.percentages == ["gate": 0, "Gate": 72.5])
        #expect(confirmed.confirmedAt != nil)
        try #require(try apply(.record(flag: "Gate", percentage: "72.50")))
        state.finishBuild(key: issue, message: report)
        try #require(state.renameBatch(batch, to: "New title"))
        state.refreshBatch()
        #expect(try current() == confirmed)
        let data = try JSONEncoder().encode(AnnotationStore(annotations: state.annotations, batches: state.batches))
        let saved = try AnnotationStore.decode(data)
        let restored = AppState(previewItems: [item(1)])
        restored.annotations = saved.annotations
        restored.batches = saved.batches
        restored.workflow.rolloutBatching = true
        restored.refreshBatch()
        #expect(restored.batchPulls.first?.progress == confirmed)
        for flag in ["gate", "Gate"] {
            try #require(try apply(.record(flag: flag, percentage: "100")))
        }
        #expect(try current().confirmedAt == nil)
        try #require(try apply(.confirm))
        state.perform(.batchForRollout, on: item(3))
        #expect(try current().confirmedAt == nil)
        try #require(try apply(.confirm))
        state.finishBuild(key: issue, message: report.replacingOccurrences(of: "Gate", with: "new"))
        #expect(try current().confirmedAt == nil)
        #expect(try current().percentages == ["gate": 100])
    }

    @Test func pairedRolloutRejectsStaleEditsAndAllowsRollback() async throws {
        let state = AppState(previewItems: [item(1), item(3)])
        state.workflow.rolloutBatching = true
        state.createBatch("First")
        for member in state.pullRequests {
            state.perform(.batchForRollout, on: member)
            state.agentRuns[member.key] = run()
            state.finishBuild(key: member.key, message: report.replacingOccurrences(of: "/pull/2", with: "/pull/\(member.number + 10)"))
        }
        await verifyMerges(state)
        let first = try #require(state.batchPulls.first?.progress)
        let page = WebPages.list([], repositories: [], rollout: state.rollout, showingRollout: true)
        #expect(page.components(separatedBy: "name=\"flag\" value=\"gate\"").count == 2)
        #expect(page.contains("Confirm full rollout"))
        func post(_ snapshot: RolloutProgress, _ percentage: String? = nil, flag: String = "gate") -> String? {
            var fields = ["batchAccount": "preview", "revision": snapshot.revision.uuidString]
            if let percentage {
                fields["flag"] = flag
                fields["percentage"] = percentage
            }
            return state.runFromWeb(key: snapshot.id.uuidString, command: percentage == nil ? "confirmRollout" : "recordRollout", fields: fields)
        }
        let stale = "/?rollout=1&stale=1"
        #expect(post(first, "20", flag: "unknown") == stale)
        #expect(post(first, "101") == stale)
        #expect(post(first, "75") == "/?rollout=1")
        #expect(post(first) == stale)
        let partial = try #require(state.batchPulls.first?.progress)
        #expect(post(partial) == "/?rollout=1")
        let confirmed = try #require(state.batchPulls.first?.progress)
        #expect(confirmed.confirmedAt != nil)
        #expect(confirmed.percentages == ["gate": 75])
        state.rolloutAccount = "other"
        state.createBatch("First", adding: item(1))
        #expect(post(confirmed, "0") == stale)
        #expect(state.batchPulls.first?.progress?.percentages.isEmpty == true)
        state.rolloutAccount = "preview"
        #expect(post(confirmed, "10") == "/?rollout=1")
        #expect(state.batchPulls.first?.progress?.confirmedAt == nil)
        #expect(state.batchPulls.first?.progress?.percentages == ["gate": 10])
        let previous = try #require(state.batchPulls.first?.progress)
        for member in state.pullRequests { state.perform(.unbatchForRollout, on: member) }
        state.perform(.batchForRollout, on: item(1))
        #expect(state.batchPulls.first?.progress?.revision != previous.revision)
        #expect(post(previous, "80") == stale)
        #expect(state.batchPulls.first?.progress?.percentages.isEmpty == true)
    }

    @Test func sharedFlagsStayIndependentAcrossBatches() async throws {
        let state = AppState(previewItems: [])
        state.workflow.rolloutBatching = true
        let first = try #require(state.createBatch("One", adding: item(1)))
        let second = try #require(state.createBatch("Two", adding: item(3)))
        for member in [item(1), item(3)] {
            state.annotations.record(AgentPrompt.buildPulls(report), issue: member.key, account: "preview")
        }
        await verifyMerges(state)
        let one = try #require(state.batchPulls.first?.progress)
        let two = try #require(state.batchPulls.last?.progress)
        try #require(state.updateRollout(.confirm, account: "preview", batch: first, revision: one.revision))
        try #require(state.updateRollout(.record(flag: "gate", percentage: "20"), account: "preview",
                                         batch: second, revision: two.revision))
        let confirmed = try #require(state.batchPulls.first?.progress)
        #expect(confirmed.confirmedAt != nil)
        #expect(confirmed.percentages.isEmpty)
        #expect(state.batchPulls.last?.progress?.percentages == ["gate": 20])
        try #require(state.closeBatch(first))
        #expect(!state.updateRollout(.record(flag: "gate", percentage: "50"), account: "preview",
                                     batch: first, revision: confirmed.revision))
        #expect(state.batchPulls.first?.progress?.percentages == ["gate": 20])
    }

    @Test func standaloneCorrectionsInvalidateOnlyWhenEffectiveFlagsChange() async throws {
        let state = AppState(previewItems: [])
        state.workflow.rolloutBatching = true
        state.createBatch("Standalone")
        let group = try #require(state.batchPulls.first)
        let url = "https://github.com/team/api/pull/7"
        state.mergeLookup = { _ in VerifiedMerge(url: url, mergedAt: .now) }
        try #require(state.changePull(.addPull, account: group.account, batch: group.batch, value: url))
        await state.mergeCheck?.task.value
        func correct(_ flags: String) throws {
            try #require(state.changePull(.saveFlags, account: group.account, batch: group.batch, key: "team/api#7", value: flags))
        }
        try correct("a, b")
        let initial = try #require(state.batchPulls.first?.progress)
        try #require(state.updateRollout(.confirm, account: group.account, batch: group.batch, revision: initial.revision))
        let confirmed = try #require(state.batchPulls.first?.progress)
        #expect(confirmed.confirmedAt != nil)
        try correct("b, a")
        #expect(state.batchPulls.first?.progress == confirmed)
        try correct("b")
        #expect(state.batchPulls.first?.progress?.confirmedAt == nil)
        #expect(state.batchPulls.first?.progress?.targets.flags == ["b"])
    }

    @Test func rolloutBatchIsExplicitAndScoped() async throws {
        var first = item(1)
        first.hasMergedPullRequest = true
        let state = AppState(previewItems: [first, item(3)])
        state.workflow.rolloutBatching = true
        #expect(state.rollout?.sections.isEmpty == true)
        #expect(state.pill(for: first)?.perform == .batchForRollout)
        state.perform(.batchForRollout, on: first)
        #expect(state.batchEditor?.issue?.key == issue)
        #expect(!state.isBatched(first))
        let one = try #require(state.createBatch(" One "))
        #expect(!state.performFromWeb(key: issue, action: "batchForRollout"))
        let fields = ["revision": state.batchRevision.uuidString, "batch": one.uuidString]
        #expect(state.runFromWeb(key: issue, command: "batchForRollout", fields: fields) == "/#\(WebPages.anchor(issue))")
        state.perform(.batchForRollout, on: item(3))
        #expect(state.membership(item(3).key)?.batch == one)
        state.annotations.record(AgentPrompt.buildPulls(report), issue: "Team/App#1", account: "preview")
        let other = #"{"pullRequests":[{"url":"https://github.com/team/app/pull/5","featureFlags":["gate","<other>"]}]}"#
        state.annotations.record(AgentPrompt.buildPulls(other), issue: "team/app#3", account: "preview")
        await verifyMerges(state)
        let tab = try #require(state.createTab("Empty", copying: nil, includeNew: false))
        state.setRepository(first.repo, visible: false, in: tab)
        #expect(state.webRows(in: tab).isEmpty)
        let section = try #require(state.rollout?.sections.first)
        #expect(section.rows.map(\.id) == [issue, "team/app#3"])
        #expect(section.flags.map(\.id) == ["<other>", "Gate", "gate"])
        #expect(section.flags.last?.reports.map(\.id) == ["team/api#2", "team/app#2", "team/app#5"])
        #expect(section.flags.last?.shared.isEmpty == true)
        let two = try #require(state.createBatch("Two"))
        #expect(state.assign(item(3).key, to: two))
        #expect(state.renameBatch(one, to: " Renamed "))
        #expect(state.rollout?.sections.first?.id == one)
        #expect(state.rollout?.sections.last?.flags.last?.shared == ["Renamed"])
        #expect(state.rollout?.sections.first?.flags.first?.shared == [])
        let page = WebPages.list([], repositories: state.repositories(in: tab), rollout: state.rollout, showingRollout: true,
                                 boardTabs: state.boardTabs, tabID: tab)
        #expect(!page.contains("/repositories"))
        #expect(!page.contains("All repositories hidden"))
        #expect(page.contains("&lt;other&gt;"))
        #expect(page.contains("Also in: Two"))
        #expect(page.contains("https://github.com/team/app/issues/1"))
        #expect(page.contains("https://github.com/team/api/pull/2"))
        #expect(page.contains("unbatchForRollout"))
        state.workflow.rolloutBatching = false
        #expect(state.rollout == nil)
        #expect(!WebPages.list([], repositories: [], rollout: state.rollout, showingRollout: true).contains(">Rollout</a>"))
        #expect(!state.assign(issue, to: nil))
        state.workflow.rolloutBatching = true
        state.rolloutAccount = "other"
        #expect(state.rollout?.sections.isEmpty == true)
        #expect(!state.isBatched(first))
        #expect(!state.assign(issue, to: one, issue: first))
        state.createBatch("Other", adding: first)
        #expect(state.rollout?.sections.first?.rows.first?.reports.isEmpty == true)
        state.rolloutAccount = "preview"
        #expect(state.rollout?.sections.count == 2)
        state.pullRequests = []
        #expect(state.runFromWeb(key: issue, command: "unbatchForRollout", fields: fields) == "/?rollout=1&stale=1")
        #expect(state.isBatched(first))
        let remove = ["revision": state.batchRevision.uuidString, "batch": one.uuidString]
        #expect(state.runFromWeb(key: issue, command: "unbatchForRollout", fields: remove) == "/?rollout=1")
        #expect(state.rollout?.sections.last?.flags.last?.shared.isEmpty == true)
        state.perform(.batchForRollout, on: first)
        #expect(state.batchEditor?.issue?.key == issue)
        #expect(!state.isBatched(first))
        #expect(state.assign(issue, to: one, issue: first))
        #expect(state.rollout?.sections.first?.flags.map(\.id) == ["Gate", "gate"])
    }

    @Test func cachedChecklistMigratesBeforeOfflineEdits() async throws {
        let state = AppState(previewItems: [])
        state.rolloutAccount = nil
        state.workflow.rolloutBatching = true
        state.annotations[issue, default: Annotation()].rollouts["cached", default: RolloutNote()].batchTitle = "Saved"
        state.loadCache(Data("""
        {"fetchedAt":"2026-01-01T00:00:00Z","pullRequests":[],"account":"cached"}
        """.utf8))

        let batch = try #require(state.activeBatches.first)
        #expect(batch.members[issue]?.title == "Saved")
        #expect(state.assign(issue, to: nil))
        await state.refresh { .init(account: "cached", items: [item(1)], details: [:], warnings: []) }
        #expect(!state.isBatched(item(1)))
    }

    @Test func migrationAndClosureSurviveRestart() async throws {
        let legacy = Data("""
        {"team/app#1":{"batchedForRollout":true},
         "team/app#3":{"rollouts":{"preview":{"batchTitle":"Saved"},"other":{"batchTitle":"Other title"}}},
         "team/api#2":{"rollouts":{"preview":{"issue":"team/app#3","flags":["gate"]}}}}
        """.utf8)
        let state = AppState(previewItems: [item(1)])
        state.annotations = try AnnotationStore.decode(legacy).annotations
        state.rolloutAccount = nil
        await state.refresh { throw URLError(.timedOut) }
        #expect(state.annotations[issue]?.batchedForRollout == true)
        await state.refresh { .init(account: "preview", items: [item(1)], details: [:], warnings: []) }
        state.workflow.rolloutBatching = true
        await state.refreshBatch { _ in throw URLError(.timedOut) }?.value
        let batch = try #require(state.activeBatches.first)
        #expect(batch.name == "Default")
        #expect(batch.members[issue]?.title == "Issue 1")
        #expect(batch.members["team/app#3"]?.title == "Saved")
        #expect(state.assign(issue, to: nil))
        #expect(state.closeBatch(batch.id))
        let data = try JSONEncoder().encode(AnnotationStore(annotations: state.annotations, batches: state.batches))
        let saved = try AnnotationStore.decode(data)
        let restarted = AppState(previewItems: [])
        restarted.annotations = saved.annotations
        restarted.batches = saved.batches
        restarted.workflow.rolloutBatching = true
        #expect(restarted.refreshBatch { _ in Issue.record("Checked a closed batch"); return .closed } == nil)
        #expect(restarted.activeBatches.isEmpty)
        let history = try #require(restarted.batches["preview"]?.first)
        #expect(history.id == batch.id && history.closed)
        #expect(history.members[issue] == nil)
        #expect(history.members["team/app#3"]?.title == "Saved")
        let next = try #require(restarted.createBatch("Next", adding: item(3)))
        #expect(restarted.rollout?.sections.first?.flags.isEmpty == true)
        restarted.mergeLookup = { _ in VerifiedMerge(url: "https://github.com/team/api/pull/2", mergedAt: .now) }
        #expect(restarted.changePull(.confirmPull, account: "preview", batch: next, key: "team/api#2", issue: "team/app#3"))
        await restarted.mergeCheck?.task.value
        #expect(restarted.rollout?.sections.first?.flags.first?.id == "gate")
        #expect(restarted.rollout?.sections.first?.flags.first?.shared == [])
        restarted.rolloutAccount = "other"
        await restarted.refreshBatch { _ in throw URLError(.timedOut) }?.value
        #expect(restarted.activeBatches.first?.members["team/app#3"]?.title == "Other title")
        #expect(!restarted.isBatched(item(1)))
    }

    @Test func webChangesUseCurrentSnapshot() throws {
        var first = item(1)
        first.hasMergedPullRequest = true
        let state = AppState(previewItems: [first])
        state.workflow.rolloutBatching = true
        func post(_ command: String, _ fields: [String: String], revision: UUID? = nil) -> String? {
            var form = fields
            form["revision"] = (revision ?? state.batchRevision).uuidString
            return state.runFromWeb(key: issue, command: command, fields: form)
        }
        func board() -> String { WebPages.list(state.webRows(in: nil), repositories: []) }
        #expect(board().contains("data-batch-picker"))
        #expect(post("batchForRollout", ["name": "First"]) == "/#\(WebPages.anchor(issue))")
        let one = try #require(state.membership(issue)?.batch)
        #expect(post("createBatch", ["name": "Second"]) == "/?rollout=1")
        let two = try #require(state.activeBatches.last?.id)
        let revision = state.batchRevision
        #expect(post("renameBatch", ["batch": two.uuidString, "name": "Next"]) == "/?rollout=1")
        #expect(post("closeBatch", ["batch": two.uuidString], revision: revision) == "/?rollout=1&stale=1")
        let beforeMove = state.batchRevision
        state.pullRequests = []
        #expect(post("moveBatch", ["batch": one.uuidString, "target": two.uuidString]) == "/?rollout=1")
        #expect(post("unbatchForRollout", ["batch": one.uuidString], revision: beforeMove) == "/?rollout=1&stale=1")
        #expect(state.membership(issue)?.batch == two)
        #expect(post("closeBatch", ["batch": two.uuidString]) == "/?rollout=1")
        state.pullRequests = [first]
        #expect(!board().contains("data-batch-picker"))
        #expect(board().contains(one.uuidString))
        state.createBatch("Third")
        #expect(board().contains("data-batch-picker"))
        let beforeSwitch = state.batchRevision
        state.rolloutAccount = "other"
        #expect(post("batchForRollout", ["name": "Wrong account"], revision: beforeSwitch) == "/?stale=1")
        #expect(state.activeBatches.isEmpty)
    }

    @Test func movedMemberIgnoresPendingClosureAndKeepsPartialReports() async throws {
        let state = AppState(previewItems: [])
        state.workflow.rolloutBatching = true
        let one = try #require(state.createBatch("First", adding: item(1)))
        let two = try #require(state.createBatch("Next"))
        state.annotations.record(AgentPrompt.buildPulls(report), issue: issue, account: "preview")
        state.annotations["team/app#6"] = Annotation()
        state.annotations["team/app#6"]?.rollouts["preview"] = RolloutNote(issue: issue, fromBuild: true)
        state.annotations["team/app#7"] = Annotation()
        state.annotations["team/app#7"]?.rollouts["preview"] = RolloutNote(issue: issue, fromBuild: true, flags: [])
        await verifyMerges(state)
        await state.refreshBatch { key in
            #expect(state.assign(key, to: two))
            #expect(state.assign(key, to: one))
            return .closed
        }?.value
        #expect(state.membership(issue)?.batch == one)
        let page = WebPages.list([], repositories: [], rollout: state.rollout, showingRollout: true)
        #expect(page.contains("<code>gate</code>"))
        #expect(page.contains("team/app#6</a>: Flags not reported"))
        #expect(page.contains("team/app#7</a>: No flags needed"))
        await state.refreshBatch { _ in
            state.rolloutAccount = "other"
            return .closed
        }?.value
        state.rolloutAccount = "preview"
        #expect(state.membership(issue)?.batch == one)
    }

    @Test func removalBeforeFirstRefreshSurvivesMigration() async throws {
        let state = AppState(previewItems: [item(1)])
        state.workflow.rolloutBatching = true
        state.annotations[issue] = try JSONDecoder().decode(Annotation.self, from: Data(#"{"batchedForRollout":true}"#.utf8))
        state.createBatch("One", adding: item(1))
        #expect(state.assign(issue, to: nil))
        let data = try JSONEncoder().encode(state.annotations)
        state.annotations = try JSONDecoder().decode([String: Annotation].self, from: data)
        await state.refreshBatch()?.value
        #expect(state.activeBatches.count == 1)
        #expect(!state.isBatched(item(1)))
    }

    @Test(arguments: [true, false])
    func newerBoardRefreshSupersedesPendingClosure(refreshBatchBeforeReply: Bool) async throws {
        let state = AppState(previewItems: [])
        state.workflow.rolloutBatching = true
        state.createBatch("One", adding: item(1))
        let check = try #require(state.refreshBatch { _ in
            state.pullRequests = [item(1)]
            if refreshBatchBeforeReply { state.refreshBatch() }
            return .closed
        })
        #expect(state.pullRequests.isEmpty)
        await check.value
        if !refreshBatchBeforeReply { state.refreshBatch() }
        #expect(state.verifiedBatch == [issue])
        #expect(state.isBatched(item(1)))
    }

    @Test func missingRowsNeedPositiveClosureEvidence() async throws {
        let state = AppState(previewItems: [item(1), item(5)])
        state.workflow.rolloutBatching = true
        state.annotations[issue] = try JSONDecoder().decode(Annotation.self, from: Data(#"{"batchedForRollout":true}"#.utf8))
        state.annotations["team/app#5"] = state.annotations[issue]
        state.createBatch("Release", adding: item(3))
        state.perform(.batchForRollout, on: item(4))
        state.perform(.batchForRollout, on: item(5))
        state.pullRequests.removeLast()
        let report = #"{"pullRequests":[{"url":"https://github.com/team/app/pull/9","featureFlags":[]}]}"#
        state.annotations.record(AgentPrompt.buildPulls(report), issue: "team/app#3", account: "preview")
        await verifyMerges(state)
        var checked = Set<String>()
        await state.refreshBatch { key in
            checked.insert(key)
            switch key {
            case "team/app#3": return .open("Updated title")
            case "team/app#4": return .closed
            default: throw GitHubError(message: "not found")
            }
        }?.value
        #expect(checked == ["team/app#3", "team/app#4", "team/app#5"])
        let rows = try #require(state.rollout?.sections.flatMap(\.rows).sorted { $0.id < $1.id })
        #expect(rows.map(\.title) == ["Issue 1", "Updated title", "Issue 5"])
        #expect(rows.map(\.verified) == [true, true, false])
        #expect(rows.map(\.reports.count) == [0, 1, 0])
        #expect(rows[1].exceptions.first?.flags == [])
        state.pullRequests = []
        await state.refreshBatch { _ in throw URLError(.timedOut) }?.value
        #expect(state.rollout?.sections.flatMap(\.rows).map(\.title).sorted() == rows.map(\.title).sorted())
        #expect(state.verifiedBatch.isEmpty)
        #expect(WebPages.list([], repositories: [], rollout: state.rollout, showingRollout: true).contains("Couldn't verify issue"))
        await state.refreshBatch { _ in .closed }?.value
        #expect(state.activeBatches.allSatisfy { $0.members.isEmpty })
        #expect(WebPages.list([], repositories: [], rollout: state.rollout, showingRollout: true).contains("No issues batched"))
        #expect(state.annotations["team/app#9"]?.rollouts["preview"]?.flags == [])
    }

    @Test func timelinePullGetsBoardOrderWhenItFirstAppears() async throws {
        var first = item(1)
        let pull = item(2, issue: false)
        first.issuePulls = [IssuePull(key: pull.key, source: .connected)]
        let state = AppState(previewItems: [])
        await state.refresh { .init(account: "preview", items: [first], details: [:], warnings: []) }
        await state.refresh { .init(account: "preview", items: [first, pull], details: [:], warnings: []) }
        let added = try #require(state.annotations[pull.key])
        let existing = try #require(state.annotations[first.key])
        #expect(added.order < existing.order)
        #expect(added.rollouts["preview"]?.links[issue] == .connected)
    }

    @Test func mentionsNeedConfirmationEvenWhenAnotherIssueHasVerifiedTheMerge() async throws {
        var first = item(1)
        first.issuePulls = [IssuePull(key: "team/api#2", source: .mention)]
        let state = AppState(previewItems: [first, item(3)])
        state.workflow.rolloutBatching = true
        state.createBatch("Release")
        for issue in state.pullRequests { state.perform(.batchForRollout, on: issue) }
        state.annotations.linkPulls([first], account: "preview")
        state.annotations["team/api#2"]?.rollouts["preview"]?.flags = ["gate"]
        state.annotations["team/app#4"] = Annotation()
        state.annotations["team/app#4"]?.rollouts["preview"] = RolloutNote(issue: issue)
        let group = try #require(state.batchPulls.first)
        #expect(group.pulls.map(\.mentions) == [[issue], [issue]])
        #expect(state.pendingPulls.isEmpty)
        #expect(group.shipped.isEmpty)
        state.annotations.record(AgentPrompt.buildPulls(report), issue: "team/app#3", account: "preview")
        var lookedUp = Set<String>()
        state.mergeLookup = { key in
            lookedUp.insert(key)
            return VerifiedMerge(url: "https://github.com/" + key.replacingOccurrences(of: "#", with: "/pull/"), mergedAt: .now)
        }
        await state.refreshMerges(lookup: state.mergeLookup)?.value
        #expect(lookedUp == ["team/api#2", "team/app#2"])
        #expect(state.batchPulls.first?.shipped.first?.issues == ["team/app#3"])
        state.pullRequests = []
        let fields = ["batchAccount": "preview", "batch": group.batch.uuidString, "issue": issue,
                      "revision": state.batchRevision.uuidString]
        #expect(state.runFromWeb(key: "team/api#2", command: "confirmPull", fields: fields) == "/?rollout=1")
        #expect(state.runFromWeb(key: "team/api#2", command: "confirmPull", fields: fields) == "/?rollout=1&stale=1")
        state.annotations.linkPulls([], account: "preview")
        let data = try JSONEncoder().encode(state.annotations)
        state.annotations = try JSONDecoder().decode([String: Annotation].self, from: data)
        #expect(state.batchPulls.first?.shipped.first?.issues == [issue, "team/app#3"])
        #expect(state.rollout?.sections.first?.flags.last?.reports.map(\.id) == ["team/api#2", "team/app#2"])
        #expect(state.pendingPulls.isEmpty)
        #expect(state.changePull(.confirmPull, account: "preview", batch: group.batch, key: "team/app#4", issue: issue))
        await state.mergeCheck?.task.value
        #expect(state.batchPulls.first?.shipped.count == 3)
    }

    @Test func pairedStandalonePullRetriesAndKeepsManualFlags() async throws {
        let state = AppState(previewItems: [])
        state.workflow.rolloutBatching = true
        let batch = try #require(state.createBatch("Standalone"))
        let url = "https://github.com/Other/Repo/pull/42"
        let key = "Other/Repo#42"
        var attempts = 0
        state.mergeLookup = { requested in
            #expect(requested == key.lowercased())
            attempts += 1
            if attempts == 1 { throw URLError(.timedOut) }
            if attempts == 2 { return nil }
            return VerifiedMerge(url: url, mergedAt: .now)
        }
        func post(_ command: String, _ extra: [String: String] = [:]) -> String? {
            var fields = ["batchAccount": "preview", "batch": batch.uuidString, "revision": state.batchRevision.uuidString]
            fields.merge(extra) { _, new in new }
            return state.runFromWeb(key: key, command: command, fields: fields)
        }
        let ok = "/?rollout=1", stale = "/?rollout=1&stale=1"
        #expect(post("addPull", ["pullURL": url, "text": "agent"]) == stale)
        #expect(post("addPull", ["pullURL": url, "batch": UUID().uuidString]) == stale)
        #expect(post("addPull", ["pullURL": url, "revision": UUID().uuidString]) == stale)
        #expect(post("addPull", ["pullURL": url, "batchAccount": "other"]) == stale)
        #expect(post("addPull", ["pullURL": "https://github.com/other/repo/issues/42"]) == stale)
        #expect(post("addPull", ["pullURL": url]) == ok)
        await state.mergeCheck?.task.value
        #expect(state.batchPulls.first?.pulls.first?.status == "Couldn't verify merge")
        #expect(state.batchPulls.first?.shipped.isEmpty == true)
        #expect(post("retryPull") == ok)
        await state.mergeCheck?.task.value
        #expect(state.batchPulls.first?.pulls.first?.status == "Not merged")
        #expect(post("saveFlags", ["pullFlags": ""]) == stale)
        await state.refreshMerges(lookup: state.mergeLookup)?.value
        #expect(state.batchPulls.first?.shipped.count == 1)
        #expect(state.batchPulls.first?.shipped.first?.flags == nil)
        #expect(post("saveFlags", ["pullFlags": " gate,gate , next "]) == ok)
        #expect(state.batchPulls.first?.shipped.first?.flags == ["gate", "next"])
        #expect(post("saveFlags", ["pullFlags": "gate,,next"]) == stale)
        #expect(post("saveFlags", ["pullFlags": ""]) == ok)
        let late = try #require(BuildPull(["url": url.lowercased(), "featureFlags": ["agent"]]))
        state.annotations.record([late], issue: issue, account: "preview")
        state.perform(.batchForRollout, on: item(1))
        #expect(state.batchPulls.first?.shipped.count == 1)
        #expect(state.batchPulls.first?.shipped.first?.flags == [])
        #expect(post("removePull") == ok)
        #expect(state.batchPulls.first?.shipped.first?.direct == false)
        #expect(state.annotations[key]?.rollouts["preview"]?.flags == ["agent"])
        #expect(state.assign(issue, to: nil))
        #expect(state.batchPulls.first?.shipped.isEmpty == true)
        #expect(post("addPull", ["pullURL": url.lowercased()]) == ok)
        #expect(state.batchPulls.first?.shipped.first?.flags == [])
        #expect(attempts == 3)
        #expect(state.closeBatch(batch))
        #expect(post("addPull", ["pullURL": url]) == stale)
        #expect(state.batchPulls.isEmpty)
    }

    @Test func retryRechecksFailureWhileAnotherLookupIsRunning() async throws {
        let state = AppState(previewItems: [item(1)])
        state.workflow.rolloutBatching = true
        state.createBatch("Release", adding: item(1))
        state.annotations.record(AgentPrompt.buildPulls(report), issue: issue, account: "preview")
        let batch = try #require(state.batchPulls.first?.batch)
        let key = "team/app#2"
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let initial = state.refreshMerges { requested in
            if requested == key { throw URLError(.timedOut) }
            for await _ in gate {}
            return nil
        }
        for _ in 0..<100 where state.mergeStatuses[key] == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(state.mergeStatuses[key] != nil)
        state.mergeLookup = { requested in
            guard requested == key else { return nil }
            return VerifiedMerge(url: "https://github.com/team/app/pull/2", mergedAt: .now)
        }
        try #require(state.changePull(.retryPull, account: "preview", batch: batch, key: key))
        release.finish()
        await initial?.value
        await state.mergeCheck?.task.value
        #expect(state.annotations[key]?.rollouts["preview"]?.merge != nil)
    }

    @Test(arguments: [true, false])
    func staleMergeCannotSurviveAccountOrMembershipChange(switchAccount: Bool) async throws {
        let state = AppState(previewItems: [])
        state.workflow.rolloutBatching = true
        let batch = try #require(state.createBatch("Release"))
        let url = "https://github.com/team/app/pull/2"
        state.mergeLookup = { key in
            if switchAccount { state.rolloutAccount = "other" }
            else { state.changePull(.removePull, account: "preview", batch: batch, key: key) }
            return VerifiedMerge(url: url, mergedAt: .now)
        }
        #expect(state.changePull(.addPull, account: "preview", batch: batch, value: url))
        await state.mergeCheck?.task.value
        #expect(state.annotations["team/app#2"]?.rollouts["preview"]?.merge == nil)
        #expect(state.batchPulls.flatMap(\.pulls).isEmpty)
    }

    @Test func mergeRequiresMatchingPullAndPositiveEvidence() throws {
        func decode(_ merged: Bool, date: String = "null", key: String = "team/API#2") throws -> VerifiedMerge? {
            let data = Data("""
            {"html_url":"https://github.com/Team/api/pull/2","number":2,"merged":\(merged),"merged_at":\(date)}
            """.utf8)
            return try GitHubClient.rolloutPullResponse(data, key: key)
        }
        let date = #""2026-12-24T10:00:00Z""#
        #expect(try decode(true, date: date)?.url == "https://github.com/Team/api/pull/2")
        #expect(try decode(false) == nil)
        #expect(throws: GitHubError.self) { try decode(true) }
        #expect(throws: GitHubError.self) { try decode(true, date: date, key: "team/app#2") }
        #expect(throws: GitHubError.self) { try decode(true, date: date, key: "team/api#3") }
    }

    @Test func evidenceIsPerIssueAndNeverDowngrades() throws {
        var notes = ["Team/API#2": Annotation()]
        notes["Team/API#2"]?.rollouts["preview"] = RolloutNote(issue: issue)
        var other = item(3)
        other.issuePulls = [IssuePull(key: "team/api#2", source: .mention)]
        notes.linkPulls([other], account: "preview")
        let old = try #require(notes["Team/API#2"]?.rollouts["preview"])
        #expect(old.links[issue] == .unknown)
        #expect(old.links[other.key] == .mention)
        var first = item(1)
        first.issuePulls = [IssuePull(key: "team/api#2", source: .connected)]
        notes.linkPulls([first], account: "preview")
        notes.record(AgentPrompt.buildPulls(report), issue: other.key, account: "preview")
        notes.linkPulls([other], account: "preview")
        #expect(notes["Team/API#2"]?.rollouts["preview"]?.links == [issue: .connected, other.key: .build])
        #expect(notes["team/api#2"] == nil)
    }

    @Test func onlyMatchingIssuesCanConfirmClosure() throws {
        let data = Data(#"{"html_url":"https://github.com/team/app/issues/1","state":"closed"}"#.utf8)
        #expect(try GitHubClient.batchIssueResponse(data, key: issue) == .closed)
        #expect(throws: GitHubError.self) { try GitHubClient.batchIssueResponse(data, key: "team/api#1") }
        let partial = Data(#"{"html_url":"https://github.com/team/app/issues/1"}"#.utf8)
        #expect(throws: GitHubError.self) { try GitHubClient.batchIssueResponse(partial, key: issue) }
    }
}
