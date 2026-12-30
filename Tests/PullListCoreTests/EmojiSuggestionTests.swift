import Foundation
import Testing
@testable import PullListCore

@MainActor
struct EmojiSuggestionTests {
    @Test func acceptanceOnMacAndWebUsesSavedEmojiOnly() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let mac = item(1, "Send", .none, .none)
        let web = item(2, "Read", .none, .none)
        var other = item(3, "Related", .none, .none)
        other.isCrossRepository = false
        other.headRef = "related"
        let state = AppState(previewItems: [mac, web, other], previewDefaults: defaults)
        #expect(state.emojiBoard == nil)
        defaults.set(true, forKey: EmojiBoard.enabledKey)
        let scope = try #require(RepositoryScope(rawValue: "sample"))
        state.codespaces.save([CodespacePool(id: UUID(), enabled: true, scope: scope, source: .repository("sample/dev"),
                                            tests: true, agents: true, reservation: .automatic)])
        state.workflow.groupsEmojiTests = true
        state.emojiSuggestions.update(state.emojiBoard) { _ in
            #"{"sample/atlas#1":"📬","sample/atlas#2":"📖","sample/atlas#3":"🧩"}"#
        }
        await state.emojiSuggestions.task?.value
        #expect(state.recentEmoji.isEmpty)
        #expect(state.annotation(for: mac).emoji.isEmpty)
        let page = try #require(state.webItem(key: web.key))
        let actions = WebPages.actions(page)
        #expect(actions.contains("acceptEmoji:📖"))
        for html in [actions, WebPages.detail(page), WebPages.list(state.webRows(), repositories: state.boardRepositories)] {
            #expect(html.contains("Suggested emoji: 📖"))
        }
        func accept(_ emoji: String) -> String? {
            state.runFromWeb(key: web.key, command: "acceptEmoji:\(emoji)", fields: [:])
        }
        #expect(accept("🐳") == nil)
        defaults.set(false, forKey: EmojiBoard.enabledKey)
        #expect(accept("📖") == nil)
        defaults.set(true, forKey: EmojiBoard.enabledKey)
        #expect(accept("📖") != nil)
        #expect(accept("📖") == nil)
        #expect(state.annotation(for: web).emoji == "📖")
        #expect(WebPages.emojiGlyph(state.webRow(web)).contains("Saved emoji: 📖"))
        state.emojiSuggestions.update(state.emojiBoard) { _ in Issue.record("Unexpected request"); return "{}" }
        await state.emojiSuggestions.task?.value
        #expect(state.acceptEmoji("📬", for: mac))
        #expect(state.recentEmoji == ["📬", "📖"])
        state.update(mac) { $0.emoji = "🧩" }
        #expect(state.testStack(for: mac).map(\.key) == [mac.key])
        state.update(other) { $0.emoji = "🧩" }
        #expect(state.testStack(for: mac).map(\.key) == [mac.key, other.key])
        #expect(!state.acceptEmoji("📬", for: mac))
        #expect(state.annotation(for: mac).emoji == "🧩")
    }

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
