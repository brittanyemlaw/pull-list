import SwiftUI

struct NewIssueSheet: View {
    let state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var repository = ""
    @State private var title = ""
    @State private var description = ""
    @State private var assignToMe = true
    @State private var submitting = false
    @State private var errorMessage: String?
    @State private var created: GitHubClient.CreatedIssue?

    private var draft: GitHubClient.NewIssue? {
        GitHubClient.NewIssue(repository: repository, title: title, body: description, assignToMe: assignToMe)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let created {
                Text("Issue created").font(.title2.weight(.semibold))
                Link(created.reference, destination: created.url)
                if assignToMe && !created.assignedToMe {
                    Text("GitHub didn't assign this issue to you, so it may not appear on your board.")
                        .foregroundStyle(.orange)
                }
                HStack {
                    Spacer()
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            } else {
                Text("New Issue").font(.title2.weight(.semibold))
                RepositoryField(repository: $repository, suggestions: state.issueRepositorySuggestions)
                TextField("Title", text: $title)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Description (optional)").foregroundStyle(.secondary)
                    TextEditor(text: $description)
                        .accessibilityLabel("Description")
                        .frame(height: 110)
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.3)))
                }
                Toggle("Assign to me", isOn: $assignToMe)
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(.red).textSelection(.enabled)
                }
                HStack {
                    if submitting { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Create Issue") {
                        guard let draft, !submitting else { return }
                        submitting = true
                        Task { await submit(draft) }
                    }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(draft == nil || !state.signedIn)
                }
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(20)
        .frame(width: 420)
        .disabled(submitting)
        .interactiveDismissDisabled(submitting)
    }

    private func submit(_ draft: GitHubClient.NewIssue) async {
        errorMessage = nil
        defer { submitting = false }
        do {
            created = try await GitHubClient.createIssue(draft)
            Task { await state.refresh() }
        } catch is SignedOut {
            state.signOut()
            errorMessage = "Sign in to GitHub again to create an issue."
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct RepositoryField: NSViewRepresentable {
    @Binding var repository: String
    let suggestions: [String]

    func makeCoordinator() -> Coordinator {
        Coordinator(repository: $repository)
    }

    func makeNSView(context: Context) -> NSComboBox {
        let field = NSComboBox()
        field.placeholderString = "Repository (owner/repo)"
        field.setAccessibilityLabel("Repository")
        field.isEditable = true
        field.completes = true
        field.delegate = context.coordinator
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSComboBox, context: Context) {
        field.isEnabled = context.environment.isEnabled
        if field.objectValues as? [String] != suggestions {
            field.removeAllItems()
            field.addItems(withObjectValues: suggestions)
        }
        if field.stringValue != repository {
            field.stringValue = repository
        }
    }

    @MainActor final class Coordinator: NSObject, NSComboBoxDelegate {
        let repository: Binding<String>

        init(repository: Binding<String>) {
            self.repository = repository
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSComboBox else { return }
            repository.wrappedValue = field.stringValue
        }

        func comboBoxSelectionDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSComboBox, field.indexOfSelectedItem >= 0,
                  let selection = field.objectValueOfSelectedItem as? String else { return }
            repository.wrappedValue = selection
        }
    }
}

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
        guard pr.reviewAccount == nil || kind == .chat else { return }
        sheet = SheetRequest(kind: kind, key: kind == .chat ? pr.chatKey : pr.key)
    }

    func canPresent(_ kind: DetailSheet, for pr: WorkItem) -> Bool {
        if pr.reviewAccount != nil { return kind == .chat && canChat(pr) }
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
        if let pr = state.pullRequests.first(where: { $0.key == request.key }) ?? state.reviews.chatItem(key: request.key),
           state.canPresent(request.kind, for: pr) {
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
    var chip: ChipColors {
        ChipColors(color, accent: rgb.map { Color(nsColor: Self.sRGB($0.accent)) })
    }

    private static func sRGB(_ value: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(value >> 16) / 255,
                green: CGFloat((value >> 8) & 255) / 255,
                blue: CGFloat(value & 255) / 255, alpha: 1)
    }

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
        default:
            guard let rgb else { preconditionFailure("Missing board color for \(self)") }
            return Color(nsColor: NSColor(name: nil) { appearance in
                let value = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? rgb.dark : rgb.light
                return Self.sRGB(value)
            })
        }
    }
}
