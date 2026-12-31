import Foundation
import Testing
@testable import PullListCore

func blockedRun(_ pr: WorkItem, kind: AgentKind) -> AgentRun {
    AgentRun(phase: .done, kind: kind, repo: pr.repo, headRef: "feature", baseRef: "main",
             headOid: pr.headOid, prompt: "", startedAt: .now, updatedAt: .now,
             issues: [AgentIssue(id: 0, title: "Waiting for API", description: "Merge the API PR first.", status: .blocked)],
             workAtStart: FixWork(pr))
}

@MainActor
struct BlockedFindingTests {
    func pull(_ checks: CheckState = .failure, head: String = "abc", number: Int = 1, repo: String = "sample/app") -> WorkItem {
        WorkItem(id: "\(number)", kind: .pullRequest, number: number, title: "Example", repo: repo,
                 url: "https://example.org/1", isDraft: true, updatedAt: .now, checks: checks,
                 review: .none, copilot: .absent, lastFeedbackAt: nil, mergeable: nil, lanes: [:],
                 queueState: nil, queuePosition: nil, headOid: head, checksDeferred: false,
                 headCommittedAt: nil, copilotReviewedAt: nil, relations: [], baseRef: "main",
                 headRef: "feature", isCrossRepository: false, humanFeedback: ["first"], reviewFeedback: ["first"])
    }

    private func failingPR(_ number: Int = 1, job: String = "job1", head: String = "abc", repo: String = "sample/app") -> WorkItem {
        var pr = pull(head: head, number: number, repo: repo)
        pr.humanFeedback = []
        pr.baseOid = "base1"
        pr.failingChecks = ["compile"]
        pr.checkIDs = ["compile": job]
        pr.requiredChecks = []
        pr.rerunTargets = [RerunTarget(kind: .workflowRun, id: 1)]
        return pr
    }

