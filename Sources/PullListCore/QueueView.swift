import SwiftUI

struct QueueView: View {
    let state: AppState
    @State private var target: String?
    @State private var stale = false

    var body: some View {
        let queue = state.workQueue
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if stale { Text("The queue changed. Try moving the test again.").foregroundStyle(.secondary) }
                section("Waiting tests", queue.waiting, revision: queue.revision)
                section("Running tests", queue.running)
                section("Pending CI reruns", queue.reruns)
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func section(_ title: String, _ rows: [WorkQueue.Row], revision: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            if rows.isEmpty { Text("None").foregroundStyle(.secondary) }
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                if let revision {
                    HStack {
                        Image(systemName: "line.3.horizontal")
                            .frame(width: 28, height: 32).contentShape(Rectangle())
                            .draggable("\(revision):\(index)")
                            .help("Drag to another waiting test")
                        summary(row)
                        Spacer()
                        Button("Move up", systemImage: "arrow.up") {
                            stale = !state.moveTest(from: index, to: index - 1, revision: revision)
                        }.disabled(index == 0)
                        Button("Move down", systemImage: "arrow.down") {
                            stale = !state.moveTest(from: index, to: index + 1, revision: revision)
                        }.disabled(index == rows.count - 1)
                    }
                    .labelStyle(.iconOnly)
                    .background(target == row.id ? Color.accentColor.opacity(0.15) : Color.clear)
                    .contentShape(Rectangle())
                    .dropDestination(for: String.self) { items, _ in
                        guard let value = items.first, value.hasPrefix("\(revision):"),
                              let from = Int(value.dropFirst(revision.count + 1)), from != index else { return false }
                        stale = !state.moveTest(from: from, to: index, revision: revision)
                        return !stale
                    } isTargeted: { over in
                        if over { target = row.id } else if target == row.id { target = nil }
                    }
                } else {
                    summary(row)
                }
                Divider()
            }
        }
    }

    private func summary(_ row: WorkQueue.Row) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let pr = row.pr {
                Button { state.present(.test, for: pr) } label: { Text(verbatim: row.title) }
                    .buttonStyle(.link)
            } else {
                Text(verbatim: row.title)
            }
            HStack {
                Text(row.since, style: .timer).monospacedDigit().fixedSize()
                Text(verbatim: row.detail)
            }
            .foregroundStyle(.secondary)
        }
    }
}
