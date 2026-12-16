import SwiftUI

struct EmojiPicker: View {
    let recents: [String]
    let current: String
    let onPick: (String) -> Void
    let onClear: () -> Void

    @State private var search = ""
    private let columns = Array(repeating: GridItem(.fixed(30), spacing: 4), count: 10)

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("search", text: $search)
                .textFieldStyle(.roundedBorder)

            if !recents.isEmpty && search.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    sectionLabel("recent", symbol: "clock")
                    LazyVGrid(columns: columns, spacing: 4) {
                        ForEach(recents, id: \.self) { cell($0) }
                    }
                }
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10, pinnedViews: .sectionHeaders) {
                    if search.isEmpty {
                        ForEach(EmojiCatalog.groups) { group in
                            Section {
                                LazyVGrid(columns: columns, spacing: 4) {
                                    ForEach(group.emoji) { cell($0.character) }
                                }
                            } header: {
                                sectionLabel(group.id, symbol: group.symbol)
                                    .background(.regularMaterial)
                            }
                        }
                    } else {
                        let results = EmojiCatalog.search(search)
                        if results.isEmpty {
                            Text("no matches")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 8)
                        } else {
                            LazyVGrid(columns: columns, spacing: 4) {
                                ForEach(results) { cell($0.character) }
                            }
                        }
                    }
                }
            }
            .frame(height: 260)

            Divider()

            Button("clear emoji", role: .destructive, action: onClear)
                .buttonStyle(.link)
                .disabled(current.isEmpty)
        }
        .padding(12)
        .frame(width: 360)
    }

    private func sectionLabel(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func cell(_ emoji: String) -> some View {
        Button { onPick(emoji) } label: {
            Text(emoji)
                .font(.system(size: 20))
                .frame(width: 30, height: 30)
                .background(
                    emoji == current ? Color.accentColor.opacity(0.25) : .clear,
                    in: RoundedRectangle(cornerRadius: 6)
                )
        }
        .buttonStyle(.plain)
        .help(emoji)
    }
}
