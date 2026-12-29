import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SettingsTransferView: View {
    let state: AppState
    @State private var choosingFile = false
    @State private var preview: Preview?
    @State private var message: String?
    @State private var failure: String?

    private struct Preview: Identifiable {
        let id = UUID()
        let settings: SettingsFile
        let json: String
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Transfer settings").font(.headline)
            Text("The JSON file can contain private prompts, paths, links and repository names. It excludes sign-in, Auto, web settings and work history.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Button("Import Settings…") {
                    message = nil
                    failure = nil
                    choosingFile = true
                }
                Button("Export Settings…", action: exportSettings)
            }
            if let message { Text(message).font(.callout) }
            if let failure { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.json]) { result in
            do {
                let url = try result.get()
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                let settings = try SettingsFile.read(Data(contentsOf: url))
                preview = Preview(settings: settings, json: String(decoding: try settings.encoded(), as: UTF8.self))
            } catch {
                failure = error.localizedDescription
            }
        }
        .sheet(item: $preview) { proposal in
            VStack(alignment: .leading, spacing: 12) {
                Text("Replace settings?").font(.title2.bold())
                Text("This replaces General, Workflow, board preferences, plugin choices, agent settings, Codespace groups and check lanes. Auto and web access will turn off.")
                Text("Only import a file you trust. Prompts can direct agents to change code. Enabled groups allow background checks and automatic Codespace rotation.")
                Text("\(proposal.settings.agents.count) agents · \(proposal.settings.pools.count) groups · \(proposal.settings.lanes.count) check lanes").bold()
                ScrollView {
                    Text(verbatim: proposal.json)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    if state.isLoading || state.codespaces.checking {
                        Text("Waiting for refresh…").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Cancel") { preview = nil }.keyboardShortcut(.cancelAction)
                    Button("Replace Settings", role: .destructive) {
                        do {
                            try state.importSettings(proposal.settings)
                            message = "Settings imported. Auto and web access are off."
                        } catch {
                            failure = error.localizedDescription
                        }
                        preview = nil
                    }
                    .disabled(state.isLoading || state.codespaces.checking)
                }
            }
            .padding(20)
            .frame(width: 580, height: 500)
        }
    }

    private func exportSettings() {
        message = nil
        failure = nil
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "pull-list-settings.json"
        panel.prompt = "Export"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try state.exportSettings().write(to: url, options: .atomic)
            message = "Exported settings to \(url.lastPathComponent)."
        } catch {
            failure = error.localizedDescription
        }
    }
}
