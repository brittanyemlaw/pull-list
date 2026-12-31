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
        func flags() -> RolloutFlags {
            RolloutFlags(state.annotations.values.compactMap { $0.rollouts["preview"] }.filter { $0.issue == issue })
        }
        #expect(flags().names == ["Gate", "gate"])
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
            #expect(flags().names == ["gate", "renamed"])
        }
        state.agentRuns[key] = fix
        await state.finish(key: key, run: fix, content: #"{"issues":[],"featureFlags":[]}"#)
        #expect(flags().names == ["gate"])
        #expect(!flags().incomplete)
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
        #expect(state.annotations[key]?.rollouts["verified"] == RolloutNote(issue: issue, fromBuild: true, flags: []))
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

    @Test func rolloutBatchIsExplicitAndScoped() async throws {
        var first = item(1)
        first.hasMergedPullRequest = true
        let state = AppState(previewItems: [first, item(3)])
        state.workflow.rolloutBatching = true
        #expect(state.rolloutRows?.isEmpty == true)
        #expect(state.pill(for: first)?.perform == .batchForRollout)
        #expect(state.performFromWeb(key: issue, action: "batchForRollout"))
        state.perform(.batchForRollout, on: item(3))
        state.annotations.record(AgentPrompt.buildPulls(report), issue: "Team/App#1", account: "preview")
        let other = #"{"pullRequests":[{"url":"https://github.com/team/app/pull/5","featureFlags":["gate","<other>"]}]}"#
        state.annotations.record(AgentPrompt.buildPulls(other), issue: "team/app#3", account: "preview")
        let tab = try #require(state.createTab("Empty", copying: nil, includeNew: false))
        state.setRepository(first.repo, visible: false, in: tab)
        #expect(state.webRows(in: tab).isEmpty)
        let rows = try #require(state.rolloutRows)
        #expect(rows.map(\.id) == [issue, "team/app#3"])
        #expect(rows.first?.shared == ["gate"])
        let page = WebPages.list([], repositories: state.repositories(in: tab), rollout: rows, showingRollout: true,
                                 boardTabs: state.boardTabs, tabID: tab)
        #expect(!page.contains("/repositories"))
        #expect(!page.contains("All repositories hidden"))
        #expect(page.contains("&lt;other&gt;"))
        #expect(page.components(separatedBy: "<strong>Shared</strong>").count == 3)
        #expect(page.contains("https://github.com/team/app/issues/1"))
        #expect(page.contains("unbatchForRollout"))
        state.workflow.rolloutBatching = false
        #expect(state.rolloutRows == nil)
        #expect(!WebPages.list([], repositories: [], rollout: state.rolloutRows, showingRollout: true).contains(">Rollout</a>"))
        #expect(!state.unbatch(issue, account: "preview"))
        state.workflow.rolloutBatching = true
        state.rolloutAccount = "other"
        #expect(state.rolloutRows?.isEmpty == true)
        #expect(!state.isBatched(first))
        #expect(!state.unbatch(issue, account: "preview"))
        state.perform(.batchForRollout, on: first)
        #expect(state.rolloutRows?.first?.flagStatus == "Flags not reported")
        state.rolloutAccount = "preview"
        #expect(state.rolloutRows?.count == 2)
        state.pullRequests = []
        #expect(state.runFromWeb(key: issue, command: "unbatchForRollout", fields: ["batchAccount": "preview"]) == "/?rollout=1")
        #expect(state.rolloutRows?.first?.shared.isEmpty == true)
        state.perform(.batchForRollout, on: first)
        #expect(state.rolloutRows?.first?.flags.names == ["Gate", "gate"])
    }

    @Test func removalBeforeFirstRefreshSurvivesMigration() async throws {
        let state = AppState(previewItems: [item(1)])
        state.workflow.rolloutBatching = true
        state.annotations[issue] = try JSONDecoder().decode(Annotation.self, from: Data(#"{"batchedForRollout":true}"#.utf8))
        state.perform(.batchForRollout, on: item(1))
        #expect(state.unbatch(issue, account: "preview"))
        let data = try JSONEncoder().encode(state.annotations)
        state.annotations = try JSONDecoder().decode([String: Annotation].self, from: data)
        await state.refreshBatch()?.value
        #expect(state.rolloutRows?.isEmpty == true)
    }

    @Test(arguments: [true, false])
    func newerBoardRefreshSupersedesPendingClosure(refreshBatchBeforeReply: Bool) async throws {
        let state = AppState(previewItems: [])
        state.workflow.rolloutBatching = true
        state.perform(.batchForRollout, on: item(1))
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
        state.perform(.batchForRollout, on: item(3))
        state.perform(.batchForRollout, on: item(4))
        state.perform(.batchForRollout, on: item(5))
        state.pullRequests.removeLast()
        let report = #"{"pullRequests":[{"url":"https://github.com/team/app/pull/9","featureFlags":[]}]}"#
        state.annotations.record(AgentPrompt.buildPulls(report), issue: "team/app#3", account: "preview")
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
        let rows = try #require(state.rolloutRows)
        #expect(rows.map(\.title) == ["Issue 1", "Updated title", "Issue 5"])
        #expect(rows.map(\.verified) == [true, true, false])
        #expect(rows.map(\.flagStatus) == ["Flags not reported", "No flags needed", "Flags not reported"])
        state.pullRequests = []
        await state.refreshBatch { _ in throw URLError(.timedOut) }?.value
        #expect(state.rolloutRows?.map(\.title) == rows.map(\.title))
        #expect(state.verifiedBatch.isEmpty)
        #expect(WebPages.list([], repositories: [], rollout: state.rolloutRows, showingRollout: true).contains("Couldn't verify issue"))
        await state.refreshBatch { _ in .closed }?.value
        #expect(WebPages.list([], repositories: [], rollout: state.rolloutRows, showingRollout: true).contains("No issues batched"))
        #expect(state.annotations["team/app#9"]?.rollouts["preview"]?.flags == [])
    }

    private func cleanupBatches(blocker: String? = nil) -> [CleanupBatch] {
        [CleanupBatch(id: "one", name: "Maps", blocker: nil,
                      verifiedPulls: ["Team/App#2": ["shared", "local", "other"]]),
         CleanupBatch(id: "two", name: "Routes & trails", blocker: blocker,
                      verifiedPulls: ["team/api#5": ["shared"]])]
    }

    @Test func pairedCleanupRequiresCurrentExplicitPreview() async throws {
        let state = AppState(previewItems: [])
        state.workflow.rolloutBatching = true
        #expect(state.cleanupPreview == nil)
        let held = cleanupBatches(blocker: "Stale health check")
        state.cleanup.batches = { _ in held }
        let preview = try #require(state.cleanupPreview)
        #expect(preview.pending.map(\.flag) == ["local", "other"])
        let page = WebPages.list([], repositories: [], rollout: state.rolloutRows, cleanup: preview, showingRollout: true)
        #expect(page.contains("Routes &amp; trails: Stale health check"))
        #expect(page.contains("Clean up flags"))
        let token = try #require(preview.token)
        #expect(page.contains("name=\"preview\" value=\"\(token)\""))
        #expect(state.cleanup.records.isEmpty)
        #expect(state.cleanupFromWeb(["preview": token, "instructions": "more"]) == "/?rollout=1&stale=1")
        let eligible = cleanupBatches()
        state.cleanup.batches = { _ in eligible }
        #expect(state.cleanupFromWeb(["preview": token]) == "/?rollout=1&stale=1")
        let updated = try #require(state.cleanupPreview)
        let shared = updated.pending.filter { $0.flag == "shared" }
        #expect(shared.map(\.repo) == ["team/api", "team/app"])
        #expect(shared.map(\.batches) == [["one", "two"], ["one", "two"]])
        let fields = ["preview": try #require(updated.token)]
        #expect(state.cleanupFromWeb(fields) == "/?rollout=1")
        #expect(state.cleanupFromWeb(fields) == "/?rollout=1&stale=1")
        state.workflow.rolloutBatching = false
        await Task.yield()
        #expect(state.cleanup.records.isEmpty)
    }

    @Test func cleanupRetriesOnlyMissingRepositoriesAfterRestart() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let batches = cleanupBatches()
        let cleanup = RolloutCleanup(file: file)
        cleanup.batches = { _ in batches }
        let token = try #require(cleanup.preview("me")?.token)
        var launched: [String] = []
        let launch: RolloutCleanup.Launch = { draft, current in
            #expect(current())
            let saved = RolloutCleanup(file: file)
            #expect(saved.records["me"]?.last?.branch == draft.branch)
            launched.append(draft.repo)
            return draft.repo
        }
        let first = cleanup.start(account: "me", token: token, enabled: { true },
                                  lookup: { $0.repo == "team/api" ? 8 : nil }, launch: launch,
                                  wait: { _ in throw GitHubError(message: "Agent exited") })
        #expect(cleanup.start(account: "me", token: token, enabled: { true }, lookup: { _ in nil },
                              launch: launch, wait: { _ in }) == nil)
        await first?.value
        #expect(launched == ["team/api", "team/app"])
        let retry = RolloutCleanup(file: file)
        retry.batches = { _ in batches }
        let preview = try #require(retry.preview("me"))
        #expect(preview.rows.compactMap(\.draft?.key) == ["team/api#8"])
        #expect(preview.pending.map(\.flag) == ["local", "other", "shared"])
        #expect(retry.preview("someone-else")?.pending.count == 4)
        let retryToken = try #require(preview.token)
        let oldBranch = try #require(retry.records["me"]?.last?.branch)
        await retry.start(account: "me", token: retryToken, enabled: { true },
                          lookup: { _ in throw GitHubError(message: "Offline") }, launch: launch, wait: { _ in })?.value
        #expect(retry.preview("me")?.notice?.contains("Offline") == true)
        #expect(launched.count == 2)
        await retry.start(account: "me", token: retryToken, enabled: { true },
                          lookup: { $0.branch == oldBranch ? nil : 10 }, launch: launch, wait: { _ in })?.value
        #expect(launched == ["team/api", "team/app", "team/app"])
        #expect(retry.preview("me")?.token == nil)
        let grouped = try #require(retry.records["me"]?.last)
        #expect(grouped.targets.map(\.flag) == ["local", "other", "shared"])
        #expect(grouped.targets.last?.batches == ["one", "two"])
        #expect(grouped.key == "team/app#10")
    }

    @Test func sharedCleanupLinksNewBatchesButRechecksNewSources() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        var launches = 0
        @MainActor func run(_ batches: [CleanupBatch]) async throws {
            let cleanup = RolloutCleanup(file: file)
            cleanup.batches = { _ in batches }
            let token = try #require(cleanup.preview("me")?.token)
            await cleanup.start(account: "me", token: token, enabled: { true },
                                lookup: { _ in launches }, launch: { _, _ in
                                    launches += 1
                                    return "base"
                                }, wait: { _ in })?.value
            #expect(cleanup.preview("me")?.token == nil)
        }
        let first = CleanupBatch(id: "a", name: "Maps", blocker: nil, verifiedPulls: ["team/app#2": ["shared"]])
        let second = CleanupBatch(id: "b", name: "Routes", blocker: nil, verifiedPulls: first.verifiedPulls)
        try await run([first])
        try await run([first, second])
        #expect(launches == 1)
        #expect(RolloutCleanup(file: file).records["me"]?.first?.targets.first?.batches == ["a", "b"])
        let third = CleanupBatch(id: "c", name: "Trails", blocker: nil, verifiedPulls: ["team/app#3": ["shared"]])
        try await run([first, second, third])
        #expect(launches == 2)
        let draft = try #require(RolloutCleanup(file: file).records["me"]?.last)
        #expect(draft.targets.first?.sources == ["team/app#2", "team/app#3"])
        #expect(draft.targets.first?.batches == ["a", "b", "c"])
    }

    @Test func unreachableCleanupRecoversDraftAndKeepsTrackingUntilReconnect() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let base = try remoteRun()
        defer {
            try? FileManager.default.removeItem(at: file)
            for suffix in [".remote", ".pid", ".jsonl"] {
                try? FileManager.default.removeItem(atPath: base + suffix)
            }
        }
        try Data("remote".utf8).write(to: URL(fileURLWithPath: base + ".pid"))
        let batches = cleanupBatches(blocker: "Missing report")
        var launches = 0
        let launch: RolloutCleanup.Launch = { _, _ in
            launches += 1
            return base
        }
        let offline: RolloutCleanup.Wait = { _ in throw GitHubError(message: "Disconnected") }
        let cleanup = RolloutCleanup(file: file)
        cleanup.batches = { _ in batches }
        let token = try #require(cleanup.preview("me")?.token)
        await cleanup.start(account: "me", token: token, enabled: { true },
                            lookup: { _ in nil }, launch: launch, wait: offline)?.value
        let retry = RolloutCleanup(file: file)
        retry.batches = { _ in batches }
        let branch = try #require(retry.records["me"]?.first?.branch)
        for number: Int? in [nil, 7] {
            let token = try #require(retry.preview("me")?.token)
            await retry.start(account: "me", token: token, enabled: { true },
                              lookup: { $0.branch == branch ? number : nil }, launch: launch, wait: offline)?.value
            let saved = try #require(RolloutCleanup(file: file).records["me"]?.first)
            #expect(saved.base == base)
            #expect(saved.number == number)
            #expect(launches == 1)
        }
        let reconnect = try #require(retry.preview("me")?.token)
        await retry.start(account: "me", token: reconnect, enabled: { true },
                          lookup: { _ in nil }, launch: launch, wait: { _ in })?.value
        #expect(retry.records["me"]?.first?.base == nil)
        #expect(retry.records["me"]?.first?.key == "team/app#7")
        #expect(retry.preview("me")?.token == nil)
        #expect(launches == 1)
    }

    @Test func interruptedCleanupRecoversDraftByBranchWithoutLaunching() async throws {
        let cleanup = RolloutCleanup(file: nil)
        let batches = cleanupBatches(blocker: "Missing report")
        cleanup.batches = { _ in batches }
        let token = try #require(cleanup.preview("me")?.token)
        var launches = 0
        let launch: RolloutCleanup.Launch = { draft, _ in
            launches += 1
            let prompt = try AgentPrompt.cleanup(draft)
            #expect(!prompt.contains("shared"))
            #expect(prompt.contains("gh pr create --draft"))
            return "base"
        }
        await cleanup.start(account: "me", token: token, enabled: { true },
                            lookup: { _ in throw URLError(.timedOut) }, launch: launch, wait: { _ in })?.value
        let retry = try #require(cleanup.preview("me")?.token)
        let draft = try #require(cleanup.records["me"]?.first)
        let response = Data("""
        [{"number":7,"head":{"repo":{"full_name":"Team/App"},"ref":"\(draft.branch)"}}]
        """.utf8)
        await cleanup.start(account: "me", token: retry, enabled: { true },
                            lookup: { try GitHubClient.cleanupPullResponse(response, draft: $0) },
                            launch: launch, wait: { _ in })?.value
        #expect(launches == 1)
        #expect(cleanup.records["me"]?.first?.key == "team/app#7")
        #expect(cleanup.preview("me")?.token == nil)
    }

    @Test func reintroducedFlagNeedsFreshCleanup() async throws {
        let cleanup = RolloutCleanup(file: nil)
        func batch(_ source: String) -> CleanupBatch {
            CleanupBatch(id: "one", name: "Maps", blocker: nil, verifiedPulls: [source: ["maps"]],
                         issues: [RolloutIssue(key: "team/app#1", title: "Maps")], rolloutRevision: UUID())
        }
        let original = batch("team/app#2")
        cleanup.batches = { _ in [original] }
        let token = try #require(cleanup.preview("me")?.token)
        await cleanup.start(account: "me", token: token, enabled: { true }, lookup: { _ in 9 },
                            launch: { draft, _ in draft.repo }, wait: { _ in })?.value
        await cleanup.verifyMerges(account: "me") { _ in .merged }?.value
        #expect(cleanup.preview("me")?.closures.first?.needsWaiver == false)

        let current = batch("team/app#10")
        cleanup.batches = { _ in [current] }
        let preview = try #require(cleanup.preview("me"))
        #expect(preview.closures.first?.needsWaiver == true)
        let retry = try #require(preview.token)
        await cleanup.start(account: "me", token: retry, enabled: { true }, lookup: { draft in
            #expect(draft.targets.first?.sources == ["team/app#10"])
            return 11
        }, launch: { draft, _ in draft.repo }, wait: { _ in })?.value
        #expect(cleanup.preview("me")?.rows.first?.draft?.key == "team/app#11")
    }

    @Test func cleanupRequiresVerifiedMergesAcrossRepositories() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        var batches = cleanupBatches()
        for index in batches.indices {
            batches[index].rolloutRevision = UUID()
            batches[index].issues = [RolloutIssue(key: "team/app#\(index + 1)", title: "Maps")]
        }
        let cleanup = RolloutCleanup(file: file)
        cleanup.batches = { _ in batches }
        let initial = try #require(cleanup.preview("me"))
        #expect(initial.closures.first?.outstanding.count == 4)
        let token = try #require(initial.token)
        await cleanup.start(account: "me", token: token, enabled: { true }, lookup: { _ in 9 },
                            launch: { draft, _ in draft.repo }, wait: { _ in })?.value
        var lookups: [String] = []
        await cleanup.verifyMerges(account: "me") { key in
            lookups.append(key)
            return key == "team/app#9" ? .merged : .closedUnmerged
        }?.value
        #expect(lookups.sorted() == ["team/api#9", "team/app#9"])
        let retry = RolloutCleanup(file: file)
        retry.batches = { _ in batches }
        let partial = try #require(retry.preview("me"))
        #expect(partial.closures.map(\.outstanding.count) == [1, 1])
        #expect(partial.closures.first?.outstanding.first?.contains("closed without merging") == true)
        await retry.verifyMerges(account: "me") { key in
            #expect(key == "team/api#9")
            throw URLError(.timedOut)
        }?.value
        #expect(retry.preview("me")?.closures.first?.outstanding.first?.contains("couldn't verify") == true)
        await retry.verifyMerges(account: "me") { _ in .merged }?.value
        #expect(retry.preview("me")?.closures.map(\.needsWaiver) == [false, false])
        #expect(retry.verifyMerges(account: "me") == nil)

        batches[1] = CleanupBatch(id: "two", name: "Routes", blocker: "Failed check",
                                  verifiedPulls: batches[1].verifiedPulls, issues: batches[1].issues,
                                  rolloutRevision: UUID())
        let offers = try #require(retry.preview("me")?.closures)
        #expect(offers.map(\.id) == ["one"])
        #expect(offers.first?.needsWaiver == false)
    }

    @Test func cleanupRejectsInconsistentMergeEvidence() throws {
        let data = Data(#"{"html_url":"https://github.com/team/app/pull/9","number":9,"state":"open","merged":false,"merged_at":null}"#.utf8)
        #expect(try GitHubClient.cleanupStatusResponse(data, key: "team/app#9") == .open)
        #expect(throws: GitHubError.self) { try GitHubClient.cleanupStatusResponse(data, key: "team/api#9") }
        let invalid = Data(#"{"html_url":"https://github.com/team/app/pull/9","number":9,"state":"closed","merged":true,"merged_at":null}"#.utf8)
        #expect(throws: GitHubError.self) { try GitHubClient.cleanupStatusResponse(invalid, key: "team/app#9") }
    }

    @Test func pairedWaiverIsBatchScopedAndCannotOverrideHealth() throws {
        let state = AppState(previewItems: [])
        state.workflow.rolloutBatching = true
        var batches = cleanupBatches(blocker: "Failed check")
        for index in batches.indices {
            batches[index].issues = [RolloutIssue(key: "team/app#\(index + 1)", title: "<Off board>")]
            batches[index].rolloutRevision = UUID()
        }
        state.cleanup.batches = { _ in batches }
        let preview = try #require(state.cleanupPreview)
        #expect(preview.closures.map(\.id) == ["one"])
        let offer = try #require(preview.closures.first)
        #expect(offer.outstanding.contains { $0.contains("Failed check") })
        #expect(state.cleanupFromWeb(["preview": offer.token, "confirm": "close"]).contains("stale"))
        state.rolloutAccount = "other"
        #expect(state.cleanupFromWeb(["preview": offer.token, "confirm": "waive"]).contains("stale"))
        state.rolloutAccount = "preview"
        #expect(state.cleanupFromWeb(["preview": offer.token, "confirm": "waive"]) == "/?rollout=1")
        #expect(state.cleanupFromWeb(["preview": offer.token, "confirm": "waive"]).contains("stale"))
        let waived = try #require(state.cleanupPreview)
        #expect(waived.pending == preview.pending)
        #expect(waived.closures.first?.waived == true)
        let html = WebPages.list([], repositories: [], rollout: [], cleanup: waived, showingRollout: true)
        #expect(html.contains("team/app#1 &lt;Off board&gt;"))
        #expect(html.contains("Close issues"))
        let stale = try #require(waived.closures.first?.token)
        batches[1] = CleanupBatch(id: "two", name: "Routes", blocker: nil, verifiedPulls: batches[1].verifiedPulls,
                                  issues: batches[1].issues, rolloutRevision: UUID())
        #expect(state.cleanupPreview?.closures.map(\.waived) == [true, false])
        batches[0].rolloutRevision = UUID()
        #expect(state.cleanupPreview?.closures.first?.needsWaiver == true)
        #expect(state.cleanupFromWeb(["preview": stale, "confirm": "close"]).contains("stale"))
        batches[0].issues = []
        #expect(state.cleanupPreview?.closures.map(\.id) == ["two"])
    }

    @Test func retryOnlyUnresolvedIssuesAfterRestart() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file.appendingPathExtension("issues")) }
        let targets = [RolloutIssue(key: issue, title: "Maps"), RolloutIssue(key: "team/api#4", title: "Routes")]
        let batch = CleanupBatch(id: "maps", name: "Maps", blocker: nil, verifiedPulls: ["team/app#2": []],
                                 issues: targets, rolloutRevision: UUID())
        let cleanup = RolloutCleanup(file: file)
        cleanup.batches = { _ in [batch] }
        var writes: [String] = []
        var fail = true
        let client: RolloutClosure.Writer = (lookup: { key in .open(key == issue ? "Maps" : "Routes") },
                                            close: { key in
            writes.append(key)
            if fail && key == issue { throw GitHubError(message: "Denied") }
        })
        @MainActor func submit(_ store: RolloutCleanup, token: String, waive: Bool) -> Task<Void, Never>? {
            store.closure.submit(account: "me", token: token, waive: waive, current: { store.preview("me") },
                                 writer: { _ in client })
        }
        let initial = try #require(cleanup.preview("me")?.closures.first)
        #expect(initial.needsWaiver)
        await submit(cleanup, token: initial.token, waive: true)?.value
        let token = try #require(cleanup.preview("me")?.closures.first?.token)
        let task = try #require(submit(cleanup, token: token, waive: false))
        #expect(submit(cleanup, token: token, waive: false) == nil)
        await task.value
        let restart = RolloutCleanup(file: file)
        restart.batches = { _ in [batch] }
        let retry = try #require(restart.preview("me")?.closures.first)
        #expect(retry.issues == [targets[0]])
        #expect(retry.failures[issue] == "Denied")
        #expect(submit(restart, token: token, waive: false) == nil)
        fail = false
        await submit(restart, token: retry.token, waive: false)?.value
        #expect(writes == ["team/api#4", issue, issue])
        #expect(restart.preview("me")?.closures.isEmpty == true)
    }

    @Test func issueClosureReconcilesLostRepliesAndSkipsClosedIssues() async throws {
        let target = RolloutIssue(key: issue, title: "Offline maps")
        var writes = 0
        var closed = false
        for _ in 0..<2 {
            try await target.closeIfOpen(lookup: { key in
                #expect(key == issue)
                return closed ? .closed : .open(target.title)
            }, close: { key in
                #expect(key == issue)
                writes += 1
                closed = true
                throw URLError(.timedOut)
            }, stillEligible: { true })
        }
        #expect(writes == 1)
    }

    @Test func issueClosureRechecksAfterLookup() async throws {
        let target = RolloutIssue(key: issue, title: "Offline maps")
        for renamed in [true, false] {
            var eligible = true
            await #expect(throws: GitHubError.self) {
                try await target.closeIfOpen(lookup: { _ in
                    eligible = renamed
                    return .open(renamed ? "Different title" : target.title)
                }, close: { _ in Issue.record("Stale preview wrote to GitHub") }, stillEligible: { eligible })
            }
        }
    }

    @Test func onlyMatchingIssuesCanConfirmClosure() throws {
        let data = Data(#"{"html_url":"https://github.com/team/app/issues/1","state":"closed"}"#.utf8)
        #expect(try GitHubClient.batchIssueResponse(data, key: issue) == .closed)
        #expect(throws: GitHubError.self) { try GitHubClient.batchIssueResponse(data, key: "team/api#1") }
        let partial = Data(#"{"html_url":"https://github.com/team/app/issues/1"}"#.utf8)
        #expect(throws: GitHubError.self) { try GitHubClient.batchIssueResponse(partial, key: issue) }
    }
}
