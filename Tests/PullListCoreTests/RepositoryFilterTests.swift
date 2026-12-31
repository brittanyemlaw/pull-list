import Foundation
import Testing
@testable import PullListCore

@MainActor @Test func labelsUseTheLinkedIssueBeforeOtherBoardFilters() {
    var parent = item(1, "Parent", .none, .none, issue: true)
    parent.issueLabels = ["Project"]
    var child = item(2, "Child", .none, .none, issue: true, parent: "1", repo: "a/routes")
    child.issueLabels = ["Other", "BUG"]
    let linked = item(3, "Linked", .success, .changesRequested, parent: "2")
    let free = item(4, "Free", .success, .changesRequested)
    let bare = item(5, "Bare", .none, .none, issue: true, parent: "1")
    var other = item(6, "Another", .none, .none, issue: true)
    other.issueLabels = ["bug"]
    var requested = item(7, "Requested", .success, .reviewRequired, parent: "2")
    requested.copilot = .finished(.approved)
    let state = AppState(previewItems: [parent, child, linked, free, bare, other, requested])
    state.toggleReviewRequested(requested)
    state.updateLabels(in: nil) { $0.names = ["Bug", "project"] }
    #expect(Set(state.boardRows().map(\.id)) == ["1", "2", "3", "6", "7"])
    state.updateLabels(in: nil) { $0.names.remove("project") }
    #expect(state.boardRows(collapsed: ["1"], search: "Linked").map(\.id) == ["2", "3"])
    #expect(state.boardRows(search: "Child").first?.depth == 0)
    state.setRepository(child.repo, visible: false)
    state.setHideRequested(true, in: nil)
    #expect(Set(state.webRows().map(\.id)) == ["3", "6"])
    #expect(state.labelChoices(in: nil).map { $0.lowercased() } == ["bug", "other", "project"])
    state.setUnreadOnly(true, in: nil)
    #expect(state.boardRows().map(\.id) == ["3"])
    state.showAllRepositories()
    state.setUnreadOnly(false, in: nil)
    state.setHideRequested(false, in: nil)
    state.updateLabels(in: nil) { $0.mode = .hide }
    #expect(Set(state.boardRows().map(\.id)) == ["1", "4", "5"])
    state.updateLabels(in: nil) { $0.names.removeAll() }
    #expect(state.boardRows().count == 7)
}

@MainActor @Test func staleWebFormsCanDeselectLabelsAfterACaseChange() {
    var issue = item(1, "Map", .none, .none, issue: true)
    issue.issueLabels = ["bug"]
    let state = AppState(previewItems: [issue])
    #expect(state.setLabel("bug", selected: true, in: nil))

    var other = item(2, "Trail", .none, .none, issue: true, repo: "a/routes")
    other.issueLabels = ["Bug"]
    state.pullRequests = [issue, other]
    #expect(state.labelChoices(in: nil) == ["Bug"])
    #expect(state.filterFromWeb(["label": "bug", "selected": "0"]))
    #expect(state.labelFilter(in: nil).names.isEmpty)
}

