import SwiftUI

struct RolloutGroup: Identifiable {
    let id: String
    let name: String
    let account: String
    let watch: WatchWindow?
    let rows: [RolloutRow]

    static func group(_ rows: [RolloutRow]) -> [Self] {
        Dictionary(grouping: rows, by: \.batchID).values.compactMap { group -> Self? in
            guard let row = group.first else { return nil }
            return Self(id: row.batchID, name: row.batchName, account: row.account, watch: row.watch, rows: group)
        }.sorted { ($0.id == "default" ? 0 : 1, $0.name, $0.id) < ($1.id == "default" ? 0 : 1, $1.name, $1.id) }
    }

    var controls: [WatchAction] {
        guard let watch else { return [.start] }
        return watch.active ? [.stop, .extend, .restart] : [.restart]
    }
}

extension WatchAction {
    var buttonTitle: String { self == .start ? "Start Watch" : rawValue.capitalized }
}

extension WatchWindow {
    var coverage: String {
        func time(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .shortened) }
        let phase = stopped ? "Stopped" : !active ? "Expired" : started != nil ? "Checking" : "Watching"
        let expiry = stopped ? "" : " · \(active ? "Ends" : "Ended") \(time(end))"
        let evidence = lastCheckStarted.map { " · Findings from \(time($0))" } ?? ""
        return "\(phase)\(expiry) · Last success: \(lastSuccess.map(time) ?? "none") · Missed: \(missed)\(evidence)"
    }
}

extension WatchFinding {
    var watchLabel: String {
        switch status {
        case .healthy: "Healthy"
        case .stalled: "Deployment stalled"
        case .failed: "Deployment failed"
        case .regression: "Regression"
        case .inaccessible: "Evidence inaccessible"
        case .noMetrics: "No metrics"
        case .incomplete: "Incomplete evidence"
        }
    }

    var affected: String { ([key] + flags).joined(separator: " · ") }
    var quiet: Bool { status == .healthy && gaps.isEmpty }
    var productionProblem: Bool { [.failed, .stalled, .regression].contains(status) }
    var evidenceURLs: [URL] {
        evidence.compactMap {
            guard let url = URL(string: $0), url.scheme?.lowercased() == "https", url.host != nil else { return nil }
            return url
        }
    }
}

struct WatchView: View {
    let state: AppState
    let batch: RolloutGroup

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if batch.watch?.needsAttention == true {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                Text(verbatim: Redactor.text(batch.name, state.redacted)).font(.headline)
                Spacer()
                ForEach(batch.controls, id: \.rawValue) { action in
                    Button(action.buttonTitle) {
                        _ = state.controlWatch(action, account: batch.account, batchID: batch.id)
                    }
                }
                .buttonStyle(.bordered)
            }
            if let watch = batch.watch {
                Text(watch.coverage).font(.callout)
                    .foregroundStyle(watch.missed > 0 || !watch.active ? Color.orange : .secondary)
                if let failure = watch.failure {
                    Text("Watch check failed: \(Redactor.text(failure, state.redacted))").foregroundStyle(.orange)
                }
                if let report = watch.report {
                    ForEach(report.findings.indices, id: \.self) { index in
                        finding(report.findings[index])
                    }
                }
            }
        }
        .padding(.vertical, 8)
        .listRowBackground(batch.watch?.needsAttention == true ? Color.orange.opacity(0.1) : Color.clear)
    }

    private func finding(_ result: WatchFinding) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("\(result.watchLabel) · \(Redactor.text(result.affected, state.redacted))")
                .fontWeight(result.quiet ? .regular : .semibold)
                .foregroundStyle(result.quiet ? Color.secondary : result.productionProblem ? .red : .orange)
            Text("Checked: \(Redactor.text(result.checked, state.redacted))")
            if !result.detail.isEmpty { Text(verbatim: Redactor.text(result.detail, state.redacted)) }
            ForEach(result.gaps.indices, id: \.self) { index in
                Text("Gap: \(Redactor.text(result.gaps[index], state.redacted))").foregroundStyle(.orange)
            }
            if !state.redacted {
                ForEach(result.evidenceURLs, id: \.self) { url in
                    Link(url.absoluteString, destination: url)
                }
            }
        }
        .font(result.quiet ? .caption : .callout)
        .foregroundStyle(result.quiet ? Color.secondary : .primary)
    }
}

struct RolloutMenu: View {
    let state: AppState
    let row: RolloutRow
    let batches: [RolloutGroup]
    @State private var naming = false
    @State private var name = ""

    var body: some View {
        Menu("Batch") {
            if row.batchID != "default" && !batches.contains(where: { $0.id == "default" }) {
                Button("Move to Default") { move(to: "default") }
            }
            ForEach(batches.filter { $0.id != row.batchID }) { target in
                Button("Move to \(Redactor.text(target.name, state.redacted))") { move(to: target.id) }
            }
            Button("Move to New Batch…") {
                name = ""
                naming = true
            }
            Divider()
            Button("Remove from Batch") { state.unbatch(row.id, account: row.account) }
        }
        .fixedSize()
        .accessibilityLabel("Batch for \(Redactor.text(row.id, state.redacted))")
        .alert("Move to New Batch", isPresented: $naming) {
            TextField("Batch name", text: $name)
            Button("Cancel", role: .cancel) {}
            Button("Move") { move(to: nil) }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func move(to id: String?) {
        guard state.rolloutAccount == row.account else { return }
        _ = state.moveRollout(row.id, to: id, newName: id == nil ? name : nil)
    }
}
