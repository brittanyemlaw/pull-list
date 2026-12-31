import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct CheckLaneImportView: View {
    let state: AppState
    @State private var choosingFile = false
    @State private var preview: CheckLaneImport?
    @State private var message: String?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Check lanes").font(.headline)
            Text("Share check lanes as JSON. Exports include hidden checks and fallback links from your settings and enabled plugins.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Button("Import Check Lanes…") {
                    message = nil
                    failure = nil
                    choosingFile = true
                }
                Button("Export Check Lanes…", action: exportLanes)
                    .disabled(state.lanes.isEmpty)
            }
            if let message { Text(message).font(.callout) }
            if let failure { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.json]) { result in
            do {
                let url = try result.get()
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                preview = try state.previewLanes(Data(contentsOf: url))
            } catch {
                failure = error.localizedDescription
            }
        }
        .sheet(item: $preview) { proposal in
            VStack(alignment: .leading, spacing: 14) {
                Text("Import check lanes").font(.title2.bold())
                Text("Matching checks across all repositories will no longer count toward CI or block “ready to ship” in Pull List. This does not change GitHub’s merge rules.")
                    .fixedSize(horizontal: false, vertical: true)
                CheckLaneImportPreview(proposal: proposal)
                HStack {
                    if state.isLoading { Text("Waiting for board refresh…").foregroundStyle(.secondary) }
                    Spacer()
                    Button("Cancel") { preview = nil }.keyboardShortcut(.cancelAction)
                    Button("Import") {
                        do {
                            try state.importLanes(proposal)
                            let count = proposal.incoming.count
                            message = count == 1 ? "Imported 1 check lane." : "Imported \(count) check lanes."
                        } catch {
                            failure = error.localizedDescription
                        }
                        preview = nil
                    }
                    .disabled(state.isLoading)
                }
            }
            .padding(20)
            .frame(width: 540, height: 440)
        }
    }

    private func exportLanes() {
        message = nil
        failure = nil
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "check-lanes.json"
        panel.prompt = "Export"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try CheckLaneImport.export(state.lanes, to: url)
            message = "Exported check lanes to \(url.lastPathComponent)."
        } catch {
            failure = error.localizedDescription
        }
    }
}

struct CheckLaneImportPreview: View {
    let proposal: CheckLaneImport

    var body: some View {
        List(proposal.incoming) { lane in
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: "\(lane.label) (\(lane.id))").bold()
                Text("Check name contains: \(lane.match)")
                if lane.hidden == true {
                    Text("Hidden from the board")
                } else if lane.hideOnDraft == true {
                    Text("Hidden on draft PRs")
                } else {
                    Text("Shown as a separate chip")
                }
                if proposal.replaced.contains(lane.id) {
                    Text("Replaces an existing lane").foregroundStyle(.orange)
                }
                if let link = lane.link {
                    Text(verbatim: "Fallback link: \(link)").foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        }
    }
}