@MainActor @Test func labelEditsPersistWithoutReplacingOtherTabSelections() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    var issue = item(1, "Map", .none, .none, issue: true)
    issue.issueLabels = ["A&B", "Map"]
    let mac = AppState(previewItems: [issue], previewDefaults: defaults)
    #expect(mac.setLabel("A&B", selected: true, in: nil))
    #expect(mac.filterFromWeb(["labelMode": "hide"]))
    let tab = try #require(mac.createTab("Copy", copying: nil, includeNew: true))
    #expect(mac.boardRows(in: tab).isEmpty)
    let page = WebPages.list(mac.webRows(in: tab), repositories: mac.repositories(in: tab),
                             boardTabs: mac.boardTabs, tabID: tab, labelFilter: mac.labelFilter(in: tab),
                             labelChoices: mac.labelChoices(in: tab))
    #expect(page.contains("aria-pressed=\"true\">A&amp;B"))
    #expect(page.contains("aria-pressed=\"true\">Hide</button>"))
    #expect(page.contains("No items match these filters"))
    #expect(page.contains("action=\"/repositories?tab=\(tab)\"><input type=\"hidden\" name=\"clearLabels\""))
    #expect(page.components(separatedBy: "<main").last?.contains("Clear labels") == true)
    #expect(mac.filterFromWeb(["label": "Map", "selected": "1"], in: tab))
    #expect(mac.filterFromWeb(["show": "all"], in: tab))
    #expect(!mac.filterFromWeb(["label": "Unknown", "selected": "1"], in: tab))
    #expect(!mac.filterFromWeb(["labelMode": "hide", "clearLabels": "1"], in: tab))
    let next = AppState(previewItems: [], previewDefaults: defaults)
    #expect(next.labelFilter(in: nil) == LabelFilter(mode: .hide, names: ["A&B"]))
    #expect(next.labelChoices(in: tab) == ["A&B", "Map"])
    #expect(next.filterFromWeb(["label": "A&B", "selected": "0"], in: tab))
    #expect(next.labelFilter(in: tab) == LabelFilter(mode: .hide, names: ["Map"]))
    #expect(next.filterFromWeb(["clearLabels": "1"], in: tab))
    #expect(next.labelChoices(in: tab).isEmpty)
    next.removeTab(tab)
    #expect(!next.filterFromWeb(["clearLabels": "1"], in: tab))
    #expect(!next.filterFromWeb(["labelMode": "showOnly"], in: tab))
    #expect(next.labelFilter(in: nil) == LabelFilter(mode: .hide, names: ["A&B"]))
    next.signedIn = false
    let restored = AppState(previewItems: [issue], previewDefaults: defaults)
    #expect(restored.labelFilter(in: nil) == LabelFilter())
}

@MainActor @Test func hideRequestedFollowsTheMainPillAcrossRefreshes() async {
    var pr = item(1, "Map", .success, .reviewRequired)
    pr.copilot = .finished(.approved)
    let state = AppState(previewItems: [pr])
    state.setHideRequested(true, in: nil)
    #expect(state.boardRows().map(\.id) == ["1"])
    state.toggleReviewRequested(pr)
    #expect(state.webRows().isEmpty)
    for override in [item(1, "Map", .failure, .reviewRequired),
                     item(1, "Map", .success, .reviewRequired, mergeable: "CONFLICTING")] {
        var changed = override
        changed.copilot = pr.copilot
        await state.refresh { .init(account: "preview", items: [changed], details: [:], warnings: []) }
        #expect(state.reviewRequested(for: changed) != nil)
        #expect(state.boardRows().map(\.id) == ["1"])
        await state.refresh { .init(account: "preview", items: [pr], details: [:], warnings: []) }
        #expect(state.webRows().isEmpty)
    }
    for update in [item(1, "Map", .success, .reviewRequired, lastFeedbackAt: .distantFuture),
                   item(1, "Map", .success, .approved),
                   item(1, "Map", .success, .reviewRequired, draft: true)] {
        var changed = update
        changed.copilot = pr.copilot
        await state.refresh { .init(account: "preview", items: [changed], details: [:], warnings: []) }
        #expect(state.webRows().map(\.id) == ["1"])
        #expect(state.annotation(for: changed).reviewRequestedAt == nil)
        await state.refresh { .init(account: "preview", items: [pr], details: [:], warnings: []) }
        state.toggleReviewRequested(pr)
        #expect(state.boardRows().isEmpty)
    }
}

@MainActor @Test func hideRequestedFiltersBeforeGroupingSearchAndMoves() {
    let first = item(1, "Map", .success, .changesRequested)
    var hidden = item(2, "Trail", .success, .reviewRequired)
    hidden.copilot = .finished(.approved)
    let last = item(3, "Route", .none, .none, issue: true)
    let child = item(4, "Lake", .success, .changesRequested, parent: "2", repo: "a/lakes")
    let state = AppState(previewItems: [first, hidden, last, child])
    for (index, row) in state.pullRequests.enumerated() {
        state.annotations[row.key] = Annotation(order: index)
    }
    state.toggleReviewRequested(hidden)
    #expect(state.boardRows(search: "Lake").map(\.id) == ["2", "4"])
    state.setHideRequested(true, in: nil)
    #expect(state.boardRows(search: "Trail").isEmpty)
    #expect(state.boardRows(collapsed: ["2"], search: "Lake").map(\.id) == ["4"])
    #expect(state.webRows().last?.depth == 0)
    state.setRepository(child.repo, visible: false)
    #expect(state.boardRows().map(\.id) == ["1", "3"])
    var ordered = state.sorted
    BoardRow.move(&ordered, visible: state.boardRows(), from: IndexSet(integer: 0), to: 2)
    #expect(ordered.map(\.id) == ["3", "2", "1", "4"])
    state.setUnreadOnly(true, in: nil)
    #expect(state.webRows().map(\.id) == ["1"])
    state.showAllRepositories()
    #expect(state.boardRows().map(\.id) == ["1", "4"])
}

