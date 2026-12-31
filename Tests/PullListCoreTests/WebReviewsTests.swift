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
