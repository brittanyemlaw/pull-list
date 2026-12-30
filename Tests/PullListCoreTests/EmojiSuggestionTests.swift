import Foundation
import Testing
@testable import PullListCore

@MainActor
struct EmojiSuggestionTests {
    @Test func scopedBatchAndIncrementalChanges() async throws {
        let issue = item(1, "Send data", .none, .none, issue: true)
        let pull = item(2, "Update map", .none, .none, repo: "sample/web")
        let hidden = item(3, "Hidden", .none, .none, repo: "sample/private")
        let outside = item(4, "Outside", .none, .none, repo: "other/api")
        let state = AppState(previewItems: [issue, pull, hidden, outside])
        state.setRepository(hidden.repo, visible: false)
        state.annotations[issue.key] = Annotation()
        state.annotations[issue.key]?.autofixNotes = "private note"
        let scope = try #require(RepositoryScope(rawValue: "sample"))
        func board() -> EmojiBoard { EmojiBoard(state: state, scope: scope) }
        let agent = state.emojiSuggestions
        agent.update(board()) { request in
            #expect(request.titles == [issue.key: issue.title, pull.key: pull.title])
            let prompt = try request.prompt()
            #expect(!prompt.contains("private note"))
            #expect(!prompt.contains(hidden.key))
            #expect(!prompt.contains(outside.key))
            return #"{"sample/atlas#1":"📬","sample/web#2":"📍"}"#
        }
        await agent.task?.value
        #expect(agent.suggestion(for: issue) == "📬")
        #expect(agent.suggestion(for: pull) == "📍")
        state.pullRequests.reverse()
        agent.update(board()) { _ in Issue.record("Repeated unchanged batch"); return "{}" }
        await agent.task?.value

        let added = item(5, "Download", .none, .none)
        state.pullRequests.append(added)
        state.annotations[outside.key] = Annotation(emoji: "📍")
        agent.update(board()) { request in
            #expect(request.titles == [pull.key: pull.title, added.key: added.title])
            #expect(request.used == ["📬", "📍"])
            return #"{"sample/web#2":"🗺️","sample/atlas#5":"📥"}"#
        }
        await agent.task?.value
        #expect(agent.suggestion(for: issue) == "📬")
        #expect(agent.suggestion(for: pull) == "🗺️")
        state.annotations[added.key] = Annotation(emoji: "📍")
        agent.update(board()) { _ in Issue.record("Empty batch"); return "{}" }
        await agent.task?.value
        #expect(state.annotation(for: added).emoji == state.annotation(for: outside).emoji)
        state.annotations[added.key]?.emoji = ""
        let renamed = item(1, "Print report", .none, .none, issue: true)
        state.pullRequests = [renamed, pull, added]
        agent.update(board()) { request in
            #expect(request.titles == [added.key: added.title, renamed.key: renamed.title])
            return #"{"sample/atlas#1":"🖨️","sample/atlas#5":"📥"}"#
        }
        await agent.task?.value
        #expect(agent.suggestion(for: renamed) == "🖨️")
        #expect(agent.suggestion(for: added) == "📥")
    }

    @Test func partialAndMalformedRepliesRequireRetry() async throws {
        let rows = (1...5).map { item($0, "Task \($0)", .none, .none) }
        let state = AppState(previewItems: rows)
        state.annotations[rows[4].key] = Annotation(emoji: "🍏")
        let board = EmojiBoard(state: state, scope: try #require(RepositoryScope(rawValue: "*")))
        let agent = state.emojiSuggestions
        agent.update(board) { _ in
            #"{"sample/atlas#1":"🐳","sample/atlas#2":"🐳","sample/atlas#3":4,"sample/atlas#4":"🍏","unknown":"🌵"}"#
        }
        await agent.task?.value
        #expect(rows.compactMap { agent.suggestion(for: $0) } == ["🐳"])
        #expect(agent.error != nil)
        agent.update(board) { _ in Issue.record("Implicit retry"); return "{}" }
        await agent.task?.value
        agent.update(board, retry: true) { request in
            #expect(request.used == ["🐳", "🍏"])
            #expect(request.titles.count == 3)
            return "not JSON"
        }
        await agent.task?.value
        #expect(agent.error != nil)
        agent.update(board, retry: true) { _ in
            #"{"sample/atlas#2":"🌵","sample/atlas#3":"📖","sample/atlas#4":"🚲"}"#
        }
        await agent.task?.value
        #expect(agent.error == nil)
        #expect(rows.compactMap { agent.suggestion(for: $0) } == ["🐳", "🌵", "📖", "🚲"])
    }

    @Test func disableDiscardsLateReply() async throws {
        let row = item(1, "Delivery", .none, .none)
        let state = AppState(previewItems: [row])
        let board = EmojiBoard(state: state, scope: try #require(RepositoryScope(rawValue: "*")))
        let agent = state.emojiSuggestions
        var ran = false
        agent.update(board) { _ in
            ran = true
            agent.update(nil) { _ in Issue.record("Disabled"); return "{}" }
            #expect(Task.isCancelled)
            return #"{"sample/atlas#1":"📬"}"#
        }
        await agent.task?.value
        #expect(ran)
        #expect(agent.suggestion(for: row) == nil)
        #expect(agent.error == nil)
    }
}