@MainActor @Test func boardFiltersAreSharedPerTabAndLoadOlderTabs() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let old = UUID()
    let saved = """
    [{"id":"\(old)","name":"Older","visible":["sample/atlas"],"includeNew":false}]
    """
    defaults.set(Data(saved.utf8), forKey: "boardTabs")
    let issue = item(1, "Map", .none, .none, issue: true)
    let mac = AppState(previewItems: [issue], previewDefaults: defaults)
    #expect(mac.boardRows().count == 1)
    mac.setUnreadOnly(true, in: nil)
    let unread = WebPages.list(mac.webRows(), repositories: mac.repositories(in: nil), unreadOnly: true)
    #expect(unread.contains("No unread items in visible repositories"))
    mac.setHideRequested(true, in: nil)
    #expect(!mac.hideRequested(in: old))
    #expect(mac.labelFilter(in: old) == LabelFilter())
    #expect(mac.webRows().isEmpty)
    #expect(mac.webRows(in: old).count == 1)
    let copy = try #require(mac.createTab("Copy", copying: nil, includeNew: true))
    #expect(mac.webRows(in: copy).isEmpty)
    let html = WebPages.list(mac.webRows(in: copy), repositories: mac.repositories(in: copy),
                             boardTabs: mac.boardTabs, tabID: copy, unreadOnly: mac.unreadOnly(in: copy),
                             hideRequested: mac.hideRequested(in: copy))
    #expect(html.contains("aria-pressed=\"true\">Unread only"))
    #expect(html.contains("aria-pressed=\"true\">Hide Requested"))
    #expect(html.contains("Turn off Hide Requested"))
    #expect(html.contains("Turn off Unread only"))
    #expect(html.contains("action=\"/repositories?tab=\(copy)\""))
    #expect(mac.filterFromWeb(["unread": "0"], in: copy))
    #expect(mac.hideRequested(in: copy))
    #expect(mac.filterFromWeb(["hideRequested": "0"], in: copy))
    #expect(mac.filterFromWeb(["hideRequested": "1"], in: old))
    #expect(mac.boardRows(in: copy).count == 1)
    #expect(mac.boardRows().isEmpty)
    #expect(mac.filterFromWeb(["unread": "1"], in: old))
    mac.renameTab(old, to: "New")
    mac.setRepository(issue.repo, visible: false, in: old)
    let hidden = WebPages.list([], repositories: mac.repositories(in: old), unreadOnly: true)
    #expect(hidden.contains("All repositories hidden"))
    #expect(!hidden.contains("No unread items"))
    mac.showAllRepositories(in: old)
    let next = AppState(previewItems: [issue], previewDefaults: defaults)
    #expect(next.boardTab(old)?.name == "New")
    #expect(next.unreadOnly(in: old))
    #expect(next.hideRequested(in: old))
    #expect(!next.hideRequested(in: copy))
    #expect(!next.unreadOnly(in: copy))
    next.removeTab(old)
    #expect(!next.filterFromWeb(["hideRequested": "0"], in: old))
    #expect(!next.filterFromWeb(["hideRequested": "0", "unread": "0"]))
    #expect(!next.filterFromWeb(["hideRequested": "yes"]))
    #expect(next.hideRequested(in: nil))
    #expect(!next.filterFromWeb(["unread": "0"], in: old))
    #expect(!next.filterFromWeb(["unread": "0", "show": "all"]))
    #expect(next.unreadOnly(in: nil))
    next.signedIn = false
    let signedBackIn = AppState(previewItems: [issue], previewDefaults: defaults)
    #expect(!signedBackIn.unreadOnly(in: nil))
    #expect(!signedBackIn.hideRequested(in: nil))
    #expect(signedBackIn.boardTabs.isEmpty)
}

