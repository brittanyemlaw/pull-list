import Foundation

struct SettingsFile: Codable {
    struct Agent: Codable {
        let kind: AgentKind
        let environment: AgentEnvironment
        let model: String
        let prompt: String
        let extraRepos: String
        let overrides: [String: String]
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    var version = 1
    let defaultModel: String
    let clonesFolder: String
    let generalPrompt: String?
    let workflow: WorkflowPreferences
    let focusScope: RepositoryScope?
    let focusEnabled: Bool?
    let emojiScope: RepositoryScope?
    let suggestEmoji: Bool?
    let agents: [Agent]
    let pools: [CodespacePool]
    let lanes: [LaneSpec]
    let disabledPlugins: [String]
    let testsDisabledRepos: [String]
    let sortMode: SortMode
    let boardColorScheme: BoardColorScheme?
    let redacted: Bool

    @MainActor
    init(defaults: UserDefaults, workflow: WorkflowPreferences, pools: [CodespacePool], lanes: [LaneSpec]) {
        defaultModel = defaults.string(forKey: AgentClient.modelKey) ?? ""
        clonesFolder = defaults.string(forKey: CLIRunner.clonesKey) ?? ""
        generalPrompt = defaults.string(forKey: AgentPrompt.generalKey)
        self.workflow = workflow
        focusScope = RepositoryScope(rawValue: defaults.string(forKey: FocusRequest.scopeKey) ?? "*")
        focusEnabled = defaults.bool(forKey: FocusRequest.enabledKey)
        emojiScope = RepositoryScope(rawValue: defaults.string(forKey: EmojiBoard.scopeKey) ?? "*")
        suggestEmoji = defaults.bool(forKey: EmojiBoard.enabledKey)
        self.pools = pools
        self.lanes = lanes
        disabledPlugins = defaults.stringArray(forKey: "disabledPlugins") ?? []
        testsDisabledRepos = defaults.stringArray(forKey: "testsDisabledRepos") ?? []
        sortMode = defaults.string(forKey: "sortMode").flatMap(SortMode.init(rawValue:)) ?? .custom
        redacted = defaults.bool(forKey: "redacted")
        boardColorScheme = .load(from: defaults)
        agents = AgentKind.allCases.map { kind in
            Agent(kind: kind, environment: AgentDispatch.environment(for: kind, defaults: defaults),
                  model: defaults.string(forKey: AgentDispatch.modelKey(kind)) ?? "",
                  prompt: defaults.string(forKey: AgentPrompt.key(kind)) ?? "",
                  extraRepos: kind.usesExtraRepos ? defaults.string(forKey: AgentDispatch.reposKey(kind)) ?? "" : "",
                  overrides: kind.usesExtraRepos ? AgentDispatch.repoOverrides(for: kind, defaults: defaults) : [:])
        }
    }

    static func read(_ data: Data) throws -> Self {
        let settings: Self
        do {
            settings = try JSONDecoder().decode(Self.self, from: data)
        } catch is DecodingError {
            throw Failure(message: "Choose a complete Pull List settings JSON file. For check lanes only, use Workflow.")
        }
        try settings.validate()
        return settings
    }

