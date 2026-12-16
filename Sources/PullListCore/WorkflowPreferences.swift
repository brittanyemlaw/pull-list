import Foundation

struct WorkflowPreferences: Equatable, Codable, Sendable {
    var requestsCopilot = false
    var rolloutBatching = false
    var groupsEmojiTests = false
    var hiddenIssueTypes = ""

    private static let key = "workflowPreferences"

    @MainActor
    static func load(defaults: UserDefaults, directory: URL) -> Self {
        if let saved = defaults.dictionary(forKey: key) {
            return Self(
                requestsCopilot: saved["requestsCopilot"] as? Bool ?? false,
                rolloutBatching: saved["rolloutBatching"] as? Bool ?? false,
                groupsEmojiTests: saved["groupsEmojiTests"] as? Bool ?? false,
                hiddenIssueTypes: saved["hiddenIssueTypes"] as? String ?? ""
            )
        }

        // AgentDispatch.migrate() seeds the plan environment even on first launch.
        let keys = [AgentDispatch.environmentKey(.plan), AgentDispatch.legacyLocationKey, "autoMode", "sortMode"]
        let files = ["annotations.json", "pull-requests.json", "agent-runs.json", "codespace-tests.json", "chats.json"]
        let existing = keys.contains { defaults.object(forKey: $0) != nil }
            || files.contains { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }
        let preferences = existing
            ? Self(requestsCopilot: true, rolloutBatching: true, groupsEmojiTests: true, hiddenIssueTypes: "Epic, Initiative")
            : Self()
        preferences.save(to: defaults)
        return preferences
    }

    func save(to defaults: UserDefaults) {
        defaults.set([
            "requestsCopilot": requestsCopilot,
            "rolloutBatching": rolloutBatching,
            "groupsEmojiTests": groupsEmojiTests,
            "hiddenIssueTypes": hiddenIssueTypes,
        ], forKey: Self.key)
    }

    var hiddenTypeNames: Set<String> {
        Set(hiddenIssueTypes.split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }.filter { !$0.isEmpty })
    }

    func showsRollout(for issue: WorkItem, batched: Bool) -> Bool {
        rolloutBatching && (batched || issue.hasMergedPullRequest == true)
    }

    func groupsTests(in repo: String, with other: String) -> Bool {
        guard groupsEmojiTests, let owner = RepositoryScope(rawValue: repo)?.repositoryOwner else { return false }
        return owner == RepositoryScope(rawValue: other)?.repositoryOwner
    }
}
