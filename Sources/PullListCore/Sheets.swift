import SwiftUI

enum DetailSheet: String, Sendable, Codable, CaseIterable {
    case agent, test, chat, notes, askAutofix

    var title: String {
        switch self {
        case .agent: return "Copilot agent"
        case .test: return "Codespace test"
        case .chat: return "Ask Copilot"
        case .notes: return "Autofix Notes"
        case .askAutofix: return "Ask Autofix"
        }
    }

    var width: CGFloat {
        switch self {
        case .agent, .chat: return 720
        case .test: return 640
        case .notes, .askAutofix: return 560
        }
    }
}

struct SheetRequest: Identifiable, Equatable, Sendable {
    let kind: DetailSheet
    let key: String
    var id: String { "\(kind.rawValue):\(key)" }
}

extension AppState {
    func present(_ kind: DetailSheet, for pr: WorkItem) {
        sheet = SheetRequest(kind: kind, key: pr.key)
    }

    func canPresent(_ kind: DetailSheet, for pr: WorkItem) -> Bool {
        switch kind {
        case .agent: return agentRuns[pr.key] != nil
        case .test: return codespaceTests[pr.key] != nil
        case .chat, .notes, .askAutofix: return true
        }
    }
}

/// Header, body and button row shared by every detail sheet.
struct SheetScaffold<Content: View, Footer: View>: View {
    let kind: DetailSheet
    let pr: WorkItem
    let state: AppState
    var title: String? = nil
    var badge: String? = nil
    var detail: String? = nil
    var width: CGFloat? = nil
    @ViewBuilder let content: () -> Content
    @ViewBuilder let footer: () -> Footer

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(title ?? kind.title).font(.title2.weight(.semibold))
                    if let badge {
                        Text(badge)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.12), in: Capsule())
                    }
                    Spacer()
                    if let detail {
                        Text(detail).font(.system(size: 13)).foregroundStyle(.secondary)
                    }
                }
                Text(verbatim: state.redacted ? "#****" : "\(pr.repo)#\(pr.number) · \(pr.title)")
                    .font(.system(size: 14))
                    .lineLimit(1)
            }
            content()
            HStack { footer() }
        }
        .padding(20)
        .font(.system(size: 16))
        .frame(width: width ?? kind.width)
    }
}

struct DetailSheetHost: View {
    let request: SheetRequest
    let state: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let pr = state.pullRequests.first(where: { $0.key == request.key }), state.canPresent(request.kind, for: pr) {
            switch request.kind {
            case .agent:
                if let run = state.agentRuns[pr.key] { AgentResults(pr: pr, run: run, state: state) }
            case .test:
                if let test = state.codespaceTests[pr.key] { TestResultsSheet(pr: pr, test: test, state: state) }
            case .chat: ChatSheet(pr: pr, state: state)
            case .notes: AutofixNotesSheet(pr: pr, state: state)
            case .askAutofix: AskAutofixSheet(pr: pr, state: state)
            }
        } else {
            VStack(alignment: .leading, spacing: 14) {
                Text(request.kind.title).font(.title2.weight(.semibold))
                Text("This is no longer in your list, or there's nothing to show for it yet.")
                HStack {
                    Spacer()
                    Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
            .font(.system(size: 16))
            .frame(width: request.kind.width)
        }
    }
}

extension PillDisplay.Tint {
    var color: Color {
        switch self {
        case .red: return .red
        case .orange: return .orange
        case .yellow: return .yellow
        case .green: return .green
        case .mint: return .mint
        case .cyan: return .cyan
        case .teal: return .teal
        case .blue: return .blue
        case .indigo: return .indigo
        case .purple: return .purple
        case .gray: return .secondary
        }
    }
}
