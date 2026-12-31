import Foundation
import Testing
@testable import PullListCore

@MainActor
struct ReviewsTests {
    @Test nonisolated func addingByURLRequiresAnotherAuthorsOpenPR() async throws {
        let url = "https://github.com/org/repo/pull/9"
        let request: GitHubClient.SearchRequest = { _, variables in
            #expect(variables["owner"] as? String == "org")
            #expect(variables["name"] as? String == "repo")
            return (Data("""
            {"data":{"viewer":{"id":"viewer","login":"me"},"repository":{"pullRequest":{
            "id":"9","state":"OPEN","title":"Other","number":9,"author":{"login":"other"},
            "url":"\(url)","isDraft":false,"repository":{"nameWithOwner":"org/repo"}}}}}
            """.utf8), [])
        }
        let pr = try await GitHubClient.reviewByURL(url, account: "viewer", lanes: [], request: request)
        #expect(pr.reviewAccount == "viewer" && pr.relations.isEmpty)
        for invalid in ["https://example.org/org/repo/pull/9", "https://github.com/org/repo/issues/9", url + "0"] {
            await #expect(throws: GitHubError.self) {
                try await GitHubClient.reviewByURL(invalid, account: "viewer", lanes: [], request: request)
            }
        }
    }

    @Test func incomingSourcesAndIncompletePages() async throws {
        let inbox = ReviewInbox(defaults: nil)
        inbox.bind("viewer")
        await inbox.refresh(lanes: []) { account, manual, lanes in
            try await GitHubClient.incomingReviews(account: account, manual: manual, lanes: lanes) { @Sendable _, variables in
                let filter = try #require(variables["q"] as? String)
                #expect(filter.contains("is:open is:pr") && filter.contains("-author:@me"))
                let direct = filter.contains("user-review-requested:@me")
                #expect(filter.contains("review-requested:@me"))
                let nodes = direct ? #"{"id":"2"}"# : """
                {"id":"1","number":1,"title":"Team","author":{"login":"someone"},"state":"OPEN","isDraft":false,
                 "repository":{"nameWithOwner":"org/repo"},"url":"https://github.com/org/repo/pull/1"},
                {"id":"2","number":2,"title":"Direct","author":{"login":"someone"},"state":"OPEN","isDraft":true,
                 "repository":{"nameWithOwner":"org/repo"},"url":"https://github.com/org/repo/pull/2"},
                {"id":"3","number":3,"title":"Mine","author":{"login":"ME"},"state":"OPEN","isDraft":false,
                 "repository":{"nameWithOwner":"org/repo"},"url":"https://github.com/org/repo/pull/3"}
                """
                return (Data("""
                {"data":{"viewer":{"id":"viewer","login":"me"},"results":{"issueCount":\(direct ? 1 : 3),
                "pageInfo":{"hasNextPage":false},"nodes":[\(nodes)]}}}
                """.utf8), [])
            }
        }
        #expect(inbox.rows.map(\.id) == ["2", "1"])
        #expect(inbox.rows.first?.pills(scheme: .classic).prefix(2).map(\.text) == ["Requested", "Draft"])
        #expect(inbox.rows.last?.pills(scheme: .classic).first?.text == "Ready for Review")
        inbox.setManual("1", enabled: true)
        await inbox.refresh(lanes: []) { account, manual, lanes in
            try await GitHubClient.incomingReviews(account: account, manual: manual, lanes: lanes) { @Sendable _, _ in
                (Data(#"{"data":{"viewer":{"id":"viewer","login":"me"},"results":{"issueCount":1,"pageInfo":{"hasNextPage":false},"nodes":[]}}}"#.utf8), [])
            }
        }
        #expect(inbox.error != nil)
        #expect(inbox.rows.count == 2 && inbox.rows.allSatisfy(\.requested))
        inbox.setManual("1", enabled: false)
        #expect(inbox.rows.map(\.requested) == [true, false])
    }

    @Test func incomingReviewsKeepLastCompleteInboxAcrossPages() async {
        let inbox = ReviewInbox(defaults: nil)
        inbox.bind("viewer")
        for failedCursor in [nil, "incoming-next", "direct-next"] {
            await inbox.refresh(lanes: []) { account, manual, lanes in
                try await GitHubClient.incomingReviews(account: account, manual: manual, lanes: lanes) { @Sendable _, variables in
                    let filter = try #require(variables["q"] as? String)
                    let direct = filter.hasSuffix("user-review-requested:@me")
                    let cursor = direct ? "direct-next" : "incoming-next"
                    let after = variables["after"] as? String
                    if let after {
                        #expect(after == cursor)
                        if after == failedCursor { throw GitHubError(message: "Failed \(after)") }
                    }
                    func pull(_ id: Int) -> String {
                        """
                        {"id":"\(id)","number":\(id),"title":"PR \(id)","author":{"login":"other"},
                         "state":"OPEN","isDraft":false,"updatedAt":"2026-01-0\(id)T00:00:00Z",
                         "repository":{"nameWithOwner":"org/repo"},"url":"https://github.com/org/repo/pull/\(id)"}
                        """
                    }
                    let nodes: String
                    if direct {
                        nodes = after == nil ? #"{"id":"2"}"# : #"{"id":"3"}"#
                    } else {
                        let team = failedCursor == nil ? 4 : 5
                        nodes = after == nil ? "\(pull(team)),\(pull(2))" : pull(3)
                    }
                    return (Data("""
                    {"data":{"viewer":{"id":"viewer","login":"me"},"results":{"issueCount":\(direct ? 2 : 3),
                    "pageInfo":{"hasNextPage":\(after == nil),"endCursor":"\(cursor)"},"nodes":[\(nodes)]}}}
                    """.utf8), [])
                }
            }
            #expect(inbox.error == failedCursor.map { "Failed \($0)" })
            #expect(inbox.rows.map(\.id) == ["3", "2", "4"])
            #expect(inbox.rows.map(\.direct) == [true, true, false])
        }
    }

    @Test func agentReplyDoesNotResolveFinding() {
        var pr = item(1, "Feature", .success, .approved)
        pr.humanFeedback = []
        pr.reviewFeedback = ["root:"]
        func findings(_ item: WorkItem) -> [String] {
            ReviewRow(item: item, direct: true, manual: false, lanes: [])
                .pills(scheme: .classic).map(\.text).filter { $0 == "Open findings" }
        }
        #expect(findings(pr) == ["Open findings"])
        pr.reviewFeedback = []
        #expect(findings(pr).isEmpty)
    }

    @Test func manualReviewSurvivesSubmissionAndFailureButNotClosure() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let inbox = ReviewInbox(defaults: defaults)
        let pr = item(1, "Feature", .success, .approved)
        inbox.bind("me")
        await inbox.refresh(lanes: []) { _, _, _ in
            ReviewSnapshot(account: "me", items: [pr], requested: ["1"], direct: ["1"], closed: [])
        }
        inbox.setManual("1", enabled: true)
        await inbox.refresh(lanes: []) { _, _, _ in throw URLError(.timedOut) }
        #expect(inbox.rows.first?.manual == true)
        inbox.bind("other")
        #expect(inbox.rows.isEmpty)
        await inbox.refresh(lanes: []) { _, saved, _ in
            #expect(saved.isEmpty)
            inbox.bind("me")
            return ReviewSnapshot(account: "other", items: [pr], requested: ["1"], direct: [], closed: [])
        }
        #expect(inbox.rows.isEmpty)
        await inbox.refresh(lanes: []) { _, saved, _ in
            #expect(saved == ["1"])
            return ReviewSnapshot(account: "me", items: [pr], requested: [], direct: [], closed: [])
        }
        #expect(inbox.rows.first?.requested == true)
        await inbox.refresh(lanes: []) { _, _, _ in
            ReviewSnapshot(account: "me", items: [], requested: [], direct: [], closed: ["1"])
        }
        #expect(inbox.rows.isEmpty)
        #expect(defaults.stringArray(forKey: "manualReviews.me") == [])
    }

    @Test func reviewActionsCannotAffectAssignedCopy() async {
        var assigned = item(4, "Feature", .failure, .reviewRequired, mergeable: "CONFLICTING")
        assigned.relations = [.assigned]
        assigned.baseRef = "main"
        assigned.headRef = "feature"
        assigned.isCrossRepository = false
        var review = assigned
        review.reviewAccount = "preview"
        review.humanFeedback = ["thread"]
        let state = AppState(previewItems: [])
        let previous = UserDefaults.standard.object(forKey: "autoMode")
        defer { UserDefaults.standard.set(previous, forKey: "autoMode") }
        await state.reviews.refresh(lanes: []) { _, _, _ in
            ReviewSnapshot(account: "preview", items: [review], requested: ["4"], direct: [], closed: [])
        }
        state.autoMode = true
        state.perform(.autofix, on: review, auto: true)
        state.perform(.testCodespace, on: review)
        #expect(!state.performFromWeb(key: review.key, action: "autofix"))
        #expect(state.lastAuto.isEmpty && state.agentRuns.isEmpty && state.codespaceTests.isEmpty)
        let pills = state.reviews.rows.flatMap { $0.pills(scheme: .interactionBased) }
        #expect(pills.map(\.text) == ["Ready for Review", "Conflicts", "CI failing", "Open findings"])
        #expect(pills.allSatisfy { $0.perform == nil })
        state.autoMode = false
        state.pullRequests = [assigned]
        #expect(state.canRunAgent(assigned) && !state.canRunAgent(review))
        #expect(state.step(for: assigned)?.action == .autofix)
        #expect(state.webItem(key: assigned.key) != nil)
    }
}
