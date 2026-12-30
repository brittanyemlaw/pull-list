import Foundation
import Testing
@testable import PullListCore

@Test @MainActor func fullSettingsRoundTripLeavesAutoAndWebOff() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: url)
    }
    defaults.set(true, forKey: "autoMode")
    defaults.set(true, forKey: WebServer.enabledKey)
    defaults.set(9443, forKey: WebServer.portKey)
    defaults.set("private history", forKey: "collapsedIssues")
    defaults.set("", forKey: AgentPrompt.generalKey)
    defaults.set("custom model", forKey: AgentClient.modelKey)
    defaults.set("~/projects", forKey: CLIRunner.clonesKey)
    defaults.set("Read the linked issue", forKey: AgentPrompt.planKey)
    defaults.set("codespace", forKey: AgentDispatch.environmentKey(.plan))
    defaults.set("fast", forKey: AgentDispatch.modelKey(.plan))
    defaults.set(true, forKey: EmojiBoard.enabledKey)
    defaults.set("team/tools", forKey: EmojiBoard.scopeKey)
    defaults.set("codespace", forKey: AgentDispatch.environmentKey(.emoji))
    defaults.set("Use animals", forKey: AgentPrompt.key(.emoji))
    defaults.set("team", forKey: FocusRequest.scopeKey)
    defaults.set(true, forKey: FocusRequest.enabledKey)
    defaults.set("codespace", forKey: AgentDispatch.environmentKey(.focus))
    defaults.set("org/docs", forKey: AgentDispatch.reposKey(.plan))
    defaults.set(["team": "team/docs", "team/cli": ""], forKey: AgentDispatch.repoOverridesKey(.plan))
    defaults.set(["example"], forKey: "disabledPlugins")
    defaults.set(["org/docs"], forKey: "testsDisabledRepos")
    defaults.set("priority", forKey: "sortMode")
    defaults.set("classic", forKey: BoardColorScheme.key)
    defaults.set(true, forKey: "redacted")
    let workflow = WorkflowPreferences(requestsCopilot: true, groupsEmojiTests: true, hiddenIssueTypes: "Epic")
    var draft = PoolDraft()
    draft.scope = "team"
    draft.source = "team/dev"
    draft.agents = true
    draft.reservation = .dedicated
    draft.dedicated = "agent-box"
    let pools = [try draft.pool()]
    let lanes = [LaneSpec(id: "wait", label: "Wait", match: "wait", hidden: true)]
    let data = try SettingsFile(defaults: defaults, workflow: workflow, pools: pools, lanes: lanes).encoded()
    let json = String(decoding: data, as: UTF8.self)
    for excluded in ["autoMode", WebServer.enabledKey, WebServer.portKey, "private history"] {
        #expect(!json.contains("\"\(excluded)\""))
    }

    defaults.removePersistentDomain(forName: suite)
    defaults.set(true, forKey: "autoMode")
    defaults.set(true, forKey: WebServer.enabledKey)
    defaults.set(8080, forKey: WebServer.portKey)
    defaults.set("old", forKey: AgentPrompt.buildKey)
    defaults.set("old instructions", forKey: AgentPrompt.generalKey)
    let settings = try SettingsFile.read(data)
    let codespaces = CodespacePools(defaults: defaults)
    _ = try settings.restore(defaults: defaults, codespaces: codespaces, lanesURL: url)
    #expect(BoardColorScheme.load(from: defaults) == .classic)
    #expect(!defaults.bool(forKey: "autoMode"))
    #expect(!defaults.bool(forKey: WebServer.enabledKey))
    #expect(defaults.integer(forKey: WebServer.portKey) == 8080)
    #expect(defaults.string(forKey: AgentPrompt.generalKey) == "")
    #expect(AgentPrompt.current(.build, defaults: defaults) == AgentPrompt.defaultBuildPrompt)
    #expect(AgentDispatch.extraRepos(for: .plan, repo: "team/cli", defaults: defaults).isEmpty)
    #expect(codespaces.pools == pools)
    let restored = SettingsFile(defaults: defaults,
                                workflow: WorkflowPreferences.load(defaults: defaults, directory: url.deletingLastPathComponent()),
                                pools: CodespacePools(defaults: defaults).pools,
                                lanes: try JSONDecoder().decode([LaneSpec].self, from: Data(contentsOf: url)))
    #expect(try restored.encoded() == data)
}

@Test @MainActor func legacySettingsResetFocusButStillRequireAllOlderAgents() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: url)
    }
    let data = try SettingsFile(defaults: defaults, workflow: .init(), pools: [], lanes: []).encoded()
    var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let agents = try #require(json["agents"] as? [[String: Any]])
    json["emojiScope"] = nil
    json["suggestEmoji"] = nil
    let beforeEmoji = agents.filter { $0["kind"] as? String != "emoji" }
    json["agents"] = beforeEmoji
    defaults.set(true, forKey: EmojiBoard.enabledKey)
    defaults.set("codespace", forKey: AgentDispatch.environmentKey(.emoji))
    let previous = try SettingsFile.read(JSONSerialization.data(withJSONObject: json))
    _ = try previous.restore(defaults: defaults, codespaces: CodespacePools(defaults: defaults), lanesURL: url)
    #expect(!defaults.bool(forKey: EmojiBoard.enabledKey))
    #expect(AgentDispatch.environment(for: .emoji, defaults: defaults) == .cli)
    let old = beforeEmoji.filter { $0["kind"] as? String != "focus" }
    json["agents"] = old
    json["focusScope"] = nil
    json["focusEnabled"] = nil
    defaults.set("codespace", forKey: AgentDispatch.environmentKey(.focus))
    defaults.set("team", forKey: FocusRequest.scopeKey)
    defaults.set(true, forKey: FocusRequest.enabledKey)
    let settings = try SettingsFile.read(JSONSerialization.data(withJSONObject: json))
    _ = try settings.restore(defaults: defaults, codespaces: CodespacePools(defaults: defaults), lanesURL: url)
    #expect(!defaults.bool(forKey: FocusRequest.enabledKey))
    #expect(defaults.string(forKey: FocusRequest.scopeKey) == "*")
    #expect(AgentDispatch.environment(for: .focus, defaults: defaults) == .cli)
    json["agents"] = Array(old.dropLast())
    #expect(throws: SettingsFile.Failure.self) { try SettingsFile.read(JSONSerialization.data(withJSONObject: json)) }
}

