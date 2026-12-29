import Foundation

/// Web control rule: the phone can't send free text to agents that run on this Mac, or turn Auto on. Where an agent runs comes from the Mac's own settings, never from the request.
extension AppState {
    nonisolated static let macTextRefusal = "Text input to agents on this Mac is only available on the Mac."
    nonisolated static let autoOnRefusal = "Turning Auto on is only available on the Mac."

    /// A past successful push doesn't guarantee the next Codespace can push. Treat any possible Mac fallback as local.
    func agentOnMac(_ kind: AgentKind, _ pr: WorkItem) -> Bool {
        switch AgentDispatch.environment(for: kind, defaults: boardDefaults ?? .standard) {
        case .cli, .app:
            return true
        case .cloud:
            return false
        case .codespace:
            guard kind.isFix || kind == .build || kind == .adr else { return false }
            return CodespacePool.match(pr.repo, role: .agents, in: codespaces.pools)?.neverFallBack != true
        }
    }

    /// A conversation stays where it started; a new one goes where Ask Copilot is set to run.
    func chatOnMac(_ pr: WorkItem) -> Bool {
        if let chat = chats[pr.key], chat.sessionID != nil { return chat.codespace == nil }
        return agentOnMac(.chat, pr)
    }

    /// The agent free text from a results panel would reach.
    func panelTextOnMac(_ pr: WorkItem, command: String) -> Bool {
        if ["send", "stopChat", "newChat", "doneChat"].contains(command) { return chatOnMac(pr) }
        return agentOnMac(roundAgent(for: pr, continuing: true), pr)
    }

    /// Autofix notes feed every later autofix and fixhelp run on the pull request.
    func notesOnMac(_ pr: WorkItem) -> Bool {
        agentOnMac(.autofix, pr) || agentOnMac(.fixhelp, pr)
    }

    /// Auto may start any agent, so it can be turned on from the web only when none of them could run on this Mac.
    var webCanTurnAutoOn: Bool {
        AgentKind.allCases.filter { $0 != .focus }.allSatisfy { kind in
            switch AgentDispatch.environment(for: kind, defaults: boardDefaults ?? .standard) {
            case .cli, .app: return false
            case .cloud: return true
            case .codespace: return !kind.isFix && kind != .build && kind != .adr
            }
        }
    }

    /// Whether any of these form fields carries text.
    nonisolated static func carriesText(_ fields: [String: String]) -> Bool {
        fields.contains { key, value in
            (key == "text" || key == "notes" || key.hasPrefix("t_") || key.hasPrefix("a_"))
                && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
}
