import Foundation

/// Web control rule: the phone can't send free text to agents that run on this computer, or turn Auto on. Where an agent runs comes from the desktop's own settings, never from the request.
extension AppState {
    nonisolated static let desktopTextRefusal = "Text input to agents on this computer is only available on the desktop."
    nonisolated static let autoOnRefusal = "Turning Auto on is only available on the desktop."

    /// A past successful push doesn't guarantee the next Codespace can push. Treat any possible local fallback as local.
    func agentOnDesktop(_ kind: AgentKind, _ pr: WorkItem) -> Bool {
        switch AgentDispatch.environment(for: kind) {
        case .cli, .app:
            return true
        case .cloud:
            return false
        case .codespace:
            return kind.isFix || kind == .build || kind == .adr
        }
    }

    /// A conversation stays where it started; a new one goes where Ask Copilot is set to run.
    func chatOnDesktop(_ pr: WorkItem) -> Bool {
        if let chat = chats[pr.key], chat.sessionID != nil { return chat.codespace == nil }
        return agentOnDesktop(.chat, pr)
    }

    /// The agent free text from a results panel would reach.
    func panelTextOnDesktop(_ pr: WorkItem, command: String) -> Bool {
        if ["send", "stopChat", "newChat", "doneChat"].contains(command) { return chatOnDesktop(pr) }
        return agentOnDesktop(agentRuns[pr.key]?.kind ?? (pr.isIssue ? .plan : .autofix), pr)
    }

    /// Autofix notes feed every later autofix and fixhelp run on the pull request.
    func notesOnDesktop(_ pr: WorkItem) -> Bool {
        agentOnDesktop(.autofix, pr) || agentOnDesktop(.fixhelp, pr)
    }

    /// Auto may start any agent, so it can be turned on from the web only when none of them could run on this computer.
    var webCanTurnAutoOn: Bool {
        AgentKind.allCases.allSatisfy { kind in
            switch AgentDispatch.environment(for: kind) {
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
