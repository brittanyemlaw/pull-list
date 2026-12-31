import Foundation
import Testing
@testable import PullListCore

@MainActor
struct FocusTests {
    private func item(_ number: Int, repo: String = "team/api", parent: String? = nil, issue: Bool = true, title: String? = nil) -> WorkItem {
        WorkItem(id: String(number), kind: issue ? .issue : .pullRequest, number: number, title: title ?? "Task \(number)",
                 repo: repo, url: "https://example.org/\(number)", isDraft: !issue, updatedAt: Date(timeIntervalSince1970: 100),
                 checks: .none, review: .none, copilot: .absent, lastFeedbackAt: nil, mergeable: nil, lanes: [:],
                 queueState: nil, queuePosition: nil, headOid: nil, checksDeferred: false, headCommittedAt: nil,
                 copilotReviewedAt: nil, relations: [.assigned], parentID: parent, baseRef: "main")
    }

    @Test func requiresCLIWithEmptyToolListSupport() throws {
        try CLIRunner.requireToolFreeCLI(Data("GitHub Copilot CLI 1.0.115.\nRun 'copilot update' to check for updates.".utf8), on: "this Mac")
        try CLIRunner.requireToolFreeCLI(Data("1.1.0".utf8), on: "dev")
        for output in ["GitHub Copilot CLI 1.0.99.", "1.0.114", "1.0.115-rc.1", "unknown", ""] {
            #expect(throws: CLIRunner.Failure.self) {
                try CLIRunner.requireToolFreeCLI(Data(output.utf8), on: "dev")
            }
        }
    }

    @Test func oversizedBoardReachesCLIThroughStdin() throws {
        let title = String(repeating: "Long issue title ", count: 15)
        let state = AppState(previewItems: (1...800).map { item($0, title: title) })
        let scope = try #require(RepositoryScope(rawValue: "team"))
        let prompt = try FocusRequest(state: state, scope: scope).prompt()
        #expect(prompt.utf8.count > 262_144)
        let input = try CLIRunner.PromptInput(prompt, toolFree: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/cat")
        process.arguments = input.arguments
        process.standardInput = try #require(input.stdin)
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let received = try output.fileHandleForReading.readToEnd()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        #expect(received == Data(prompt.utf8))
    }

    @Test func scopedSnapshotAndUnhighlightedChoice() async throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let scope = try #require(RepositoryScope(rawValue: "TEAM"))
        let outside = item(1, repo: "other/private")
        let issue = item(2, parent: outside.id)
        let pull = item(3, parent: issue.id, issue: false)
        let state = AppState(previewItems: [pull, issue, outside])
        state.annotations[issue.key] = Annotation()
        state.annotations[issue.key]?.autofixNotes = "private note"
        state.chats[issue.key] = ChatThread(messages: [.init(role: .me, text: "private question", date: Date())])
        func snapshot() -> FocusRequest { FocusRequest(state: state, scope: scope, defaults: defaults) }
        let request = snapshot()
        let prompt = try request.prompt()
        #expect(!prompt.contains("other/private"))
        #expect(!prompt.contains("Task 1"))
        #expect(!prompt.contains("private note"))
        #expect(!prompt.contains("private question"))
        #expect(request.items.map(\.key) == [issue.key, pull.key])
        #expect(request.items.first?.parent == nil)
        #expect(request.items.last?.parent == issue.key)
        #expect(request.items.first?.highlighted == false)
        #expect(request.items.first?.steps == ["unplanned:manual:plan"])
        #expect(request.items.last?.highlighted == true)
        #expect(throws: CLIRunner.Failure.self) { try request.choice(outside.key) }
        state.focus.update(request) { _ in issue.key }
        await state.focus.task?.value
        #expect(state.focus.key == issue.key)
        state.pullRequests.reverse()
        state.annotations[outside.key] = Annotation(priority: .blocked)
        state.focus.update(snapshot()) { _ in Issue.record("Duplicate request"); return "NONE" }
        await state.focus.task?.value
        #expect(state.focus.key == issue.key)
        let html = WebPages.list(state.webRows(), repositories: state.boardRepositories)
        #expect(html.contains("class=\"focus\""))
        #expect(html.contains("class=\"you\""))
        state.annotations[issue.key]?.priority = .blocked
        #expect(snapshot() != request)
        state.focus.update(nil) { _ in Issue.record("Disabled"); return "NONE" }
        #expect(state.focus.key == nil)
    }

    @Test func unreadOnlyExcludesOrangeWithoutChangingFocusCandidates() throws {
        let pull = item(1, issue: false)
        let state = AppState(previewItems: [pull, item(2)])
        let scope = try #require(RepositoryScope(rawValue: "*"))
        let request = FocusRequest(state: state, scope: scope)
        state.setUnreadOnly(true, in: nil)
        #expect(state.boardRows().map(\.id) == [pull.id])
        state.focus.key = pull.key
        #expect(state.attention(for: pull) != nil)
        #expect(!state.webRow(pull).needsYou)
        #expect(state.webRow(pull).focused)
        #expect(state.boardRows().isEmpty)
        #expect(state.webRows().isEmpty)
        #expect(FocusRequest(state: state, scope: scope) == request)
        state.focus.key = nil
        #expect(state.webRows().map(\.id) == [pull.id])
    }

    @Test func focusFollowsRepositoryVisibility() throws {
        let parent = item(1, repo: "Team/Web")
        let child = item(2, parent: parent.id)
        let state = AppState(previewItems: [parent, child])
        let scope = try #require(RepositoryScope(rawValue: "*"))
        func snapshot() -> FocusRequest { FocusRequest(state: state, scope: scope) }
        let original = snapshot()

        state.setRepository("team/web", visible: false)
        let filtered = snapshot()
        #expect(filtered.items.map(\.key) == [child.key])
        #expect(filtered.items.first?.parent == nil)
        #expect(throws: CLIRunner.Failure.self) { try filtered.choice(parent.key) }

        state.setRepository(child.repo, visible: false)
        #expect(snapshot().items.isEmpty)
        state.showAllRepositories()
        #expect(snapshot() == original)
    }

    @Test func pendingActionsMatchTheirPullRequests() throws {
        let review = item(1, issue: false)
        let rerun = item(2, issue: false)
        let state = AppState(previewItems: [review, rerun])
        let scope = try #require(RepositoryScope(rawValue: "*"))
        state.requestingCopilot.insert(review.id)
        state.rerunningChecks.insert(rerun.id)

        let request = FocusRequest(state: state, scope: scope)
        #expect(request.items.first { $0.key == review.key }?.pending == ["requesting review"])
        #expect(request.items.first { $0.key == rerun.key }?.pending == ["rerunning checks"])
    }

    @Test func waitingWorkAndFailureRecovery() async throws {
        let issue = item(1)
        let state = AppState(previewItems: [issue])
        state.annotations[issue.key] = Annotation()
        state.annotations[issue.key]?.workingElsewhere = true
        let scope = try #require(RepositoryScope(rawValue: "*"))
        let request = FocusRequest(state: state, scope: scope)
        #expect(request.items.first?.steps.first == "working-elsewhere:waiting")
        let focus = state.focus
        focus.update(request) { _ in "Maybe \(issue.key)" }
        await focus.task?.value
        #expect(focus.error != nil)
        focus.update(request) { _ in Issue.record("Retried without permission"); return issue.key }
        await focus.task?.value
        #expect(focus.error != nil)
        focus.update(request, retry: true) { _ in "NONE\n" }
        await focus.task?.value
        #expect(focus.key == nil)
        #expect(focus.error == nil)
    }

    @Test func losingPoolDuringRequestDiscardsLateAnswer() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("codespace", forKey: AgentDispatch.environmentKey(.focus))
        let scope = try #require(RepositoryScope(rawValue: "team"))
        let pool = CodespacePool(id: UUID(), enabled: true, scope: scope, source: .repository("team/dev"),
                                 tests: false, agents: true, reservation: .automatic)
        let issue = item(1)
        let state = AppState(previewItems: [issue], previewDefaults: defaults)
        let pools = state.codespaces
        pools.save([pool])
        let focus = state.focus
        let request = FocusRequest(state: state, scope: scope, defaults: defaults)
        #expect(request.pool == pool)
        var runs = 0
        focus.update(request) { _ in
            runs += 1
            pools.save([])
            let changed = FocusRequest(state: state, scope: scope, defaults: defaults)
            #expect(changed.pool == nil)
            focus.update(changed) { _ in
                runs += 1
                #expect(focus.key == nil)
                return "NONE"
            }
            return issue.key
        }
        await focus.task?.value
        await focus.task?.value
        #expect(runs == 2)
        #expect(focus.key == nil)
    }

    @Test func focusInsideNestedBlockedGroup() throws {
        let parent = item(1)
        let child = item(2, parent: parent.id)
        let other = item(3, parent: parent.id)
        let state = AppState(previewItems: [parent, child, other])
        state.annotations[child.key] = Annotation(priority: .blocked)
        state.annotations[other.key] = Annotation(priority: .blocked)
        state.focus.key = child.key
        let rows = state.boardRows()
        #expect(BoardRow.ancestors(of: child.id, in: rows) == [parent.id, "blocked:1"])
        let html = WebPages.list(state.webRows(), repositories: state.boardRepositories)
        #expect(html.components(separatedBy: "contains Copilot Focus").count == 3)
    }
}
