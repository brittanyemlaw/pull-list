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
    func pull(_ checks: CheckState = .failure, head: String = "abc") -> WorkItem {
        WorkItem(id: "1", kind: .pullRequest, number: 1, title: "Example", repo: "sample/app",
                 url: "https://example.org/1", isDraft: true, updatedAt: .now, checks: checks,
                 review: .none, copilot: .absent, lastFeedbackAt: nil, mergeable: nil, lanes: [:],
                 queueState: nil, queuePosition: nil, headOid: head, checksDeferred: false,
                 headCommittedAt: nil, copilotReviewedAt: nil, relations: [], baseRef: "main",
                 headRef: "feature", isCrossRepository: false, humanFeedback: ["first"], reviewFeedback: ["first"])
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