    @Test(arguments: [AgentKind.autofix, .fixhelp])
    func advisorySurvivesRefreshWithoutOverridingGitHubOrHidingFeedback(_ kind: AgentKind) async throws {
        let pr = failingPR()
        let state = AppState(previewItems: [pr])
        #expect(state.step(for: pr)?.action == .rerunChecks)
        var run = blockedRun(pr, kind: kind)
        run.phase = .running
        state.agentRuns[pr.key] = run
        await state.finish(key: pr.key, run: run, content: """
        {"issues":[],"ci":[{"check":"compile","cause":"base","evidence":"Only base1 built <bad>","signature":"compiler E14"}]}
        """)
        let saved = try JSONEncoder().encode(state.pullRequests)
        let restored = AppState(previewItems: try JSONDecoder().decode([WorkItem].self, from: saved))
        await restored.refresh { .init(account: "preview", items: [pr], details: [:], warnings: []) }
        let advisory = try #require(restored.pullRequests.first)
        #expect(advisory.checks == .failure && !advisory.canRerunChecks)
        #expect(restored.step(for: .checks, of: advisory) == nil)
        #expect(restored.step(for: advisory)?.id == "draft")
        #expect(restored.webRow(advisory).lanes.contains("Base CI · advisory"))
        let detail = WebPages.detail(try #require(state.webItem(key: pr.key, pane: .agent)))
        #expect(detail.contains("Only base1 built &lt;bad&gt;"))
        var required = pr
        required.requiredChecks = ["compile"]
        await restored.refresh { .init(account: "preview", items: [required], details: [:], warnings: []) }
        var waiting = try #require(restored.pullRequests.first)
        #expect(restored.step(for: waiting)?.id == "ci-external")
        #expect(restored.step(for: waiting)?.auto == false)
        #expect(waiting.ciNotice == "Base CI · required")
        waiting.requiredChecks = nil
        #expect(waiting.ciNotice == "Base CI · requirements unknown")
        waiting.humanFeedback = ["new"]
        #expect(restored.step(for: waiting)?.id == "human-threads")
        restored.clearAgentRun(waiting)
        #expect(restored.pullRequests.first?.canRerunChecks == true)
    }

    @Test func newEvidenceReopensOnlyTheChangedFailures() throws {
        var pr = failingPR()
        pr.checkIDs?["lint"] = "job2"
        pr.failingChecks?.insert("lint")
        let revision = try #require(pr.ciRevision)
        let findings = AgentPrompt.parseCI("""
        {"issues":[],"ci":[{"check":"compile","cause":"inherited","evidence":"Same E14 on both commits"},
         {"check":"lint","cause":"regression","evidence":"New file fails"},
         {"check":"other","cause":"external","evidence":"Outage"}]}
        """)
        pr.applyCI(findings, from: revision)
        let state = AppState(previewItems: [pr])
        #expect(pr.ciFindings?.count == 2)
        #expect(state.step(for: pr)?.action == .autofix)
        let prompt = AgentPrompt.render(for: pr, kind: .autofix, failureLogs: ["compile":"obsolete", "lint":"new violation"])
        #expect(!prompt.contains("obsolete") && prompt.contains("new violation"))
        let original = try #require(state.step(for: pr))
        var retry = failingPR(job: "retry")
        retry.checkIDs?["lint"] = "job2"
        retry.failingChecks?.insert("lint")
        let refreshed = try #require(state.retainingCI(on: [retry]).first)
        #expect(refreshed.ciFindings?["compile"] == nil && refreshed.ciFindings?["lint"]?.cause == .regression)
        #expect(original.autoStamp(for: refreshed) != original.autoStamp(for: pr))
        var rebased = failingPR()
        rebased.baseOid = "base2"
        for changed in [rebased, failingPR(head: "new"), failingPR(job: "retry")] {
            var late = changed
            late.applyCI(findings, from: revision)
            #expect(late.ciFindings == nil)
        }
    }

    @Test func sharedFailuresRequireMatchingEvidenceNotJustMatchingNames() throws {
        var first = failingPR()
        let entry = CIFinding(cause: .external, evidence: "Provider confirms incident 44", signature: "incident-44")
        first.ciFindings = ["compile": entry]
        let state = AppState(previewItems: [first])
        var other = failingPR(2, job: "job2", head: "def")
        let sameJob = failingPR(3)
        let otherRepo = failingPR(4, repo: "team/other")
        let refreshed = state.retainingCI(on: [other, sameJob, otherRepo])
        #expect(refreshed.map(\.onlyUnrelatedFailures) == [false, true, false])
        #expect(state.relatedCI(for: other).count == 1 && state.relatedCI(for: otherRepo).isEmpty)
        var run = blockedRun(first, kind: .autofix)
        run.phase = .running
        state.agentRuns[first.key] = run
        #expect(state.investigatingSameCI(as: sameJob))
        #expect(!state.investigatingSameCI(as: other))
        other.ciFindings = ["compile": entry]
        state.pullRequests = [first, other]
        #expect(state.ciSummary(for: first)?.contains("2 PRs") == true)
        #expect(state.ciSummary(for: other)?.contains("also #1") == true)
        other.ciFindings?["compile"] = CIFinding(cause: .external, evidence: "Different incident", signature: "incident-99")
        #expect(state.ciSummary(for: other) == other.ciNotice)
    }

    @Test func ambiguousAndUnprovenResultsCannotSilenceFailures() throws {
        var pr = failingPR()
        let findings = AgentPrompt.parseCI("""
        {"issues":[],"ci":[{"check":"compile","cause":"base","evidence":" "},
        {"check":"lint","cause":"external","evidence":"Offline"},{"check":"lint","cause":"regression","evidence":"Bug"},
        {"check":"test","cause":"typo","evidence":"Unknown"}]}
        """)
        #expect(findings.isEmpty)
        pr.applyCI(AgentPrompt.parseCI(#"{"issues":[],"ci":[{"check":"compile","cause":"unknown","evidence":"Cannot access logs"}]}"#), from: pr.ciRevision)
        let state = AppState(previewItems: [pr])
        let step = try #require(state.step(for: pr))
        #expect(step.id == "ci-unknown" && step.engage && !step.auto)
        #expect(pr.checksToInvestigate == ["compile"])
    }

    @Test(arguments: [AgentKind.autofix, .fixhelp])
    func savedBlockerOpensResultsWithoutRunning(_ kind: AgentKind) async throws {
        let pr = pull()
        let state = AppState(previewItems: [pr])
        var run = blockedRun(pr, kind: kind)
        run.phase = .running
        run.issues = nil
        state.agentRuns[pr.key] = run
        await state.finish(key: pr.key, run: run, content: """
        {"issues":[{"title":"Dependency","description":"Wait for the API.","status":"blocked"}],"resolve":["unrelated"]}
        """)
        let restored = AppState(previewItems: [pr])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        AgentStore(directory: directory).save(state.agentRuns)
        restored.agentRuns = AgentStore(directory: directory).load()
        let saved = try #require(restored.agentRuns[pr.key])
        #expect(saved.resolveNote != nil)
        #expect(saved.openIssues.isEmpty && saved.unacknowledged.isEmpty)
        #expect(restored.step(for: pr)?.auto == false)
        #expect(restored.attention(for: pr) == nil)
        let pill = try #require(restored.pill(for: pr))
        #expect(pill.text == "\(kind.label.capitalized): blocked")
        #expect(pill.tint == .gray && pill.perform == nil)
        let sheet = try #require(pill.opens)
        restored.present(sheet, for: pr)
        #expect(restored.sheet?.kind == .agent)
        let list = WebPages.list(restored.webRows(), repositories: restored.boardRepositories, autoOnAllowed: false)
        #expect(list.contains("&amp;pane=agent"))
        let detail = WebPages.detail(try #require(restored.webItem(key: pr.key, pane: sheet)))
        #expect(detail.contains("Wait for the API."))
        #expect(!detail.contains("approve:0") && !detail.contains("d_0"))
        #expect(restored.agentRuns[pr.key] == saved)

        let issues = try #require(saved.issues)
        let retry = AgentPrompt.render(for: pr, kind: kind, blockers: issues)
        #expect(retry.contains("Wait for the API."))
        #expect(retry.contains(AgentPrompt.fixhelpReview) == (kind == .fixhelp))
        #expect(!retry.contains(AgentPrompt.fixhelpApply))
        let next = AgentPrompt.render(for: pr, kind: kind, lastRound: AgentPrompt.autofixState(issues))
        #expect(next.contains("Wait for the API.") && next.contains("Reassess"))
        #expect(next.contains(AgentPrompt.fixhelpApply) == (kind == .fixhelp))
        restored.clearAgentRun(pr)
        #expect(restored.step(for: pr)?.auto == true)
    }

    @Test(arguments: [AgentKind.autofix, .fixhelp])
    func ownPushKeepsBlockerButIndependentChangesResumeWork(_ kind: AgentKind) async throws {
        let original = pull()
        let pushed = String(repeating: "a", count: 40)
        let independent = pull(head: String(repeating: "b", count: 40))
        let state = AppState(previewItems: [independent])
        var run = blockedRun(original, kind: kind)
        run.phase = .running
        state.agentRuns[original.key] = run
        await state.finish(key: original.key, run: run, content: """
        {"issues":[{"title":"Typo","status":"complete"},{"title":"Waiting","status":"blocked"}],"pushedHead":"\(pushed)"}
        """)
        let saved = try #require(state.agentRuns[original.key])
        #expect(saved.blocked(on: original))
        #expect(saved.blocked(on: pull(head: pushed)))
        #expect(!saved.blocked(on: independent))
        var reply = pull(head: pushed)
        reply.reviewFeedback = ["first", "reply"]
        #expect(!saved.blocked(on: reply))
        #expect(!saved.blocked(on: pull(.success, head: pushed)))
    }

    @Test func changesSinceLaunchResumeProgression() async throws {
        let pr = pull()
        var changed = pull()
        changed.reviewFeedback = ["reply"]
        let state = AppState(previewItems: [changed])
        var run = blockedRun(pr, kind: .autofix)
        run.phase = .running
        state.agentRuns[pr.key] = run
        await state.finish(key: pr.key, run: run, content: #"{"issues":[{"title":"Waiting","status":"blocked"}]}"#)
        #expect(state.step(for: changed)?.auto == true)
        #expect(state.step(for: pull())?.id == "agent-blocked")
        #expect(state.step(for: pull(.pending))?.id == "agent-blocked")
        #expect(state.step(for: pull(.success))?.id == "human-threads")
        #expect(state.step(for: pull(head: "def"))?.auto == true)
        var otherFailure = pull()
        otherFailure.failingChecks = ["lint"]
        #expect(state.step(for: otherFailure)?.auto == true)
        var capped = state.progressInput(for: changed)
        capped.autofixCapped = true
        #expect(Progression.current(capped)?.auto == false)
        #expect(Progression.current(capped)?.action == .autofix)
    }

    @Test func decisionsTakePrecedenceAndParkingIsIndependent() {
        let pr = pull()
        let state = AppState(previewItems: [pr])
        var run = blockedRun(pr, kind: .autofix)
        run.needsApproval = true
        run.issues?.append(AgentIssue(id: 1, title: "Fix", description: "", status: .complete))
        run.issues?.append(AgentIssue(id: 2, title: "Idea", description: "", status: .proposal))
        run.issues?.append(AgentIssue(id: 3, title: "Question", description: "", status: .humanInput))
        state.agentRuns[pr.key] = run
        #expect(state.pill(for: pr)?.text == "autofix: 3 for you")
        run.issues?.removeLast(2)
        state.agentRuns[pr.key] = run
        #expect(state.pill(for: pr)?.text == "autofix: 1 for you")
        run.approvedIssues = [1]
        state.agentRuns[pr.key] = run
        #expect(state.pill(for: pr)?.text == "Autofix: blocked")
        #expect(state.annotation(for: pr).priority != .blocked)
        state.annotations[pr.key, default: Annotation()].workingElsewhere = true
        #expect(state.step(for: pr)?.id == "working-elsewhere")
        state.annotations[pr.key]?.priority = .blocked
        #expect(state.pill(for: pr)?.text == "blocked")
        state.clearAgentRun(pr)
        #expect(state.step(for: pr)?.id == "blocked")
    }
}