    func encoded() throws -> Data {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    private func validate() throws {
        guard version == 1 else { throw Failure(message: "Unsupported settings version: \(version).") }
        var expected = Set(AgentKind.allCases)
        if focusScope == nil && focusEnabled == nil { expected.remove(.focus) }
        if emojiScope == nil && suggestEmoji == nil { expected.remove(.emoji) }
        guard agents.count == expected.count, Set(agents.map(\.kind)) == expected,
              (emojiScope == nil) == (suggestEmoji == nil),
              (focusScope == nil) == (focusEnabled == nil) else {
            throw Failure(message: "Settings must include each agent exactly once.")
        }
        for agent in agents {
            if let reason = agent.kind.unsupported(in: agent.environment) { throw Failure(message: reason) }
            guard agent.overrides.keys.allSatisfy({ $0 != "*" && RepositoryScope(rawValue: $0)?.rawValue == $0 }),
                  ExtraRepositories(agent.extraRepos).invalid.isEmpty,
                  agent.overrides.values.allSatisfy({ ExtraRepositories($0).invalid.isEmpty }) else {
                throw Failure(message: "Check the extra repositories and overrides for \(agent.kind.title).")
            }
        }
        guard testsDisabledRepos.allSatisfy({ RepositoryScope(repository: $0) != nil }) else {
            throw Failure(message: "Invalid repository in the list of disabled Codespace tests.")
        }
        guard Set(pools.map(\.id)).count == pools.count else {
            throw Failure(message: "Each Codespace group must have a unique ID.")
        }
        for pool in pools {
            let checked: CodespacePool
            do { checked = try PoolDraft(pool).pool() }
            catch {
                throw Failure(message: error.message)
            }
            guard checked.source == pool.source, checked.reservation == pool.reservation || pool.reservation == .shared else {
                throw Failure(message: "Invalid Codespace group for \(pool.scope.rawValue).")
            }
            if let conflict = pool.conflict(in: pools) { throw Failure(message: conflict) }
        }
        try CheckLaneImport.validateConfiguration(lanes)
    }

    @MainActor
    func restore(defaults: UserDefaults, codespaces: CodespacePools, lanesURL: URL,
                 installed: [any PullListPlugin] = []) throws -> [LaneSpec] {
        try validate()
        let poolData = try JSONEncoder().encode(pools)
        // Keep matching plugin lanes under the plugin toggle rather than pinning local copies.
        let provided = Set(installed.filter { !disabledPlugins.contains($0.id) }.flatMap(\.lanes))
        let localLanes = lanes.filter { !provided.contains($0) }
        // Finish all fallible file work before changing any live preference.
        try CheckLaneImport.replace(localLanes, at: lanesURL)
        defaults.set(false, forKey: "autoMode")
        defaults.set(false, forKey: WebServer.enabledKey)
        defaults.set(defaultModel, forKey: AgentClient.modelKey)
        defaults.set(clonesFolder, forKey: CLIRunner.clonesKey)
        defaults.set(generalPrompt, forKey: AgentPrompt.generalKey)
        defaults.set(disabledPlugins, forKey: "disabledPlugins")
        defaults.set(testsDisabledRepos.map { $0.lowercased() }, forKey: "testsDisabledRepos")
        defaults.set(sortMode.rawValue, forKey: "sortMode")
        defaults.set(redacted, forKey: "redacted")
        defaults.set((boardColorScheme ?? .interactionBased).rawValue, forKey: BoardColorScheme.key)
        workflow.save(to: defaults)
        codespaces.store(pools, encoded: poolData)
        defaults.set(focusEnabled ?? false, forKey: FocusRequest.enabledKey)
        defaults.set(focusScope?.rawValue ?? "*", forKey: FocusRequest.scopeKey)
        defaults.set(suggestEmoji ?? false, forKey: EmojiBoard.enabledKey)
        defaults.set(emojiScope?.rawValue ?? "*", forKey: EmojiBoard.scopeKey)
        if emojiScope == nil {
            defaults.removeObject(forKey: AgentDispatch.environmentKey(.emoji))
            defaults.removeObject(forKey: AgentDispatch.modelKey(.emoji))
            defaults.removeObject(forKey: AgentPrompt.key(.emoji))
        }
        if focusScope == nil {
            defaults.removeObject(forKey: AgentDispatch.environmentKey(.focus))
            defaults.removeObject(forKey: AgentDispatch.modelKey(.focus))
            defaults.removeObject(forKey: AgentPrompt.key(.focus))
        }
        for agent in agents {
            defaults.set(agent.environment.rawValue, forKey: AgentDispatch.environmentKey(agent.kind))
            defaults.set(agent.model, forKey: AgentDispatch.modelKey(agent.kind))
            defaults.set(agent.prompt, forKey: AgentPrompt.key(agent.kind))
            if agent.kind.usesExtraRepos {
                defaults.set(agent.extraRepos, forKey: AgentDispatch.reposKey(agent.kind))
                defaults.set(agent.overrides, forKey: AgentDispatch.repoOverridesKey(agent.kind))
            }
        }
        return localLanes
    }
}