@Test @MainActor func boardColorsDefaultOnUpgradeAndRestoreOlderSettings() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: url)
    }
    #expect(AppState(previewItems: [], previewDefaults: defaults).boardColorScheme == .interactionBased)
    defaults.set("priority", forKey: "sortMode")
    let state = AppState(previewItems: [], previewDefaults: defaults)
    #expect(state.boardColorScheme == .interactionBased)
    state.boardColorScheme = .classic
    #expect(AppState(previewItems: [], previewDefaults: defaults).boardColorScheme == .classic)

    let data = try SettingsFile(defaults: defaults, workflow: .init(), pools: [], lanes: []).encoded()
    var input = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    input.removeValue(forKey: "boardColorScheme")
    let old = try SettingsFile.read(JSONSerialization.data(withJSONObject: input))
    _ = try old.restore(defaults: defaults, codespaces: CodespacePools(defaults: defaults), lanesURL: url)
    #expect(BoardColorScheme.load(from: defaults) == .interactionBased)
}

@Test @MainActor func emptySettingsClearOverridesAndIgnoreInjectedPreferences() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: url)
    }
    let data = try SettingsFile(defaults: defaults, workflow: .init(), pools: [], lanes: []).encoded()
    var input = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    input["autoMode"] = true
    input[WebServer.enabledKey] = true
    input["unknownPreference"] = true
    defaults.set("old", forKey: AgentPrompt.generalKey)
    defaults.set(["team": "team/old"], forKey: AgentDispatch.repoOverridesKey(.build))
    try Data(#"[{"id":"old","label":"Old","match":"old"}]"#.utf8).write(to: url)
    let settings = try SettingsFile.read(JSONSerialization.data(withJSONObject: input))
    _ = try settings.restore(defaults: defaults, codespaces: CodespacePools(defaults: defaults), lanesURL: url)
    #expect(!defaults.bool(forKey: "autoMode"))
    #expect(!defaults.bool(forKey: WebServer.enabledKey))
    #expect(defaults.object(forKey: "unknownPreference") == nil)
    #expect(defaults.object(forKey: AgentPrompt.generalKey) == nil)
    #expect(AgentDispatch.repoOverrides(for: .build, defaults: defaults).isEmpty)
    #expect(try JSONDecoder().decode([LaneSpec].self, from: Data(contentsOf: url)).isEmpty)
}

@Test @MainActor func restoreKeepsPluginLanesUnderTheirToggleAndPreservesLocalOverrides() throws {
    final class Example: PullListPlugin {
        let lanes = [
            LaneSpec(id: "deploy", label: "Deploy", match: "deploy"),
            LaneSpec(id: "gate", label: "Gate", match: "gate")
        ]
    }
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: url)
    }
    let plugin = Example()
    var lanes = plugin.lanes
    lanes[1].hidden = true
    let settings = SettingsFile(defaults: defaults, workflow: .init(), pools: [], lanes: lanes)
    let local = try settings.restore(defaults: defaults, codespaces: CodespacePools(defaults: defaults),
                                     lanesURL: url, installed: [plugin])
    #expect(local == [lanes[1]])
    #expect(try JSONDecoder().decode([LaneSpec].self, from: Data(contentsOf: url)) == local)
}

@Test @MainActor func invalidSettingsOrFailedWriteLeavePreferencesAlone() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = SettingsFile(defaults: defaults, workflow: .init(), pools: [], lanes: [])
    let json = try #require(JSONSerialization.jsonObject(with: settings.encoded()) as? [String: Any])
    defaults.set("keep", forKey: AgentPrompt.generalKey)
    defaults.set(true, forKey: "autoMode")
    let invalidFields: [String: Any] = [
        "version": 99, "boardColorScheme": "unknown", "agents": [], "lanes": [["id": "one", "label": "One", "match": " "]]
    ]
    for (key, value) in invalidFields {
        var invalid = json
        invalid[key] = value
        let data = try JSONSerialization.data(withJSONObject: invalid)
        #expect(throws: (any Error).self) { try SettingsFile.read(data) }
    }
    let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    #expect(throws: CocoaError.self) {
        try settings.restore(defaults: defaults, codespaces: CodespacePools(defaults: defaults),
                             lanesURL: missing.appendingPathComponent("lanes.json"))
    }
    #expect(defaults.string(forKey: AgentPrompt.generalKey) == "keep")
    #expect(defaults.bool(forKey: "autoMode"))
    #expect(defaults.data(forKey: "codespacePools") == nil)
}
