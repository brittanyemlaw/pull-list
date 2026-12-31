import Foundation

/// Where an agent job runs.
enum AgentEnvironment: String, CaseIterable, Identifiable, Codable, Sendable {
    case cloud, app, cli, codespace

    var id: String { rawValue }

    var label: String {
        switch self {
        case .cloud: return "Cloud agent"
        case .app: return "Copilot app"
        case .cli: return "This Mac (Copilot CLI)"
        case .codespace: return "Codespace (Copilot CLI)"
        }
    }
}

extension AgentKind {
    var title: String {
        switch self {
        case .autofix: return "Autofix"
        case .fixhelp: return "Fixhelp"
        case .plan: return "Plan"
        case .build: return "Build"
        case .adr: return "Draft ADR"
        case .test: return "Codespace test"
        case .chat: return "Ask Copilot"
        case .focus: return "Focus"
        case .watch: return "Watch"
        }
    }

    var symbol: String {
        switch self {
        case .autofix: return "wand.and.stars"
        case .fixhelp: return "checklist"
        case .plan: return "list.bullet.clipboard"
        case .build: return "hammer"
        case .adr: return "doc.text"
        case .test: return "shippingbox"
        case .chat: return "bubble.left.and.bubble.right"
        case .focus: return "scope"
        case .watch: return "waveform.path.ecg"
        }
    }

    /// Why this agent can't run in an environment yet, or nil if it can.
    func unsupported(in environment: AgentEnvironment) -> String? {
        switch (self, environment) {
        case (.watch, .app), (.watch, .cloud):
            return "Watch requires Copilot CLI with restricted tools."
        case (.focus, .app), (.focus, .cloud):
            return "Focus needs Copilot CLI to return a choice without using tools."
        case (.autofix, .app), (.fixhelp, .app):
            return "Pull List can't read findings back from a Copilot app project yet."
        case (.test, .cloud):
            return "The cloud agent can't reach your codespaces."
        case (.test, .app):
            return "Pull List can't hand a Copilot app project a codespace or read its result yet."
        case (.chat, .cloud):
            return "Cloud tasks can't hold a conversation; each message would be a new task."
        case (.chat, .app):
            return "Open the pull request in the Copilot app to chat there."
        case (.test, .codespace):
            return "The test agent runs on this Mac and connects to a test Codespace over SSH."
        default:
            return nil
        }
    }

    var environments: [AgentEnvironment] { AgentEnvironment.allCases.filter { unsupported(in: $0) == nil } }

    /// Whether this agent uses extra repos beyond the item's own.
    var usesExtraRepos: Bool { self == .plan || self == .build || self == .adr }

    /// What the agent can reach and change in an environment.
    func access(in environment: AgentEnvironment) -> String {
        if self == .watch { return "Reads rollout evidence with approved tools only. A Codespace may start and incur charges. Runs on this Mac if the repositories don't share an agent group." }
        if self == .adr { return AgentKind.build.access(in: environment) + " It writes an ADR from the plan rather than the implementation." }
        if self == .focus { return "Uses the scoped board summary without tools or repository checkouts. A Codespace can start automatically and incur charges." }
        switch (self, environment) {
        case (.autofix, .cloud), (.fixhelp, .cloud):
            return "A cloud agent task on the pull request's branch. It can only see and change that repo, and it pushes to the branch. Pull List resolves threads and edits the description for it."
        case (.autofix, .cli):
            return "A worktree of the pull request's branch on this Mac, with your git and gh access. It can commit, push the branch and comment; force-push, merge, close, ready, pr edit and pr create are denied."
        case (.fixhelp, .cli):
            return "Same as autofix on this Mac, except the first round is review only: commit, push, comments, reviews and gh api are denied too."
        case (.plan, .cloud), (.build, .cloud):
            return "A cloud agent task started from the default branch. It can only see the item's repo\(self == .build ? ", and opens a pull request there" : "")."
        case (.plan, .app), (.build, .app):
            return "A new Copilot app project with the item's repo plus your extra repos, running on this Mac with your own access. The app chooses the model."
        case (.plan, .cli):
            return "Read-only worktrees of the default branch of the item's repo plus your extra repos. Commit, push, comments, edits, pr create and gh api are denied."
        case (.build, .cli):
            return "Fresh worktrees on a new branch in the item's repo plus your extra repos. It can commit, push that branch and open draft pull requests."
        case (.test, .cli):
            return "A fresh scratch folder on this Mac and a Codespace from the matching test group. Commit, push, pr and issue commands, gh api, and creating or deleting Codespaces are denied."
        case (.plan, .codespace):
            return "Read-only worktrees of the default branch of the item's repo plus your extra repos, in the matching agent group. The agent uses the Codespace's GitHub access. Commit, push, comments, edits, pr create and gh api are denied."
        case (.autofix, .codespace):
            return "A worktree of the pull request's branch in the matching agent group, using the Codespace's GitHub access. It can commit, push the branch and comment; force-push, merge, close, ready, pr edit and pr create are denied. If the Codespace can't push to the pull request's repo, the run goes to this Mac instead and says so."
        case (.fixhelp, .codespace):
            return "Same as autofix in the codespace, except the first round is review only: commit, push, comments, reviews and gh api are denied too, so it works for any repo."
        case (.build, .codespace):
            return "Fresh worktrees on a new branch in the matching agent group. It commits, pushes and opens draft pull requests in the repos the Codespace can push to; for extra repos it can only read, it describes the changes in the pull request instead. If it can't push to the issue's own repo, the build runs on this Mac and says so."
        case (.chat, .codespace):
            return "A checkout of the pull request's branch (or the default branch for issues) in the matching agent group, using the Codespace's GitHub access. A conversation stays where it started. Force-push, merge, close and issue close are denied."
        case (.chat, .cli):
            return "A checkout of the pull request's branch (or the default branch for issues) on this Mac, with your git and gh access. Force-push, merge, close and issue close are denied."
        default:
            return ""
        }
    }
}