@MainActor @Test func openingAnIssueWithOnlyNewCommentsRemovesItFromUnread() {
    let latest = Date(timeIntervalSince1970: 1_700_000_000)
    // An invalid URL keeps the Mac open action from launching a browser.
    let issue = WorkItem(id: "1", kind: .issue, number: 1, title: "Map", repo: "sample/atlas",
                         url: "https://[", isDraft: false, updatedAt: latest, checks: .none, review: .none,
                         copilot: .absent, lastFeedbackAt: latest, mergeable: nil, lanes: [:],
                         queueState: nil, queuePosition: nil, headOid: nil, checksDeferred: false,
                         headCommittedAt: nil, copilotReviewedAt: nil, relations: [.assigned])
    let changes = item(2, "Trail", .success, .changesRequested)
    let state = AppState(previewItems: [issue, changes])
    state.annotations[issue.key] = Annotation(lastSeenFeedbackAt: latest.addingTimeInterval(-60))
    state.setUnreadOnly(true, in: nil)
    #expect(state.attention(for: issue) == "new comments")
    #expect(Set(state.boardRows().map(\.id)) == ["1", "2"])

    state.open(issue)

    #expect(state.annotation(for: issue).lastSeenFeedbackAt == latest)
    #expect(state.boardRows().map(\.id) == ["2"])
    state.setUnreadOnly(false, in: nil)
    #expect(Set(state.boardRows().map(\.id)) == ["1", "2"])
}

@MainActor @Test func unreadOnlyGroupsMatchingChildrenBeforeSearch() {
    let parent = item(1, "Parent", .success, .changesRequested)
    let child = item(2, "Trail", .success, .changesRequested, parent: "1", repo: "a/routes")
    let other = item(3, "Other", .none, .none, issue: true, parent: "1")
    let state = AppState(previewItems: [parent, child, other])
    state.setUnreadOnly(true, in: nil)
    guard case .item(_, 1) = state.webRows().first?.content else {
        Issue.record("Only Trail should count under Parent")
        return
    }
    #expect(state.boardRows(collapsed: ["1"]).map(\.id) == ["1"])
    #expect(state.boardRows(collapsed: ["1"], search: "Trail").map(\.id) == ["1", "2"])
    #expect(state.boardRows(search: "Other").isEmpty)
    state.annotations[parent.key] = Annotation(priority: .blocked)
    #expect(state.boardRows(collapsed: ["1"]).map(\.id) == ["2"])
    #expect(state.webRows().first?.depth == 0)
    state.setRepository(child.repo, visible: false)
    #expect(state.boardRows().isEmpty)
    state.annotations[parent.key] = Annotation()
    #expect(state.webRows().map(\.id) == ["1"])
}

@MainActor @Test func savedTabsRememberAbsentRepositoriesAcrossPolicyChanges() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(["sample/atlas"], forKey: "hiddenRepositories")
    let first = item(1, "Map", .success, .none, repo: "Sample/Atlas")
    let second = item(2, "Trail", .none, .none, repo: "a/routes")
    let third = item(3, "Lake", .none, .none, repo: "b/lakes")
    let mac = AppState(previewItems: [first], previewDefaults: defaults)
    #expect(mac.createTab("  ", copying: nil, includeNew: true) == nil)
    let fixed = try #require(mac.createTab("Maps", copying: nil, includeNew: false))
    #expect(mac.boardRows(in: fixed).isEmpty)
    mac.setRepository(first.repo, visible: true, in: fixed)
    let growing = try #require(mac.createTab("All", copying: fixed, includeNew: true))
    mac.pullRequests = [second]
    #expect(mac.webRows(in: growing).map(\.id) == ["2"])
    #expect(mac.webRows(in: fixed).isEmpty)
    mac.pullRequests = []
    mac.setIncludeNew(true, in: fixed)
    mac.setIncludeNew(false, in: growing)
    mac.renameTab(fixed, to: " New maps ")

    let relaunched = AppState(previewItems: [first, second, third], previewDefaults: defaults)
    #expect(relaunched.boardTab(fixed)?.name == "New maps")
    #expect(Set(relaunched.webRows(in: fixed).map(\.id)) == ["1", "3"])
    #expect(Set(relaunched.webRows(in: growing).map(\.id)) == ["1", "2"])
    #expect(Set(relaunched.boardRows().map(\.id)) == ["2", "3"])
    relaunched.showAllRepositories(in: growing)
    relaunched.pullRequests.append(item(4, "Peak", .none, .none, repo: "c/peaks"))
    #expect(Set(relaunched.boardRows(in: growing).map(\.id)) == ["1", "2", "3"])
    relaunched.signedIn = false
    let next = AppState(previewItems: [first], previewDefaults: defaults)
    #expect(next.boardTabs.isEmpty)
    #expect(next.boardRows().count == 1)
}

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

