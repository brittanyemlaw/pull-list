import Foundation
import Testing
@testable import PullListCore

@MainActor @Test func repositorySelectionSurvivesRefreshAndRelaunchUntilSignOut() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let pr = item(1, "Map", .success, .none)
    let issue = item(2, "Trail", .none, .none, issue: true, repo: "Sample/Atlas")
    let other = item(3, "Route", .none, .none, repo: "z/route")
    let state = AppState(previewItems: [pr, issue], previewDefaults: defaults)
    #expect(state.boardRows().count == 2)
    state.setRepository("SAMPLE/atlas", visible: false)
    #expect(state.webRows().isEmpty)
    state.pullRequests = [other]
    #expect(state.boardRows().map(\.id) == ["3"])
    state.pullRequests = [other, issue, pr]
    #expect(state.boardRepositories.map(\.name) == ["Sample/Atlas", "z/route"])
    #expect(state.boardRows().map(\.id) == ["3"])

    let relaunched = AppState(previewItems: state.pullRequests, previewDefaults: defaults)
    #expect(relaunched.webRows().map(\.id) == ["3"])
    relaunched.signedIn = false
    let nextAccount = AppState(previewItems: [pr, issue], previewDefaults: defaults)
    #expect(nextAccount.boardRows().count == 2)
}

@MainActor @Test func repositoryFilterPrecedesGroupingCollapseAndSearch() {
    let parent = item(1, "Parent", .none, .none, issue: true)
    let child = item(2, "Trail", .none, .none, issue: true, parent: "1", repo: "a/routes")
    let pr = item(3, "Map", .success, .none, parent: "1")
    let state = AppState(previewItems: [parent, child, pr])
    state.setRepository(child.repo, visible: false)
    #expect(state.boardRows(search: "Trail").isEmpty)
    guard case .item(_, 1) = state.webRows().first?.content else {
        Issue.record("Only the visible PR should count under Parent")
        return
    }
    state.showAllRepositories()
    state.setRepository(parent.repo, visible: false)
    let rows = state.boardRows(collapsed: ["1"], search: "Trail")
    #expect(rows.map(\.id) == ["2"])
    #expect(rows.first?.depth == 0)
    #expect(state.webRows().first?.depth == 0)
    state.showAllRepositories()
    #expect(state.boardRows(collapsed: ["1"]).map(\.id) == ["1"])
    #expect(state.boardRows(collapsed: ["1"], search: "Trail").map(\.id) == ["1", "2"])
}

@MainActor @Test func staleWebChoicesOnlyChangeTheNamedRepository() {
    let pr = item(1, "Map", .success, .none)
    let other = item(2, "Trail", .none, .none, repo: "a/routes")
    let state = AppState(previewItems: [pr, other])
    state.setRepository(other.repo, visible: false)
    let hide = WebPages.form("repo=sample%2Fatlas&visible=0")
    #expect(state.filterFromWeb(hide))
    #expect(state.filterFromWeb(hide))
    #expect(state.boardRows().isEmpty)
    let html = WebPages.list(state.webRows(), repositories: state.boardRepositories)
    #expect(html.contains("All repositories hidden"))
    #expect(html.contains("Show All"))
    #expect(html.contains("value=\"a/routes\""))
    #expect(!html.contains("Trail"))
    #expect(!state.filterFromWeb(["repo": pr.repo, "visible": "yes"]))
    #expect(!state.filterFromWeb(["repo": pr.repo]))
    #expect(!state.filterFromWeb(["show": "all", "repo": pr.repo]))
    #expect(state.boardRows().isEmpty)
    #expect(state.filterFromWeb(["repo": pr.repo, "visible": "1"]))
    #expect(state.boardRows().map(\.id) == ["1"])
    state.pullRequests = [other]
    #expect(!state.filterFromWeb(hide))
    #expect(state.filterFromWeb(["show": "all"]))
    state.pullRequests = [pr, other]
    #expect(state.webRows().count == 2)
}

@MainActor @Test func filteredMovePreservesHiddenSlotsAndAutoEligibility() {
    let first = item(1, "Map", .success, .none)
    var hidden = item(2, "Trail", .failure, .none, repo: "a/routes")
    hidden.rerunTargets = [RerunTarget(kind: .workflowRun, id: 42)]
    let last = item(3, "Route", .success, .none)
    let state = AppState(previewItems: [first, hidden, last])
    state.annotations[hidden.key] = Annotation(order: 1)
    state.annotations[first.key] = Annotation(order: 0)
    state.setRepository(hidden.repo, visible: false)
    #expect(state.pullRequests == [first, hidden, last])
    #expect(state.step(for: hidden)?.auto == true)
    #expect(state.step(for: hidden)?.action == .rerunChecks)
    var ordered = state.sorted
    BoardRow.move(&ordered, visible: state.boardRows(), from: IndexSet(integer: 0), to: 2)
    #expect(ordered == [last, hidden, first])
    state.showAllRepositories()
    #expect(state.boardRows().map(\.id) == ["1", "2", "3"])
}