/// One agent run, resolved from that agent's settings.
struct AgentJob: Sendable {
    let kind: AgentKind
    let environment: AgentEnvironment
    let model: String?
    let extraRepos: [String]
}

struct ExtraRepositories {
    var repos: [String] = []
    var invalid: [String] = []

    init(_ text: String) {
        var seen: Set<String> = []
        for token in text.split(whereSeparator: { $0 == "," || $0.isWhitespace }) {
            let repo = String(token)
            guard let target = RepositoryScope(repository: repo) else {
                invalid.append(repo)
                continue
            }
            if seen.insert(target.rawValue).inserted { repos.append(repo) }
        }
    }
}

@MainActor
enum AgentDispatch {
    static let legacyLocationKey = "agentPlanLocation"
    static let legacyReposKey = "agentPlanExtraRepos"

    static func environmentKey(_ kind: AgentKind) -> String { "agent.\(kind.rawValue).environment" }
    static func modelKey(_ kind: AgentKind) -> String { "agent.\(kind.rawValue).model" }
    static func reposKey(_ kind: AgentKind) -> String { "agent.\(kind.rawValue).extraRepos" }
    static func repoOverridesKey(_ kind: AgentKind) -> String { "\(reposKey(kind)).overrides" }

    static func job(_ kind: AgentKind, for repo: String, pools: [CodespacePool]) -> AgentJob {
        AgentJob(kind: kind, environment: environment(for: kind, repo: repo, pools: pools),
                 model: model(for: kind), extraRepos: extraRepos(for: kind, repo: repo))
    }

    static func environment(for kind: AgentKind, repo: String, pools: [CodespacePool],
                            defaults: UserDefaults = .standard) -> AgentEnvironment {
        let preferred = environment(for: kind, defaults: defaults)
        if preferred == .codespace, CodespacePool.match(repo, role: .agents, in: pools) == nil { return .cli }
        return preferred
    }

    static func environment(for kind: AgentKind, defaults: UserDefaults = .standard) -> AgentEnvironment {
        let saved = defaults.string(forKey: environmentKey(kind)).flatMap(AgentEnvironment.init(rawValue:))
        let chosen = saved ?? legacyEnvironment(for: kind, defaults: defaults)
        return kind.unsupported(in: chosen) == nil ? chosen : kind.environments.first ?? .cli
    }

    /// The agent's own model, or the default model when it doesn't have one.
    static func model(for kind: AgentKind, defaults: UserDefaults = .standard) -> String? {
        let saved = defaults.string(forKey: modelKey(kind)) ?? ""
        if !saved.isEmpty { return saved }
        let fallback = defaults.string(forKey: AgentClient.modelKey) ?? ""
        return fallback.isEmpty ? nil : fallback
    }

    static func repoOverrides(for kind: AgentKind, defaults: UserDefaults = .standard) -> [String: String] {
        defaults.dictionary(forKey: repoOverridesKey(kind)) as? [String: String] ?? [:]
    }

    static func extraRepos(for kind: AgentKind, repo: String, defaults: UserDefaults = .standard) -> [String] {
        guard kind.usesExtraRepos, let target = RepositoryScope(repository: repo) else { return [] }
        let rules = repoOverrides(for: kind, defaults: defaults).compactMap { key, value in
            RepositoryScope(rawValue: key).map { (scope: $0, repos: value) }
        }
        let match = RepositoryScope.bestMatch(for: repo, in: rules, scope: \.scope)
        let text = match?.repos ?? defaults.string(forKey: reposKey(kind)) ?? ""
        return ExtraRepositories(text).repos.filter { $0.lowercased() != target.rawValue }
    }

    /// Copies the old single "run agents on" choice and extra repos into each agent's own settings, once.
    static func migrate() {
        let defaults = UserDefaults.standard
        if defaults.string(forKey: environmentKey(.adr)) == nil, let build = defaults.string(forKey: environmentKey(.build)) {
            defaults.set(build, forKey: environmentKey(.adr))
            if let repos = defaults.string(forKey: reposKey(.build)) { defaults.set(repos, forKey: reposKey(.adr)) }
            if let model = defaults.string(forKey: modelKey(.build)) { defaults.set(model, forKey: modelKey(.adr)) }
        }
        for kind in AgentKind.allCases where defaults.string(forKey: environmentKey(kind)) == nil {
            defaults.set(legacyEnvironment(for: kind).rawValue, forKey: environmentKey(kind))
            if kind.usesExtraRepos, let repos = defaults.string(forKey: legacyReposKey) {
                defaults.set(repos, forKey: reposKey(kind))
            }
        }
    }

    private static func legacyEnvironment(for kind: AgentKind, defaults: UserDefaults = .standard) -> AgentEnvironment {
        let old = AgentEnvironment(rawValue: defaults.string(forKey: legacyLocationKey) ?? "") ?? .cloud
        switch kind {
        case .plan, .build, .adr: return old
        case .autofix, .fixhelp: return old == .cli ? .cli : .cloud
        case .test, .chat, .focus, .watch: return .cli
        }
    }
}