@MainActor @Test func browserEditsFollowTabIdentityNotTheLastViewOpened() throws {
    let pr = item(1, "Map", .success, .none)
    let mac = AppState(previewItems: [pr])
    let path = mac.editTabFromWeb(["op": "create", "name": "Maps & trails"], target: nil)
    let tab = try #require(mac.boardTabs.first)
    let id = tab.id.uuidString
    #expect(path == "/?tab=\(id)")
    let other = try #require(mac.createTab("Other", copying: nil, includeNew: true))
    let page = WebPages.list(mac.webRows(in: tab.id), repositories: mac.repositories(in: tab.id),
                             boardTabs: mac.boardTabs, tabID: tab.id)
    #expect(page.contains("aria-current=\"page\">Maps &amp; trails"))
    #expect(page.contains("action=\"/repositories?tab=\(id)\""))
    #expect(page.contains("action=\"/auto?tab=\(id)\""))
    #expect(page.contains("href=\"/actions?tab=\(id)&amp;key="))
    #expect(WebPages.tabPath("/?stale=1#row", tab.id) == "/?stale=1&tab=\(id)#row")
    let redacted = WebPages.list([], repositories: [], boardTabs: mac.boardTabs, tabID: tab.id, redacted: true)
    #expect(!redacted.contains("trails"))
    #expect(!redacted.contains("Other"))

    mac.setRepository(pr.repo, visible: false, in: tab.id)
    #expect(mac.editTabFromWeb(["op": "include", "include": "1"], target: id) == path)
    #expect(mac.editTabFromWeb(["op": "rename", "name": "New"], target: id) == path)
    #expect(mac.boardTab(tab.id)?.includeNew == true)
    #expect(mac.boardTab(tab.id)?.name == "New")
    #expect(mac.webRows(in: tab.id).isEmpty)
    #expect(mac.webRows(in: other).count == 1)
    #expect(mac.editTabFromWeb(["op": "remove"], target: id) == "/")
    #expect(!mac.filterFromWeb(["repo": pr.repo, "visible": "0"], in: tab.id))
    #expect(mac.editTabFromWeb(["op": "rename", "name": "Stale"], target: id) == "/?stale=1")
    #expect(mac.editTabFromWeb(["op": "create", "name": "Stale"], target: id) == "/?stale=1")
    #expect(mac.boardTabs.map(\.name) == ["Other"])
    #expect(mac.boardRows().count == 1)
    #expect(mac.webRows(in: tab.id).count == 1)
}

@MainActor @Test(arguments: [false, true]) func filteredMovePreservesHiddenSlotsAndAutoEligibility(unread: Bool) throws {
    let first = item(1, "Map", .success, .changesRequested)
    var hidden = item(2, "Trail", .failure, .none, repo: "a/routes")
    hidden.rerunTargets = [RerunTarget(kind: .workflowRun, id: 42)]
    let last = item(3, "Route", .success, .changesRequested)
    let state = AppState(previewItems: [first, hidden, last])
    state.annotations[hidden.key] = Annotation(order: 1)
    state.annotations[first.key] = Annotation(order: 0)
    let tab = try #require(state.createTab("Visible", copying: nil, includeNew: true))
    if unread {
        state.setUnreadOnly(true, in: tab)
    } else {
        state.setRepository(hidden.repo, visible: false, in: tab)
    }
    #expect(state.pullRequests == [first, hidden, last])
    #expect(state.step(for: hidden)?.auto == true)
    #expect(state.step(for: hidden)?.action == .rerunChecks)
    var ordered = state.sorted
    BoardRow.move(&ordered, visible: state.boardRows(in: tab), from: IndexSet(integer: 0), to: 2)
    #expect(ordered == [last, hidden, first])
    #expect(state.boardRows(in: tab).map(\.id) == ["1", "3"])
    #expect(state.boardRows().map(\.id) == ["1", "2", "3"])
}
