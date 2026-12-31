import Foundation
import Testing
@testable import PullListCore

@MainActor
struct WebReviewsTests {
    private let pr = WorkItem(
        id: "PR_node", kind: .pullRequest, number: 42, title: "Review <changes>", repo: "team/tool",
        url: "https://github.com/team/tool/pull/42", isDraft: false, updatedAt: Date(),
        checks: .failure, review: .none, copilot: .absent, lastFeedbackAt: nil, mergeable: nil,
        lanes: [:], queueState: nil, queuePosition: nil, headOid: nil, checksDeferred: false,
        headCommittedAt: nil, copilotReviewedAt: nil, relations: [], parentID: nil, baseRef: "main")

    @Test func reviewsAreIndependentAndPassive() {
        let board = WebPages.list([], repositories: [])
        #expect(board.contains(#"href="/?reviews=1">Reviews</a>"#))
        let row = ReviewRow(item: pr, direct: true, manual: false, lanes: [])
        let html = WebPages.reviews([row], account: "preview", scheme: .classic)
        #expect(html.contains(#"aria-current="page">Reviews</a>"#))
        #expect(html.contains(#"href="https://github.com/team/tool/pull/42""#))
        #expect(html.contains("Review &lt;changes&gt;"))
        #expect(html.contains("Requested") && html.contains("CI "))
        #expect(html.contains(#"action="/reviews""#))
        #expect(html.contains(#"name="id" value="PR_node""#))
        #expect(html.contains("Add PR by URL") && html.contains("Mark as Requested") && html.contains("Refresh"))
        for path in ["/act", "/actions", "/menu", "/auto", "/panel", "/repositories", "/item"] {
            #expect(!html.contains("\"\(path)"))
        }
    }

    @Test func redactionMasksReviewIdentityErrorsAndPillTerms() {
        let row = ReviewRow(item: pr, direct: false, manual: true, lanes: [])
        let page = WebPages.reviews([row], account: "preview", error: "Failed on team/tool",
                                    scheme: .interactionBased, redacted: true, terms: ["Requested"])
        #expect(page.contains("Remove Manual Mark"))
        #expect(page.contains("#****") && page.contains("******"))
        for text in ["team/tool", "#42", "changes", "Requested", "Failed on"] {
            #expect(!page.contains(text))
        }
    }

    @Test func unavailablePickAfterRestartCanBeRemovedWithoutLosingRequests() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["gone"], forKey: "manualReviews.preview")
        let state = AppState(previewItems: [], previewDefaults: defaults)
        let inbox = state.reviews
        await inbox.refresh(lanes: []) { account, saved, lanes in
            try await GitHubClient.incomingReviews(account: account, manual: saved, lanes: lanes) { @Sendable _, variables in
                if variables["id"] as? String == "gone" {
                    return (Data("""
                    {"data":{"viewer":{"id":"preview","login":"me"},"node":null},
                     "errors":[{"type":"NOT_FOUND","path":["node"],"message":"Missing"}]}
                    """.utf8), ["Missing"])
                }
                return (Data("""
                {"data":{"viewer":{"id":"preview","login":"me"},"results":{"issueCount":1,
                "pageInfo":{"hasNextPage":false},"nodes":[{"id":"live","number":1,"title":"Live",
                "author":{"login":"other"},"state":"OPEN","isDraft":false,"repository":{"nameWithOwner":"org/repo"},
                "url":"https://github.com/org/repo/pull/1"}]}}}
                """.utf8), [])
            }
        }
        #expect(inbox.error == nil)
        #expect(inbox.rows.map(\.id) == ["live"])
        #expect(inbox.unavailable == ["gone"])
        let page = WebPages.reviews(inbox.rows, unavailable: inbox.unavailable, account: inbox.account, scheme: .classic)
        #expect(page.contains("Remove Manual Mark") && page.contains(#"name="id" value="gone""#))
        let remove = ["account": "preview", "op": "remove", "id": "gone"]
        #expect(await state.reviewFromWeb(remove))
        #expect(await state.reviewFromWeb(remove) == false)
        #expect(defaults.stringArray(forKey: "manualReviews.preview") == [])
        #expect(inbox.unavailable.isEmpty)
    }

    @Test func manualActionsRequireCurrentAccountAndReviewNode() async {
        let state = AppState(previewItems: [])
        await state.reviews.refresh(lanes: []) { _, _, _ in
            ReviewSnapshot(account: "preview", items: [pr], requested: [pr.id], direct: [], closed: [])
        }
        let mark = ["account": "preview", "op": "manual", "id": pr.id]
        #expect(await state.reviewFromWeb(["account": "other", "op": "manual", "id": pr.id]) == false)
        #expect(await state.reviewFromWeb(["account": "preview", "op": "manual", "id": pr.key]) == false)
        #expect(await state.reviewFromWeb(mark))
        #expect(state.reviews.rows.first?.manual == true)
        #expect(await state.reviewFromWeb(mark) == false)
        #expect(await state.reviewFromWeb(["account": "preview", "op": "remove", "id": pr.id]))
        #expect(state.reviews.rows.first?.manual == false)
        #expect(state.webItem(key: pr.key) == nil)
    }

    @Test func reviewChatNeverResumesTheBoardSessionOrAcceptsBoardCommands() async throws {
        let state = AppState(previewItems: [pr])
        var review = pr
        review.reviewAccount = "preview"
        await state.reviews.refresh(lanes: []) { _, _, _ in
            ReviewSnapshot(account: "preview", items: [review], requested: [pr.id], direct: [], closed: [])
        }
        let key = review.chatKey
        state.chats[pr.key] = ChatThread(sessionID: "owner", codespace: "remote")
        state.chats[key] = ChatThread(sessionID: "review")
        #expect(!state.chatOnMac(pr) && state.chatOnMac(review))
        #expect(state.panelFromWeb(key: key, fields: ["cmd": "send", "text": "Review this"]) == "/?refused=text")
        #expect(state.chats[key]?.messages.isEmpty == true)
        state.chats[key]?.codespace = "remote-review"
        state.present(.chat, for: review)
        #expect(state.sheet?.key == key)
        #expect(!state.canPresent(.askAutofix, for: review))
        let html = WebPages.reviews(state.reviews.rows, account: "preview", scheme: .classic, chatIDs: [pr.id])
        #expect(html.contains("/item?key=\(WebPages.query(key))&amp;pane=chat"))
        let panel = try #require(state.webItem(key: key, pane: .chat))
        #expect(panel.chatText && panel.chat?.sessionID == "review")
        let page = WebPages.detail(panel)
        #expect(page.contains("Ask Copilot (read-only)") && !page.contains("href=\"/actions"))
        #expect(state.webItem(key: key, pane: .agent) == nil)
        #expect(state.webItem(key: key) == nil)
        for command in ["fixTest", "skipTest", "retest", "clearAgent", "nextRound", "approveAll"] {
            #expect(state.panelFromWeb(key: key, fields: ["cmd": command]) == nil)
        }
        #expect(state.runFromWeb(key: key, command: "askAutofix", fields: [:]) == nil)
        #expect(state.panelFromWeb(key: key, fields: ["cmd": "newChat"]) != nil)
        #expect(state.chats[key] == nil && state.chats[pr.key]?.sessionID == "owner")
        state.reviews.bind("another")
        #expect(state.webItem(key: key, pane: .chat) == nil)
        #expect(state.panelFromWeb(key: key, fields: ["cmd": "send", "text": "stale"]) == nil)
    }
}
