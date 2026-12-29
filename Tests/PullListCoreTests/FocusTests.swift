import Foundation
import Testing
@testable import PullListCore

@MainActor
struct FocusTests {
    private func item(_ number: Int, repo: String = "team/api", parent: String? = nil, issue: Bool = true, title: String? = nil,
                      updated: TimeInterval = 100, feedback: Date? = nil) -> WorkItem {
        WorkItem(id: String(number), kind: issue ? .issue : .pullRequest, number: number, title: title ?? "Task \(number)",
                 repo: repo, url: "https://example.org/\(number)", isDraft: !issue, updatedAt: Date(timeIntervalSince1970: updated),
                 checks: .none, review: .none, copilot: .absent, lastFeedbackAt: feedback, mergeable: nil, lanes: [:],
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
        #expect(throws: CLIRunner.Failure.self) { try request.choices(outside.key) }
        state.focus.update(request) { _ in issue.key }
        await state.focus.task?.value
        #expect(state.focus.key == issue.key)
        state.pullRequests.reverse()
        state.annotations[outside.key] = Annotation(priority: .high)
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
        #expect(throws: CLIRunner.Failure.self) { try filtered.choices(parent.key) }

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

    @Test func validatesTheWholeRanking() throws {
        let items = (1...6).map { item($0) }
        let state = AppState(previewItems: items)
        let request = FocusRequest(state: state, scope: try #require(RepositoryScope(rawValue: "*")))
        let keys = items.map(\.key)
        let valid = keys.prefix(5).reversed()
        #expect(try request.choices(valid.joined(separator: "\n")) == Array(valid))
        for invalid in ["", keys.joined(separator: "\n"), "\(keys[0])\n\(keys[0])",
                        "\(keys[0])\nNONE", "\(keys[0])\nother/private#1", "1. \(keys[0])"] {
            #expect(throws: CLIRunner.Failure.self) { try request.choices(invalid) }
        }
    }

    @Test(arguments: [true, false])
    func localProgressAndRefill(keep: Bool) async throws {
        let items = (1...5).map { item($0) }
        let keys = items.map(\.key)
        let state = AppState(previewItems: items)
        let focus = state.focus
        let scope = try #require(RepositoryScope(rawValue: "*"))
        func snapshot() -> FocusRequest { FocusRequest(state: state, scope: scope) }
        focus.update(snapshot()) { _ in keys.prefix(4).joined(separator: "\n") }
        await focus.task?.value
        state.pullRequests[0] = item(1, updated: 200)
        state.annotations[keys[2]] = Annotation(priority: .blocked)
        focus.update(snapshot()) { _ in Issue.record("Routine change"); return "NONE" }
        #expect(focus.queue == [keys[0], keys[1], keys[3]])
        state.annotations[keys[0]] = Annotation()
        state.annotations[keys[0]]?.workingElsewhere = true
        focus.update(snapshot()) { _ in Issue.record("Still two left"); return "NONE" }
        await focus.task?.value
        #expect(focus.key == keys[1])
        state.pullRequests.removeAll { $0.key == keys[1] }
        var runs = 0
        focus.update(snapshot()) { request in
            runs += 1
            #expect(request.queue == [keys[3]])
            #expect(focus.key == keys[3])
            return keep ? keys[3] : keys[4]
        }
        await focus.task?.value
        focus.update(snapshot()) { _ in Issue.record("Repeated short list"); return "NONE" }
        await focus.task?.value
        #expect(runs == 1)
        #expect(focus.key == (keep ? keys[3] : keys[4]))
    }

    @Test(arguments: [true, false])
    func newWorkCanInterrupt(keep: Bool) async throws {
        let state = AppState(previewItems: [item(1), item(2)])
        let scope = try #require(RepositoryScope(rawValue: "*"))
        func snapshot() -> FocusRequest { FocusRequest(state: state, scope: scope) }
        let focus = state.focus
        let keys = state.pullRequests.map(\.key)
        focus.update(snapshot()) { _ in keys.joined(separator: "\n") }
        await focus.task?.value
        let new = item(3)
        state.pullRequests.append(new)
        state.annotations[keys[1]] = Annotation(priority: .high)
        focus.update(snapshot()) { request in
            #expect(request.queue == keys)
            #expect(focus.key == keys[0])
            return keep ? keys[0] : new.key
        }
        await focus.task?.value
        #expect(focus.key == (keep ? keys[0] : new.key))
        state.pullRequests[1] = item(2, feedback: .now)
        focus.update(snapshot()) { _ in "invalid" }
        await focus.task?.value
        #expect(focus.error != nil)
        #expect(!focus.complete)
        #expect(focus.key == (keep ? keys[0] : new.key))
        focus.update(snapshot(), retry: true) { _ in "NONE" }
        await focus.task?.value
        #expect(focus.complete)
        #expect(focus.key == nil)
        #expect(focus.error == nil)
    }

    @Test func completionWaitsForSyncAndReopensForActionableWork() async throws {
        let state = AppState(previewItems: [])
        let scope = try #require(RepositoryScope(rawValue: "*"))
        func snapshot() -> FocusRequest { FocusRequest(state: state, scope: scope) }
        let focus = state.focus
        #expect(!focus.complete)
        focus.update(snapshot()) { _ in Issue.record("Empty board"); return "NONE" }
        #expect(focus.complete)
        #expect(WebPages.list([], repositories: [], focusComplete: focus.complete).contains("Focus complete"))
        let issue = item(1)
        state.pullRequests = [issue]
        state.annotations[issue.key] = Annotation(priority: .blocked)
        focus.update(snapshot()) { _ in "NONE" }
        #expect(!focus.complete)
        await focus.task?.value
        #expect(focus.complete)
        state.pullRequests = [item(1, updated: 200)]
        focus.update(snapshot()) { _ in Issue.record("Timestamp only"); return "NONE" }
        await focus.task?.value
        state.annotations[issue.key]?.priority = .normal
        focus.update(snapshot()) { _ in issue.key }
        await focus.task?.value
        #expect(!focus.complete)
        #expect(focus.key == issue.key)
        focus.update(nil) { _ in Issue.record("Disabled"); return "NONE" }
        #expect(!focus.complete)
        #expect(focus.key == nil)
    }

    @Test(arguments: [true, false])
    func progressDuringRankingRefillsOnce(staleAnswer: Bool) async throws {
        let state = AppState(previewItems: [item(1), item(2), item(3)])
        let focus = state.focus
        let scope = try #require(RepositoryScope(rawValue: "*"))
        func snapshot() -> FocusRequest { FocusRequest(state: state, scope: scope) }
        let keys = state.pullRequests.map(\.key)
        focus.update(snapshot()) { _ in keys.prefix(2).joined(separator: "\n") }
        await focus.task?.value
        if staleAnswer {
            state.pullRequests.removeFirst()
        } else {
            state.pullRequests.append(item(4))
        }
        var runs = 0
        focus.update(snapshot()) { request in
            runs += 1
            if runs > 1 {
                #expect(request.queue == [keys[2]])
                return keys[2]
            }
            state.pullRequests.removeFirst()
            focus.update(snapshot()) { _ in Issue.record("Already refilling"); return "NONE" }
            #expect(focus.key == (staleAnswer ? nil : keys[1]))
            #expect(!focus.complete)
            return staleAnswer ? keys.suffix(2).joined(separator: "\n") : keys[2]
        }
        await focus.task?.value
        let refill = focus.task
        await refill?.value
        #expect(focus.task == refill)
        #expect(runs == 2)
        #expect(focus.queue == [keys[2]])
    }

    @Test func focusInsideNestedBlockedGroup() async throws {
        let parent = item(1)
        let child = item(2, parent: parent.id)
        let other = item(3, parent: parent.id)
        let nested = item(4, parent: child.id)
        let state = AppState(previewItems: [parent, child, other, nested])
        state.annotations[child.key] = Annotation(priority: .blocked)
        state.annotations[other.key] = Annotation(priority: .blocked)
        let scope = try #require(RepositoryScope(rawValue: "*"))
        state.focus.update(FocusRequest(state: state, scope: scope)) { _ in nested.key }
        await state.focus.task?.value
        let rows = state.boardRows()
        #expect(BoardRow.ancestors(of: child.id, in: rows) == [parent.id, "blocked:1"])
        let html = WebPages.list(state.webRows(), repositories: state.boardRepositories)
        #expect(html.components(separatedBy: "contains Copilot Prioritize").count == 4)
    }
}
