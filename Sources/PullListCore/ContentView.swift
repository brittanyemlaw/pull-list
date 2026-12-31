import SwiftUI

let defaultEmoji = ["🔥", "🧪", "🐛", "🧹", "🚀", "📊", "🔐", "📝", "⚙️", "🩹", "🧩", "⏳"]

struct ContentView: View {
    @Bindable var state: AppState
    @State private var listWidth: CGFloat = .infinity
    @State private var search = ""
    @State private var showingRollout: Bool
    @State private var selectedTab: UUID?
    @State private var editingTab = false
    @State private var renaming = false
    @State private var tabName = ""
    @State private var includeNew = true
    @State private var collapsed: Set<String>
    @State private var viewport = BoardViewport()
    @State private var moveRevision = 0

    init(state: AppState, collapsed: Set<String> = [], showingRollout: Bool = false) {
        self.state = state
        _showingRollout = State(initialValue: showingRollout)
        _collapsed = State(initialValue: collapsed)
    }

    private var searchTerm: String { search.trimmingCharacters(in: .whitespaces) }

    private func toggleGroup(_ id: String) {
        if !collapsed.insert(id).inserted { collapsed.remove(id) }
        UserDefaults.standard.set(Array(collapsed), forKey: "collapsedIssues")
    }

    private var hiddenFocus: Set<String> {
        guard !collapsed.isEmpty, searchTerm.isEmpty, let key = state.focus.key,
              let item = state.pullRequests.first(where: { $0.key == key }) else { return [] }
        return BoardRow.ancestors(of: item.id, in: state.boardRows(in: selectedTab))
            .intersection(collapsed)
    }

    private func disclosure(_ id: String, label: String, containsFocus: Bool) -> some View {
        Button { toggleGroup(id) } label: {
            Image(systemName: collapsed.contains(id) ? "chevron.right" : "chevron.down")
                .font(.caption.bold())
                .overlay(alignment: .topTrailing) {
                    if containsFocus { Circle().fill(.orange).frame(width: 7, height: 7).offset(x: 6, y: -5) }
                }
                .frame(width: 22, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(containsFocus ? "Expand \(label), contains Copilot Focus" : collapsed.contains(id) ? "Expand \(label)" : "Collapse \(label)")
        .help(containsFocus ? "Contains Copilot Focus" : label)
    }

    var body: some View {
        VStack(spacing: 0) {
            if state.signedIn { tabs }
            if showingRollout, state.workflow.rolloutBatching, state.signedIn {
                rollout
            } else {
                BoardHeader(state: state, search: $search, selectedTab: selectedTab, repositoryMenu: repositoryMenu)
                Divider()
                content
            }
        }
        .onChange(of: state.workflow.rolloutBatching && state.signedIn) { _, enabled in
            if !enabled { showingRollout = false }
        }
        .onChange(of: state.boardTab(selectedTab)?.id) { _, id in
            if id == nil {
                editingTab = false
                selectedTab = nil
            }
        }
        .frame(minWidth: 560, minHeight: 420)
        .sheet(item: Binding(get: { state.sheet }, set: { state.sheet = $0 })) { request in
            DetailSheetHost(request: request, state: state)
        }
        .sheet(item: $state.batchEditor) { editor in
            BatchEditorView(state: state, editor: editor)
        }
    }

    private func tabButton(_ title: String, id: UUID? = nil, rollout: Bool = false) -> some View {
        let active = showingRollout == rollout && (rollout || selectedTab == id)
        return Button {
            showingRollout = rollout
            if !rollout { selectedTab = id }
        } label: {
            Text(verbatim: title).fontWeight(active ? .semibold : .regular).lineLimit(1).frame(maxWidth: 190)
        }
        .buttonStyle(.bordered)
        .overlay(alignment: .bottom) {
            if active { Capsule().fill(Color.accentColor).frame(height: 3).offset(y: 4) }
        }
        .accessibilityAddTraits(active ? .isSelected : [])
        .id(rollout ? "rollout" : id?.uuidString ?? "board")
    }

    private var tabs: some View {
        HStack {
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack {
                        tabButton("Board")
                        ForEach(state.boardTabs) { tab in
                            tabButton(Redactor.text(tab.name, state.redacted), id: tab.id)
                        }
                        if state.workflow.rolloutBatching { tabButton("Rollout", rollout: true) }
                    }
                    .padding(4)
                }
                .fixedSize(horizontal: false, vertical: true)
                .onChange(of: showingRollout ? "rollout" : selectedTab?.uuidString ?? "board") { _, id in
                    proxy.scrollTo(id, anchor: .center)
                }
            }
            Button {
                renaming = false
                tabName = ""
                includeNew = state.boardTab(selectedTab)?.includeNew ?? true
                editingTab = true
            } label: {
                Label("New Board Tab", systemImage: "plus.circle").labelStyle(.iconOnly)
            }
            .help("New Board Tab")
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .sheet(isPresented: $editingTab) {
            VStack(alignment: .leading, spacing: 14) {
                Text(renaming ? "Rename Tab" : "New Board Tab").font(.headline)
                if state.redacted {
                    SecureField("Tab name", text: $tabName)
                } else {
                    TextField("Tab name", text: $tabName)
                }
                if !renaming { Toggle("Include new repositories", isOn: $includeNew) }
                HStack {
                    Spacer()
                    Button("Cancel") { editingTab = false }.keyboardShortcut(.cancelAction)
                    Button(renaming ? "Rename" : "Create") {
                        if renaming {
                            if let selectedTab { state.renameTab(selectedTab, to: tabName) }
                        } else {
                            selectedTab = state.createTab(tabName, copying: selectedTab, includeNew: includeNew)
                            showingRollout = false
                        }
                        editingTab = false
                    }
                    .disabled(tabName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
            .frame(width: 320)
        }
    }

    private var rollout: some View {
        let sections = state.rollout?.sections ?? []
        return VStack(spacing: 0) {
            HStack {
                Text("Rollout").font(.headline)
                Spacer()
                Button("New Batch") { state.batchEditor = BatchEditor(revision: state.batchRevision) }
                    .disabled(state.rolloutAccount == nil)
                RefreshButton(state: state)
            }
            .padding(12)
            Divider()
            if let error = state.errorMessage { errorBanner(state.redacted ? "sync failed" : error) }
            if state.rolloutAccount == nil {
                ContentUnavailableView("Waiting for GitHub", systemImage: "arrow.clockwise")
            } else if sections.isEmpty {
                ContentUnavailableView("No active batches", systemImage: "shippingbox",
                                       description: Text("Create a batch or choose Batch for Rollout on an issue."))
            } else {
                List(sections) { section in
                    BatchView(state: state, section: section, choices: sections)
                }
            }
        }
    }
}

private struct BatchEditorView: View {
    let state: AppState
    @State var editor: BatchEditor

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let issue = editor.issue {
                Text("Batch \(Redactor.text(issue.key, state.redacted)) for Rollout").font(.headline)
                if !state.activeBatches.isEmpty {
                    List(state.activeBatches) { batch in
                        Button(Redactor.text(batch.name, state.redacted)) {
                            state.assign(issue.key, to: batch.id, issue: issue)
                        }
                    }
                    .frame(height: 140)
                }
            }
            if state.redacted {
                SecureField("Batch name", text: $editor.name)
            } else {
                TextField("Batch name", text: $editor.name)
            }
            HStack {
                Spacer()
                Button("Cancel") { state.batchEditor = nil }.keyboardShortcut(.cancelAction)
                Button(editor.rename == nil ? "Create Batch" : "Rename Batch") {
                    if let id = editor.rename {
                        state.renameBatch(id, to: editor.name)
                    } else {
                        state.createBatch(editor.name, adding: editor.issue)
                    }
                }
                .disabled(editor.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .disabled(editor.revision != state.batchRevision)
        .padding(20).frame(width: 340)
    }
}

private struct RolloutEditor: View {
    let state: AppState
    let account: String
    let progress: RolloutProgress
    let flag: String
    @State private var input = ""

    var body: some View {
        let name = Redactor.text(flag, state.redacted)
        HStack {
            Text(verbatim: progress.percentages[flag].map { "Last reported: \($0)%" } ?? "Not reported")
                .foregroundStyle(.secondary)
            TextField("0–100", text: $input)
                .frame(width: 70)
                .accessibilityLabel("Percentage for \(name)")
                .onSubmit { save() }
            Text("%")
            Button("Save") { save() }
                .accessibilityLabel("Save percentage for \(name)")
                .disabled(RolloutProgress.percentage(input) == nil)
        }
    }

    private func save() {
        guard RolloutProgress.percentage(input) != nil else { return }
        if state.updateRollout(.record(flag: flag, percentage: input), account: account,
                               batch: progress.id, revision: progress.revision) {
            input = ""
        } else if state.errorMessage == nil {
            state.errorMessage = "Batch changed. Check the rollout and try again."
        }
    }
}

private struct BatchView: View {
    let state: AppState
    let section: RolloutSection
    let choices: [RolloutSection]
    @State private var closing = false

    private func label(_ value: String) -> String { Redactor.text(value, state.redacted) }

    @ViewBuilder private func link(_ key: String, pull: Bool = false) -> some View {
        if let url = RolloutLink(id: key, pull: pull).url {
            Link(label(key), destination: url)
        } else {
            Text(verbatim: label(key))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(verbatim: label(section.name)).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Rename") {
                    state.batchEditor = BatchEditor(revision: state.batchRevision, rename: section.id,
                                                    name: state.redacted ? "" : section.name)
                }
                Button("Close Batch") { closing = true }
                    .confirmationDialog("Close \(label(section.name))?", isPresented: $closing) {
                        Button("Close Batch", role: .destructive) { state.closeBatch(section.id) }
                    } message: { Text("This releases the issues without closing them on GitHub.") }
            }
            if !section.watchControls.isEmpty {
                WatchView(state: state, batch: section)
            }
            if let progress = section.group.progress {
                if let date = progress.confirmedAt {
                    Text("Full rollout confirmed \(date.formatted())")
                } else {
                    Button("Confirm full rollout") {
                        if !state.updateRollout(.confirm, account: section.group.account, batch: section.id, revision: progress.revision),
                           state.errorMessage == nil {
                            state.errorMessage = "Batch changed. Check the rollout and try again."
                        }
                    }
                }
            }
            ForEach(section.flags) { flag in
                Text(verbatim: label(flag.id)).font(.body.monospaced().bold())
                if let progress = section.group.progress {
                    RolloutEditor(state: state, account: section.group.account, progress: progress, flag: flag.id)
                        .id([section.group.account, section.id.uuidString, flag.id])
                }
                if !flag.shared.isEmpty {
                    Text("Also in: \(flag.shared.map(label).joined(separator: ", "))").foregroundStyle(.secondary)
                }
                ForEach(flag.reports) { report in
                    VStack(alignment: .leading) {
                        link(report.id, pull: true)
                        ForEach(report.issues, id: \.self) { issue in
                            HStack { Text("for"); link(issue) }
                        }
                    }
                }
            }
            RolloutPullControls(state: state, group: section.group)
            if section.rows.isEmpty { Text("No issues batched").foregroundStyle(.secondary) }
            ForEach(section.rows) { row in
                Divider()
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        link(row.id)
                        if !row.title.isEmpty { Text(verbatim: Redactor.title(row.title, state.redacted)) }
                        if row.reports.isEmpty { Text("No verified merges") }
                        ForEach(row.exceptions) { report in
                            HStack {
                                link(report.id, pull: true)
                                Text(report.flags == nil ? "Flags not reported" : "No flags needed")
                            }
                        }
                        if !row.verified { Label("Couldn't verify issue", systemImage: "exclamationmark.triangle") }
                    }
                    Spacer()
                    Menu("Manage") {
                        ForEach(choices.filter { $0.id != section.id }) { other in
                            Button("Move to \(label(other.name))") { state.assign(row.id, to: other.id) }
                        }
                        Button("Remove from Batch") { state.assign(row.id, to: nil) }
                    }
                    .fixedSize().accessibilityLabel("Manage \(label(row.id))")
                }
            }
        }
        .padding(.vertical, 8)
    }
}

private struct BoardHeader<RepositoryMenu: View>: View {
    @Bindable var state: AppState
    @Binding var search: String
    let selectedTab: UUID?
    let repositoryMenu: RepositoryMenu
    @State private var showingPlugins = false
    @State private var showingNewIssue = false
    @State private var narrowHeader = false
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            controls
            if separateStatusRow {
                codespaceStatus
                    .padding(.bottom, 8)
            }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width < 900 } action: { narrowHeader = $0 }
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Menu {
                Picker("Sort By", selection: $state.sortMode) {
                    ForEach(SortMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                if narrowHeader {
                    Label("Sorted by \(state.sortMode.label)", systemImage: "arrow.up.arrow.down")
                        .labelStyle(.iconOnly)
                } else {
                    Label("Sorted by \(state.sortMode.label)", systemImage: "arrow.up.arrow.down")
                        .labelStyle(.titleAndIcon)
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Sorted by \(state.sortMode.label)")

            repositoryMenu

            Toggle(isOn: Binding(
                get: { state.unreadOnly(in: selectedTab) },
                set: { state.setUnreadOnly($0, in: selectedTab) }
            )) {
                Label("Unread only", systemImage: state.unreadOnly(in: selectedTab) ? "envelope.badge.fill" : "envelope")
                    .labelStyle(.iconOnly)
            }
            .toggleStyle(.button)
            .help("Unread only: show blue-highlighted rows")
            .disabled(!state.signedIn)

            Toggle(isOn: Binding(
                get: { state.hideRequested(in: selectedTab) },
                set: { state.setHideRequested($0, in: selectedTab) }
            )) {
                Label("Hide Requested", systemImage: state.hideRequested(in: selectedTab) ? "eye.slash.fill" : "eye")
                    .labelStyle(.iconOnly)
            }
            .toggleStyle(.button)
            .help("Hide Requested: hide PRs waiting for team feedback")
            .disabled(!state.signedIn)

            TextField("Search title or number", text: $search, prompt: Text("Title or number"))
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 120, maxWidth: 220)
                .focused($searchFocused)
                .onExitCommand { search = ""; searchFocused = false }
                .background {
                    Button("") { searchFocused = true }
                        .keyboardShortcut("f")
                        .hidden()
                }

            Spacer()

            if !separateStatusRow { codespaceStatus }

            if let refreshed = state.lastRefreshed {
                HStack(spacing: 4) {
                    if state.isShowingCache {
                        Image(systemName: "clock.arrow.circlepath")
                    }
                    Text(freshnessLabel(refreshed))
                }
                .font(.caption)
                .foregroundStyle(state.isShowingCache ? .orange : .secondary)
            }

            ForEach(Array(state.plugins.enumerated()), id: \.offset) { _, plugin in
                if let item = plugin.toolbar() { item }
            }

            Button {
                showingNewIssue = true
            } label: {
                Label("New Issue", systemImage: "plus").labelStyle(.iconOnly)
            }
            .help("New Issue")
            .disabled(!state.signedIn)
            .sheet(isPresented: $showingNewIssue) {
                NewIssueSheet(state: state)
            }

            Button {
                showingPlugins.toggle()
            } label: {
                Image(systemName: "puzzlepiece.extension")
            }
            .help("turn plugins on or off")
            .popover(isPresented: $showingPlugins, arrowEdge: .bottom) {
                PluginSettings(state: state)
            }

            Toggle(isOn: $state.autoMode) {
                Label("Auto", systemImage: state.autoMode ? "bolt.fill" : "bolt.slash")
            }
            .toggleStyle(.button)
            .tint(.orange)
            .help(state.autoMode
                ? "Auto is on: Pull List runs enabled one-click steps for you. Steps that need your approval stay highlighted."
                : "turn on Auto to have Pull List click one-click next steps for you")

            RefreshButton(state: state)
        }
        .padding(12)
    }

    private var separateStatusRow: Bool {
        narrowHeader && state.codespaces.pools.contains { $0.enabled && $0.agents }
    }

    @ViewBuilder
    private var codespaceStatus: some View {
        let tests = state.codespaceUsage
        let agents = state.agentDiskUsage
        if tests != nil || agents != nil {
            HStack(spacing: 12) {
                if let usage = tests {
                    Label("\(usage.inUse)/\(usage.total) codespaces" + (usage.queued > 0 ? " · \(usage.queued) queued" : ""), systemImage: "shippingbox")
                        .foregroundStyle(usage.inUse == usage.total ? .orange : .secondary)
                }
                if let usage = agents {
                    Label(usage.disk.label, systemImage: "internaldrive")
                        .foregroundStyle(usage.disk.isLow ? .orange : .secondary)
                        .help(usage.help)
                        .accessibilityLabel(usage.help)
                }
            }
            .font(.caption)
            .lineLimit(1)
        }
    }

    private func freshnessLabel(_ date: Date) -> String {
        let stamp = date.formatted(date: .omitted, time: .shortened)
        return state.isShowingCache ? "cached \(stamp)" : "synced \(stamp)"
    }
}

extension ContentView {
    private var repositoryMenu: some View {
        let id = selectedTab
        let repositories = state.repositories(in: id)
        let filtered = repositories.contains { !$0.visible }
        return Menu {
            if let tab = state.boardTab(id) {
                Button("Rename Tab…") {
                    renaming = true
                    tabName = state.redacted ? "" : tab.name
                    editingTab = true
                }
                Button("Remove Tab", role: .destructive) { state.removeTab(tab.id) }
                Toggle("Include new repositories", isOn: Binding(
                    get: { tab.includeNew }, set: { state.setIncludeNew($0, in: tab.id) }
                ))
                Divider()
            }
            Button("Show All") { state.showAllRepositories(in: id) }
            Divider()
            ForEach(repositories, id: \.name) { repo in
                Toggle(isOn: Binding(get: { repo.visible }, set: { state.setRepository(repo.name, visible: $0, in: id) })) {
                    Text(verbatim: Redactor.text(repo.name, state.redacted))
                }
            }
            Divider()
            Text("Hiding repositories doesn’t pause Auto.")
        } label: {
            Label(filtered ? "Repositories (filtered)" : "Repositories",
                  systemImage: filtered ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                .labelStyle(.iconOnly)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Filter repositories. Hiding repositories doesn’t pause Auto.")
    }
}

private struct RefreshButton: View {
    let state: AppState

    var body: some View {
        Button {
            Task { await state.refresh() }
        } label: {
            if state.isLoading {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "arrow.clockwise")
            }
        }
        .accessibilityLabel("Refresh")
        .disabled(state.isLoading)
        .keyboardShortcut("r")
    }
}

extension ContentView {
    @ViewBuilder
    private var content: some View {
        if !state.signedIn {
            SignInView(state: state)
        } else if !state.pullRequests.isEmpty {
            let rows = state.boardRows(collapsed: collapsed, search: searchTerm, in: selectedTab)
            let hidden = hiddenFocus
            let companionColumn = rows.contains { row in
                guard case .item(let item, _) = row.content else { return false }
                return state.pill(for: item)?.companion != nil
            }
            let hasGroups = rows.contains { row in
                guard case .item(_, let count) = row.content else { return false }
                return count > 0
            }
            let gutter: CGFloat = searchTerm.isEmpty && hasGroups ? 22 : 0
            let indentWidth: CGFloat = 20
            let pillWidth = ChipMetrics.total(lanes: state.visibleLanes, companion: companionColumn)
            let accessories = Dictionary(uniqueKeysWithValues: rows.compactMap { row -> (String, AnyView)? in
                guard case .item(let item, _) = row.content,
                      let accessory = state.plugins.lazy.compactMap({ $0.accessory(for: item) }).first else { return nil }
                return (row.id, accessory)
            })
            let rowWidth = { (row: BoardRow) in
                listWidth - CGFloat(row.depth) * indentWidth - gutter - (accessories[row.id] == nil ? 0 : 26 + 12)
            }
            let stacked = Set(rows.compactMap { row -> String? in
                guard case .item = row.content else { return nil }
                return ChipMetrics.budget(listWidth: rowWidth(row)) < pillWidth ? row.id : nil
            })
            VStack(spacing: 0) {
                if let error = state.errorMessage {
                    errorBanner(state.redacted ? "sync failed" : error)
                }
                if let error = state.focus.error {
                    HStack {
                        Text(state.redacted ? "Focus failed" : "Focus: \(error)")
                        Button("Retry Focus") { state.updateFocus(state.focusRequest, retry: true) }
                    }
                    .padding(8)
                }
                List {
                    ForEach(rows) { row in
                        let indent = CGFloat(row.depth) * indentWidth
                        switch row.content {
                        case .heading(let title):
                            HStack(spacing: 12) {
                                if searchTerm.isEmpty { disclosure(row.id, label: title, containsFocus: hidden.contains(row.id)) }
                                Text(title)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .accessibilityAddTraits(.isHeader)
                            }
                            .padding(.leading, indent)
                            .moveDisabled(true)
                        case .item(let item, let count):
                            let expandable = count > 0 && searchTerm.isEmpty
                            HStack(spacing: 0) {
                                if expandable { disclosure(row.id, label: "\(count) items", containsFocus: hidden.contains(row.id)) }
                                WorkItemRow(pr: item, state: state, accessory: accessories[row.id], listWidth: rowWidth(row),
                                            inline: !stacked.contains(row.id), companionColumn: companionColumn, childCount: count)
                                    .padding(.leading, expandable ? 0 : gutter)
                                    .background(BoardTableReader(viewport: viewport))
                            }
                            .padding(.leading, indent)
                            .listRowSeparator(.visible)
                        }
                    }
                    .onMove(perform: searchTerm.isEmpty ? {
                        moveRevision += 1
                        state.move(rows, from: $0, to: $1)
                    } : nil)
                }
                .onChange(of: BoardOrder(ids: rows.map(\.id), search: searchTerm, collapsed: collapsed,
                                         sort: state.sortMode, move: moveRevision, stacked: stacked)) { old, new in
                    viewport.preserve(from: old, to: new)
                }
                .overlay {
                    if rows.isEmpty {
                        if state.repositories(in: selectedTab).allSatisfy({ !$0.visible }) {
                            ContentUnavailableView {
                                Label("All repositories hidden", systemImage: "line.3.horizontal.decrease.circle")
                            } actions: {
                                Button("Show All") { state.showAllRepositories(in: selectedTab) }
                            }
                        } else if (state.unreadOnly(in: selectedTab) || state.hideRequested(in: selectedTab)) &&
                                    (searchTerm.isEmpty || state.boardRows(in: selectedTab).isEmpty) {
                            ContentUnavailableView {
                                if state.hideRequested(in: selectedTab) {
                                    Label("No items match these filters", systemImage: "eye.slash")
                                } else {
                                    Label("No unread items in visible repositories", systemImage: "envelope")
                                }
                            } actions: {
                                if state.unreadOnly(in: selectedTab) {
                                    Button("Turn off Unread only") { state.setUnreadOnly(false, in: selectedTab) }
                                }
                                if state.hideRequested(in: selectedTab) {
                                    Button("Turn off Hide Requested") { state.setHideRequested(false, in: selectedTab) }
                                }
                            }
                        } else if !searchTerm.isEmpty {
                            ContentUnavailableView.search(text: searchTerm)
                        }
                    }
                }
                .listStyle(.inset)
                .background {
                    GeometryReader { proxy in
                        Color.clear
                            .onAppear { listWidth = proxy.size.width }
                            .onChange(of: proxy.size.width) { _, width in listWidth = width }
                    }
                }
            }
        } else if let error = state.errorMessage {
            ContentUnavailableView {
                Label("couldn't load pull requests", systemImage: "exclamationmark.triangle")
            } description: {
                Text(state.redacted ? "sync failed" : error).font(.callout)
            }
        } else if state.isLoading {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView("nothing open", systemImage: "tray")
        }
    }

    private func errorBanner(_ error: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
            Text(error).lineLimit(2)
            Spacer()
        }
        .font(.caption)
        .foregroundStyle(.orange)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.12))
    }
}

struct SignInView: View {
    let state: AppState

    @State private var usingToken = false
    @State private var token = ""
    @State private var tokenError: String?
    @State private var checking = false

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "list.bullet.rectangle.portrait")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text("Sign in to GitHub")
                .font(.title2.weight(.semibold))
            Text("Pull List reads your pull requests and issues with your GitHub account. Your sign-in stays in this Mac's keychain.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)

            if usingToken {
                tokenForm
            } else {
                deviceFlow
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var tokenForm: some View {
        VStack(spacing: 10) {
            Text("Use a personal access token if your organization hasn't approved Pull List. Classic tokens need the repo and read:org scopes.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            Link("Create a token on GitHub", destination: Auth.tokenURL)
                .font(.callout)
            SecureField("Personal access token", text: $token)
                .textFieldStyle(.roundedBorder)
                .frame(width: 320)
                .onSubmit(submitToken)
            if let tokenError {
                Text(tokenError)
                    .font(.callout)
                    .foregroundStyle(.red)
            }
            HStack {
                Button("Back") {
                    usingToken = false
                    tokenError = nil
                }
                Button("Sign In", action: submitToken)
                    .keyboardShortcut(.defaultAction)
                    .disabled(token.trimmingCharacters(in: .whitespaces).isEmpty || checking)
            }
            if checking { ProgressView().controlSize(.small) }
        }
    }

    private func submitToken() {
        guard !checking else { return }
        checking = true
        tokenError = nil
        Task {
            do {
                try await state.useToken(token)
                token = ""
            } catch {
                tokenError = error.localizedDescription
            }
            checking = false
        }
    }

    @ViewBuilder
    private var deviceFlow: some View {
        switch state.signIn {
        case .none:
            VStack(spacing: 10) {
                Button("Sign in with GitHub") { state.beginSignIn() }
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                Button("Use a personal access token instead") { usingToken = true }
                    .buttonStyle(.link)
                    .font(.callout)
            }
        case .starting:
            ProgressView().controlSize(.small)
        case .waiting(let code, let url):
            VStack(spacing: 10) {
                Text("Enter this code on GitHub")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Text(verbatim: code)
                    .font(.system(size: 28, weight: .semibold, design: .monospaced))
                    .textSelection(.enabled)
                Text("It's copied to your clipboard.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Open GitHub") {
                        if let link = URL(string: url) { NSWorkspace.shared.open(link) }
                    }
                    Button("Cancel") { state.cancelSignIn() }
                }
                ProgressView().controlSize(.small)
            }
        case .failed(let message):
            VStack(spacing: 10) {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.red)
                Button("Try Again") { state.beginSignIn() }
                    .keyboardShortcut(.defaultAction)
                Button("Use a personal access token instead") {
                    state.cancelSignIn()
                    usingToken = true
                }
                .buttonStyle(.link)
                .font(.callout)
            }
        }
    }
}

struct PluginSettings: View {
    let state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("plugins")
                .font(.headline)

            if state.installed.isEmpty {
                Text("no plugins in this build")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(state.installed.enumerated()), id: \.offset) { _, plugin in
                    Toggle(isOn: Binding(
                        get: { state.isEnabled(plugin) },
                        set: { state.setEnabled(plugin, $0) }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(plugin.name)
                                .font(.system(size: 13, weight: .medium))
                            if !plugin.summary.isEmpty {
                                Text(plugin.summary)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .toggleStyle(.switch)
                    .controlSize(.small)
                }
            }
        }
        .padding(16)
        .frame(width: 340)
    }
}

struct WorkItemRow: View {
    let pr: WorkItem
    let state: AppState
    let accessory: AnyView?
    var listWidth: CGFloat = .infinity
    let inline: Bool
    var companionColumn = false
    var childCount = 0

    @State private var showingPicker = false
    @State private var pendingMerge: MergeOffer?
    @State private var hoveringTitle = false
    @State private var hoveringLane: String?

    @ViewBuilder
    private var agentMenuItems: some View {
        Divider()
        ForEach(state.menuItems(for: pr)) { item in
            if let checked = item.checked {
                Toggle(item.title, isOn: Binding(get: { checked }, set: { _ in state.run(item, on: pr) }))
            } else {
                Button(item.title) { state.run(item, on: pr) }
            }
        }
    }

    @ViewBuilder
    private var shipBadge: some View {
        if pr.shipState == .conflicts, canFixConflicts {
            Button { state.perform(.autofix, on: pr) } label: {
                HStack(spacing: 4) {
                    PillIcon(symbol: "wand.and.stars", size: 11)
                    Text("fix conflicts")
                    PillIcon(symbol: "play.fill", size: 9)
                }
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(Color.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.red, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
                .layoutPriority(1)
            }
            .buttonStyle(.plain)
        } else if let offer = pr.mergeOffer {
            Button { pendingMerge = offer } label: {
                readyBadge(label: "Merge")
            }
            .buttonStyle(.plain)
            .disabled(state.merging.contains(pr.id))
            .confirmationDialog(pendingMerge?.prompt ?? "", isPresented: Binding(
                get: { pendingMerge != nil },
                set: { if !$0 { pendingMerge = nil } }
            ), titleVisibility: .visible, presenting: pendingMerge) { confirmed in
                ForEach(confirmed.actions, id: \.self) { action in
                    Button(action.label) {
                        Task {
                            if let failure = await state.merge(confirmed, action: action) {
                                state.errorMessage = failure
                            }
                        }
                    }
                }
                Button("Cancel", role: .cancel) {}
            }
        } else {
            readyBadge()
        }
    }

    private func readyBadge(label: String? = nil) -> some View {
        let ship = pr.shipState
        let tint: Color = {
            switch ship {
            case .ready: return Color(red: 0.22, green: 0.93, blue: 0.40)
            case .shipping: return Color(red: 0.36, green: 0.80, blue: 1.0)
            case .queued: return Color.secondary.opacity(0.35)
            case .stuck, .conflicts: return .red
            case .none: return .clear
            }
        }()
        let dark = ship == .ready || ship == .shipping

        return HStack(spacing: 4) {
            PillIcon(symbol: ship.symbol, size: 11)
            Text(label ?? ship.label)
        }
        .font(.system(size: 11, weight: .bold))
        .foregroundStyle(dark ? Color.black : Color.primary)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(tint, in: Capsule())
        .layoutPriority(1)
    }


    private var titleText: some View {
        Text(Redactor.title(pr.title, state.redacted))
            .font(.system(size: 14))
            .foregroundStyle(Color.primary)
            .underline(hoveringTitle)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private var annotation: Annotation { state.annotation(for: pr) }
    private var scheme: BoardColorScheme { state.boardColorScheme }

    private var pillBudget: CGFloat {
        ChipMetrics.budget(listWidth: listWidth)
    }

    private var pillLayout: PillLayout {
        let room = inline ? pillBudget : ChipMetrics.stackedRoom(listWidth: listWidth)
        return ChipMetrics.layout(budget: room, lanes: state.visibleLanes, companion: companionColumn)
    }

    @ViewBuilder
    private var companionChip: some View {
        if companionColumn {
            Group {
                if let extra = state.pill(for: pr)?.companion {
                    Button {
                        if let sheet = extra.opens { state.present(sheet, for: pr) }
                    } label: {
                        HStack(spacing: 5) {
                            if extra.symbol == PillDisplay.progress {
                                ProgressView().controlSize(.mini).scaleEffect(0.7)
                            } else {
                                PillIcon(symbol: extra.symbol)
                            }
                            Text(extra.text).font(.system(size: 12, weight: .medium)).lineLimit(1)
                        }
                        .chipStyle(extra.tint.chip, companion: true)
                        .fixedSize()
                    }
                    .buttonStyle(.plain)
                    .disabled(extra.opens == nil)
                } else {
                    Color.clear.frame(height: 1)
                }
            }
            .frame(width: ChipMetrics.companion, alignment: .leading)
        }
    }

    private var contentOpacity: Double { scheme == .interactionBased && parked ? 0.55 : 1 }

    var body: some View {
        let highlight: Color = state.focus.key == pr.key ? .orange : state.isUnread(pr) ? .accentColor : .clear

        return HStack(alignment: .center, spacing: 12) {
            Rectangle()
                .fill(highlight)
                .frame(width: 3)
                .clipShape(Capsule())
                .opacity(contentOpacity)

            emojiButton.opacity(contentOpacity)
            if inline {
                titleBlock.opacity(contentOpacity)
                Spacer(minLength: 8)
                if pr.isIssue {
                    issueColumn
                } else {
                    pills
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    titleBlock.opacity(contentOpacity)
                    if pr.isIssue {
                        issueColumn
                    } else {
                        pills
                    }
                }
                Spacer(minLength: 8)
            }
            if let accessory { accessory.opacity(contentOpacity) }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 4)
        .background(highlight.opacity(state.focus.key == pr.key ? 0.13 : 0.07).opacity(contentOpacity))
        .opacity(scheme == .classic && parked ? 0.55 : 1)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { state.open(pr) }
        .contextMenu {
            Button("open in browser") { state.open(pr) }
            Button("copy url") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(pr.url, forType: .string)
            }
            if state.agentRuns[pr.key]?.hidesOpenedPRPill == true {
                Button("Open Pull Request") { state.openBuildTask(pr) }
            }
            agentMenuItems
        }
    }

    @ViewBuilder
    private var pills: some View {
        switch pillLayout {
        case .collapsed:
            HStack(spacing: ChipMetrics.gap) {
                nextStepChip
                    .frame(width: ChipMetrics.nextStep, alignment: .leading)
                companionChip
                ForEach(state.visibleLanes) { spec in laneChip(spec) }
            }
        case .nextStep:
            HStack(spacing: ChipMetrics.gap) {
                nextStepChip
                    .frame(width: ChipMetrics.nextStep, alignment: .leading)
                companionChip
            }
        }
    }

    private var showsIssuePill: Bool {
        if let chat = state.chats[pr.key], chat.isRunning || chat.awaitingDone { return true }
        if parked || state.workflow.showsRollout(for: pr, batched: state.isBatched(pr)) { return true }
        if state.hidesIssuePill(pr) { return false }
        if let run = state.agentRuns[pr.key] { return !run.hidesOpenedPRPill }
        return state.canRunAgent(pr) || state.chats[pr.key] != nil
    }

    private var issueColumn: some View {
        HStack(spacing: ChipMetrics.gap) {
            if showsIssuePill {
                planChip
            }
            companionChip
            issueDetail.opacity(contentOpacity)
        }
    }

    @ViewBuilder
    private func chatChip(width: CGFloat) -> some View {
        if state.chats[pr.key]?.isRunning == true {
            Button { state.present(.chat, for: pr) } label: {
                HStack(spacing: 5) {
                    ProgressView().controlSize(.mini).scaleEffect(0.7)
                    Text("answering question").font(.system(size: 12, weight: .medium)).lineLimit(1)
                }
                .chipStyle(scheme.runningSession.chip)
                .frame(width: width, alignment: .leading)
            }
            .buttonStyle(.plain)
        } else {
            Button { state.present(.chat, for: pr) } label: {
                StatusChip(symbol: "bubble.left.and.text.bubble.right", text: "question answered", tint: scheme.answered.chip, width: width, trailing: "arrow.up.forward.app", dashed: true)
            }
            .buttonStyle(.plain)
        }
    }

    private var parked: Bool { annotation.workingElsewhere || annotation.priority == .blocked }

    @ViewBuilder
    private func elsewhereChip(width: CGFloat) -> some View {
        let tint = scheme == .classic ? ChipColors(.gray) : scheme.unavailable.chip
        if annotation.priority == .blocked {
            StatusChip(symbol: "nosign", text: "blocked", tint: tint, width: width)
        } else {
            StatusChip(symbol: "arrow.triangle.branch", text: "working elsewhere", tint: tint, width: width)
        }
    }

    @ViewBuilder
    private var planChip: some View {
        if let chat = state.chats[pr.key], chat.isRunning || chat.awaitingDone {
            chatChip(width: ChipMetrics.plan)
        } else if parked {
            elsewhereChip(width: ChipMetrics.plan)
        } else if state.workflow.showsRollout(for: pr, batched: state.isBatched(pr)) {
            let pill = PillDisplay.rollout(batched: state.isBatched(pr), scheme: scheme)
            Button {
                if let action = pill.perform { state.perform(action, on: pr) }
            } label: {
                StatusChip(symbol: pill.symbol, text: pill.text, tint: pill.tint.chip, width: ChipMetrics.plan, dashed: pill.dashed)
            }
            .buttonStyle(.plain)
        } else if let run = state.agentRuns[pr.key] {
            agentChip(run)
        } else {
            Button { state.startAgent(pr) } label: {
                StatusChip(
                    symbol: "list.bullet.clipboard",
                    text: "plan",
                    tint: scheme.startPlan.chip,
                    width: ChipMetrics.plan,
                    trailing: "play.fill",
                    dashed: true
                )
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private var issueDetail: some View {
        let reserved = (showsIssuePill ? ChipMetrics.plan + ChipMetrics.gap : 0) + (companionColumn ? ChipMetrics.companion + ChipMetrics.gap : 0)
        let total = ChipMetrics.total(lanes: state.visibleLanes, companion: companionColumn) - reserved
        if let detail = state.plugins.lazy.compactMap({ $0.issueDetail(for: pr) }).first {
            let room = (inline ? pillBudget : ChipMetrics.stackedRoom(listWidth: listWidth)) - reserved
            detail
                .frame(width: max(0, min(total, room)), alignment: .leading)
        } else if inline {
            Color.clear.frame(width: max(0, min(total, pillBudget - reserved)), height: 1)
        }
    }

    private var emojiButton: some View {
        Button {
            showingPicker = true
        } label: {
            Text(annotation.emoji.isEmpty ? "＋" : annotation.emoji)
                .font(.system(size: annotation.emoji.isEmpty ? 16 : 26))
                .foregroundStyle(annotation.emoji.isEmpty ? .tertiary : .primary)
                .frame(width: 36, height: 36)
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showingPicker, arrowEdge: .bottom) {
            EmojiPicker(
                recents: state.recentEmoji,
                current: annotation.emoji,
                onPick: { emoji in
                    state.update(pr) { $0.emoji = emoji }
                    state.rememberEmoji(emoji)
                    showingPicker = false
                },
                onClear: {
                    state.update(pr) { $0.emoji = "" }
                    showingPicker = false
                }
            )
        }
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                if state.focus.key == pr.key {
                    Image(systemName: "scope").foregroundStyle(.orange)
                        .accessibilityLabel("Copilot Focus")
                        .help("Copilot Focus")
                }
                Text(verbatim: Redactor.number(pr.number, state.redacted))
                    .font(.system(size: 13, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background((pr.isIssue ? Color.blue : Color.purple).opacity(0.16), in: RoundedRectangle(cornerRadius: 5))
                    .layoutPriority(1)

                if pr.shipState != .none { shipBadge }

                if let url = URL(string: pr.url) {
                    Link(destination: url) {
                        titleText
                    }
                    .buttonStyle(.plain)
                    .simultaneousGesture(TapGesture().onEnded { state.markSeen(pr) })
                    .onHover { hoveringTitle = $0 }
                } else {
                    titleText
                }
            }
            HStack(spacing: 6) {
                Text(Redactor.text(pr.repo, state.redacted))
                if let notice = state.ciSummary(for: pr) {
                    Text(verbatim: state.redacted ? "Unrelated CI" : notice)
                        .help(state.redacted ? "" : pr.ciDetails.joined(separator: "\n"))
                }
                if pr.isIssue { Text("issue") }
                if childCount > 0 {
                    Text("\(childCount) \(childCount == 1 ? "item" : "items")")
                }
                ForEach(Array(pr.relations).sorted(by: { $0.rawValue < $1.rawValue }), id: \.self) { relation in
                    Text(relation.label)
                }
                if !annotation.autofixNotes.isEmpty {
                    Label("notes", systemImage: "note.text").labelStyle(.titleAndIcon)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var nextStepChip: some View {
        let pill = Progression.steps(state.progressInput(for: pr)).first { $0.pill != nil }?.pill ?? .review
        switch pill {
        case .checks: checksChip
        case .review: reviewChip
        case .copilot, .agent: copilotChip
        case .conflicts: conflictsChip
        case .elsewhere: elsewhereChip(width: ChipMetrics.nextStep)
        case .chat: chatChip(width: ChipMetrics.nextStep)
        }
    }

    @ViewBuilder
    private var conflictsChip: some View {
        if canFixConflicts {
            Button { state.perform(.autofix, on: pr) } label: {
                StatusChip(symbol: "wand.and.stars", text: "fix conflicts", tint: scheme.failed.chip, width: ChipMetrics.nextStep, trailing: "play.fill", dashed: true)
            }
            .buttonStyle(.plain)
        } else {
            StatusChip(symbol: ShipState.conflicts.symbol, text: ShipState.conflicts.label, tint: scheme.failed.chip, width: ChipMetrics.nextStep)
        }
    }

    private var canFixConflicts: Bool {
        state.step(for: .conflicts, of: pr)?.action == .autofix && state.agentRuns[pr.key]?.isActive != true
    }

    private var checksAction: Step.Action? {
        state.step(for: .checks, of: pr)?.action
    }

    @ViewBuilder
    private var checksChip: some View {
        if checksAction == .rerunChecks, state.queuedReruns[pr.key] != nil {
            StatusChip(symbol: "clock.arrow.circlepath", text: "rerun queued", tint: scheme.pending.chip, width: ChipMetrics.checks)
        } else if checksAction == .approveWorkflows {
            let inFlight = state.rerunningChecks.contains(pr.id)
            Button { state.perform(.approveWorkflows, on: pr) } label: {
                StatusChip(
                    symbol: inFlight ? "hourglass" : "hand.raised",
                    text: inFlight ? "approving" : "approve workflows",
                    tint: scheme.decision.chip,
                    width: ChipMetrics.checks,
                    trailing: "arrow.up.forward",
                    dashed: true
                )
            }
            .buttonStyle(.plain)
            .disabled(inFlight)
        } else if checksAction == .rerunChecks {
            let inFlight = state.rerunningChecks.contains(pr.id)
            Button {
                Task { await state.rerunChecks(pr) }
            } label: {
                StatusChip(
                    symbol: inFlight ? "hourglass" : "arrow.triangle.2.circlepath",
                    text: inFlight ? "rerunning" : pr.checks.label,
                    tint: scheme.checks(pr.checks).chip,
                    width: ChipMetrics.checks,
                    dashed: true
                )
            }
            .buttonStyle(.plain)
            .disabled(inFlight)
        } else if checksAction == .autofix, state.agentRuns[pr.key]?.isActive != true {
            Button { state.perform(.autofix, on: pr) } label: {
                StatusChip(
                    symbol: pr.checks.symbol,
                    text: checksText,
                    tint: scheme.checks(pr.checks).chip,
                    width: ChipMetrics.checks,
                    trailing: "play.fill",
                    dashed: true
                )
            }
            .buttonStyle(.plain)
        } else {
            StatusChip(
                symbol: pr.checks.symbol,
                text: checksText,
                tint: scheme.checks(pr.checks).chip,
                width: ChipMetrics.checks
            )
        }
    }

    private var checksText: String {
        pr.checks == .success && pr.optionalChecksFailing == true ? ChipMetrics.allRequiredLabel : pr.ciLabel
    }

    @ViewBuilder
    private var reviewChip: some View {
        if let step = state.step(for: .review, of: pr), ["test-codespace", "test-queued", "testing", "test-failed", "test-blocked", "test-interrupted"].contains(step.id) {
            testChip(step)
        } else if let label = state.step(for: .review, of: pr)?.commentLabel, state.agentRuns[pr.key]?.isActive != true {
            Button { state.perform(.autofix, on: pr) } label: {
                StatusChip(
                    symbol: "text.bubble",
                    text: label,
                    tint: scheme.startFix.chip,
                    width: ChipMetrics.review,
                    trailing: "play.fill",
                    dashed: true
                )
            }
            .buttonStyle(.plain)
        } else {
            reviewStateChip
        }
    }

    @ViewBuilder
    private func testChip(_ step: Step) -> some View {
        let test = state.codespaceTests[pr.key]
        switch step.id {
        case "test-codespace":
            Button { state.perform(.testCodespace, on: pr) } label: {
                StatusChip(symbol: "shippingbox", text: "test in codespace", tint: scheme.startTest.chip, width: ChipMetrics.review, trailing: "play.fill", dashed: true)
            }
            .buttonStyle(.plain)
        case "test-queued":
            Button { state.present(.test, for: pr) } label: {
                StatusChip(symbol: "hourglass", text: "test queued", tint: scheme.queuedTest.chip, width: ChipMetrics.review)
            }
            .buttonStyle(.plain)
        case "testing":
            Button { state.present(.test, for: pr) } label: {
                HStack(spacing: 5) {
                    ProgressView().controlSize(.mini).scaleEffect(0.7)
                    Text("testing")
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: ChipMetrics.review - 40, alignment: .leading)
                        .fixedSize()
                    if let age = test?.sessionAge {
                        Text(age)
                            .font(.system(size: 12, weight: .medium))
                            .fixedSize()
                    }
                }
                .chipStyle(scheme.runningSession.chip)
                .frame(width: ChipMetrics.review, alignment: .leading)
            }
            .buttonStyle(.plain)
        case "test-failed":
            Button { state.perform(step.action ?? .fixTest, on: pr) } label: {
                StatusChip(symbol: "xmark.octagon", text: test?.status == .failed ? "test failed" : "test: \(test?.problems?.count ?? 0) problems", tint: scheme.failed.chip, width: ChipMetrics.review, trailing: step.action == .fixTest ? "play.fill" : nil, dashed: true)
            }
            .buttonStyle(.plain)
        default:
            Button { state.present(.test, for: pr) } label: {
                StatusChip(symbol: "exclamationmark.triangle", text: "test blocked", tint: scheme.blockedTest.chip, width: ChipMetrics.review, trailing: "arrow.clockwise", dashed: true)
            }
            .buttonStyle(.plain)
        }
    }

    private var reviewStateChip: some View {
        let display = state.reviewDisplay(for: pr)
        let requestable = state.canRequestReview(pr)
        let text: String = {
            if case .draft = display { return "draft" }
            guard case .requested = display, let at = state.reviewRequested(for: pr) else {
                return display.label
            }
            return "requested \(shortAge(since: at))"
        }()
        let isDraft = display == .draft
        let chip = StatusChip(symbol: display.symbol, text: text, tint: scheme.review(display).chip, width: ChipMetrics.review, trailing: isDraft ? "arrow.up.forward.app" : nil, dashed: isDraft)

        return Group {
            if case .draft = display {
                Button { state.open(pr) } label: { chip }
                    .buttonStyle(.plain)
            } else if requestable {
                Button { state.toggleReviewRequested(pr) } label: { chip }
                    .buttonStyle(.plain)
            } else {
                chip
            }
        }
    }



    private func runningLabel(_ run: AgentRun) -> String {
        let kind = run.kind ?? .autofix
        let short = ["queued", "starting", "running", "planning", "planning in app", AppState.preparingCodespace]
        if let progress = run.progress, short.contains(where: { progress == "\(kind.label) \($0)" || progress == $0 }) {
            return progress
        }
        return kind == .plan ? "planning" : "\(kind.label) running"
    }

    private func overdue(_ start: Date?) -> Bool {
        guard let start else { return false }
        return Date().timeIntervalSince(start) > 2 * 3600
    }

    private func staleSuffix(since start: Date?) -> String {
        guard let start, overdue(start) else { return "" }
        return " · \(shortAge(since: start))"
    }

    private func shortAge(since date: Date) -> String {
        let minutes = max(0, Int(Date().timeIntervalSince(date) / 60))
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h" }
        return "\(hours / 24)d"
    }

    @ViewBuilder
    private func laneChip(_ spec: LaneSpec) -> some View {
        if let result = pr.lanes[spec.id] {
            let tint: Color = {
                switch result.state {
                case .passing: return Color(named: spec.passingTint) ?? .green
                case .failing: return .red
                case .pending: return .secondary
                }
            }()
            let link = pr.laneLink(spec)
            let actionable = link != nil && result.state == .failing

            Button {
                if let link, let url = URL(string: link) { NSWorkspace.shared.open(url) }
            } label: {
                StatusChip(
                    symbol: spec.symbol(for: result.state),
                    text: Redactor.scrub(spec.text(for: result.state), state.redacted, terms: state.redactionTerms),
                    tint: ChipColors(tint),
                    width: ChipMetrics.lane(spec),
                    trailing: actionable ? "arrow.up.forward" : nil,
                    dashed: actionable,
                    underlined: actionable && hoveringLane == spec.id
                )
            }
            .buttonStyle(.plain)
            .disabled(link == nil)
            .onHover { hoveringLane = $0 ? spec.id : (hoveringLane == spec.id ? nil : hoveringLane) }
        } else {
            Color.clear.frame(width: ChipMetrics.lane(spec), height: 1)
        }
    }


    @ViewBuilder
    private var copilotChip: some View {
        if parked {
            elsewhereChip(width: ChipMetrics.copilot)
        } else if let run = state.agentRuns[pr.key], run.kind == .plan || run.phase != .done || run.needsYou || run.blocked(on: pr) {
            agentChip(run)
        } else if state.agentRuns[pr.key] != nil {
            copilotReviewChip
                .contextMenu {
                    agentMenuItems
                }
        } else {
            copilotReviewChip
        }
    }

    @ViewBuilder
    private func agentChip(_ run: AgentRun) -> some View {
        switch run.phase {
        case .starting, .running:
            Button {
                if run.resultPath != nil || run.cliBase != nil || run.taskURL == nil { state.present(.agent, for: pr) } else { state.openAgentTask(pr) }
            } label: {
                let late = overdue(run.startedAt)
                let tint = scheme == .classic && late ? ChipColors(.gray) : scheme.agent(run).chip
                HStack(spacing: 5) {
                    ProgressView().controlSize(.mini).scaleEffect(0.7)
                    Text(scheme.queuedLabel(run) ?? runningLabel(run))
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: agentWidth(run) - (late ? 80 : 40), alignment: .leading)
                        .fixedSize()
                    if late {
                        Text(shortAge(since: run.startedAt))
                            .font(.system(size: 12, weight: .bold))
                            .fixedSize()
                    }
                }
                .chipStyle(tint)
                .frame(width: agentWidth(run), alignment: .leading)
            }
            .buttonStyle(.plain)
        case .done where run.hidesOpenedPRPill:
            EmptyView()
        case .done where run.kind == .plan && state.showsBuild(pr):
            buildChip(run)
        case .done where run.kind == .plan:
            let status = run.planStatus ?? .needsWork
            let outdated = run.descriptionAccurate == false
            Button { state.present(.agent, for: pr) } label: {
                StatusChip(
                    symbol: status.symbol,
                    text: status.label,
                    tint: scheme.plan(run).chip,
                    width: ChipMetrics.plan,
                    trailing: outdated ? "doc.badge.ellipsis" : nil,
                    dashed: run.needsYou
                )
            }
            .buttonStyle(.plain)
        case .done where !run.needsYou && run.blocked(on: pr):
            let pill = PillDisplay.blockedAgent(run)
            Button { state.present(.agent, for: pr) } label: {
                StatusChip(symbol: pill.symbol, text: pill.text, tint: pill.tint.chip, width: agentWidth(run), trailing: pill.trailing)
            }
            .buttonStyle(.plain)
        case .done where !run.needsYou:
            Button { state.present(.agent, for: pr) } label: {
                StatusChip(symbol: "checkmark.seal.fill", text: "\(agentLabel(run)) finished", tint: scheme.ready.chip, width: agentWidth(run))
            }
            .buttonStyle(.plain)
        case .done:
            Button { state.present(.agent, for: pr) } label: {
                StatusChip(
                    symbol: "person.crop.circle.badge.exclamationmark",
                    text: "\(agentLabel(run)): \(run.openIssues.count) for you",
                    tint: scheme.decision.chip,
                    width: agentWidth(run),
                    trailing: "arrow.up.forward.app"
                )
            }
            .buttonStyle(.plain)
        case .failed:
            Button { state.present(.agent, for: pr) } label: {
                StatusChip(symbol: "exclamationmark.octagon.fill", text: "\(agentLabel(run)) failed", tint: scheme.failed.chip, width: agentWidth(run), dashed: true)
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private func buildChip(_ run: AgentRun) -> some View {
        let path = run.path
        let progress = state.buildInProgress(run)
        let hasTaskURL = state.buildTaskURL(for: run) != nil
        let tint = scheme == .classic && overdue(run.buildStartedAt) ? ChipColors(.gray) : progress.tint.chip
        Group {
            if run.buildError != nil {
                Button { state.startBuild(pr) } label: {
                    StatusChip(symbol: "exclamationmark.octagon.fill", text: path.failed, tint: scheme.failed.chip, width: ChipMetrics.plan, trailing: "arrow.clockwise", dashed: true)
                }
            } else if path == .adr, run.buildTaskURL?.contains("/pull/") == true {
                Button { state.openBuildTask(pr) } label: {
                    StatusChip(symbol: "checkmark.circle.fill", text: "ADR opened", tint: scheme.ready.chip, width: ChipMetrics.plan, trailing: "arrow.up.forward.app")
                }
            } else if hasTaskURL {
                Button { state.openBuildTask(pr) } label: {
                    StatusChip(symbol: progress.symbol, text: progress.text + staleSuffix(since: run.buildStartedAt), tint: tint, width: ChipMetrics.plan, trailing: "arrow.up.forward.app")
                }
            } else if run.buildOnMac == true || run.buildCLIBase != nil || run.buildInApp == true || (run.buildTaskID != nil && scheme == .interactionBased) {
                StatusChip(symbol: progress.symbol, text: progress.text + staleSuffix(since: run.buildStartedAt), tint: tint, width: ChipMetrics.plan)
            } else if run.buildStartedAt != nil {
                StatusChip(symbol: path.symbol, text: path.starting, tint: scheme.running.chip, width: ChipMetrics.plan)
            } else {
                Button { state.startBuild(pr) } label: {
                    StatusChip(symbol: path.symbol, text: path.start, tint: scheme.plan(run).chip, width: ChipMetrics.plan, trailing: "play.fill", dashed: true)
                }
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            if hasTaskURL {
                Button("Open Build Task") { state.openBuildTask(pr) }
            }
            if run.buildStartedAt != nil, run.buildError == nil {
                Button("Cancel Build…") { state.cancelBuild(pr) }
            }
            if run.buildStartedAt != nil {
                Button("Clear Build") { state.forgetBuild(pr) }
            }
            agentMenuItems
        }
    }

    private func agentLabel(_ run: AgentRun) -> String {
        run.kind == .plan ? "plan" : (run.kind ?? .autofix).label
    }

    private func agentWidth(_ run: AgentRun) -> CGFloat {
        run.kind == .plan ? ChipMetrics.plan : ChipMetrics.copilot
    }

    @ViewBuilder
    private var copilotReviewChip: some View {
        let inFlight = state.requestingCopilot.contains(pr.id)
        if let step = state.step(for: .copilot, of: pr) {
            let pill = PillDisplay.copilot(state.withPendingCopilot(pr), step: step, scheme: scheme)
            if let action = pill.perform {
                Button { state.perform(action, on: pr) } label: {
                    StatusChip(symbol: inFlight ? "hourglass" : pill.symbol, text: inFlight ? "requesting" : pill.text,
                               tint: pill.tint.chip, width: ChipMetrics.copilot, trailing: pill.trailing, dashed: pill.dashed)
                }
                .buttonStyle(.plain)
                .disabled(inFlight)
            } else {
                StatusChip(symbol: pill.symbol, text: pill.text, tint: pill.tint.chip, width: ChipMetrics.copilot)
            }
        }
    }


}

/// A pill icon: the Octicon for an SF Symbol name, or the symbol itself if there's no match.
struct PillIcon: View {
    let symbol: String
    var size: CGFloat = 12

    var body: some View {
        if let image = Octicons.image(for: symbol) {
            Image(nsImage: image)
                .renderingMode(.template)
                .resizable()
                .frame(width: size, height: size)
        } else {
            Image(systemName: symbol).font(.system(size: size - 1, weight: .semibold))
        }
    }
}

struct ChipColors {
    let label: Color
    let accent: Color?

    init(_ label: Color, accent: Color? = nil) {
        self.label = label
        self.accent = accent
    }
}

private extension View {
    func chipStyle(_ colors: ChipColors, dashed: Bool = false, companion: Bool = false) -> some View {
        let percent = companion ? PillDisplay.Tint.companionFillPercent : PillDisplay.Tint.fillPercent
        let fill = colors.accent?.opacity(Double(percent) / 100)
            ?? colors.label.opacity(companion ? 0.10 : 0.13)
        let border = colors.accent?.opacity(dashed ? 0.75 : 0.50)
            ?? colors.label.opacity(companion ? 0.22 : dashed ? 0.45 : 0.25)
        return foregroundStyle(colors.label)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(fill, in: Capsule())
            .overlay(Capsule().strokeBorder(border, style: StrokeStyle(lineWidth: 1, dash: dashed ? [3, 2] : [])))
    }
}

struct StatusChip: View {
    let symbol: String
    let text: String
    let tint: ChipColors
    let width: CGFloat
    var trailing: String? = nil
    var dashed = false
    var underlined = false

    var body: some View {
        HStack(spacing: 5) {
            PillIcon(symbol: symbol)
            Text(text)
                .font(.system(size: 12, weight: .medium))
                .underline(underlined)
                .lineLimit(1)
                .fixedSize(horizontal: false, vertical: true)
            if let trailing {
                PillIcon(symbol: trailing, size: 10)
                    .opacity(0.8)
            }
        }
        .chipStyle(tint, dashed: dashed)
        .fixedSize()
        .frame(width: width, alignment: .leading)
    }
}

enum PillLayout {
    case collapsed
    case nextStep
}

@MainActor
enum ChipMetrics {
    static let gap: CGFloat = 6
    private static var cache: [String: CGFloat] = [:]

    static var copilot: CGFloat {
        let verdicts = CopilotVerdict.allCases.map(\.label)
        return fit(verdicts + verdicts.map { "\($0) · stale" } + [
            CopilotReview.absent.label, "copilot review pending", "requesting",
            "agent finished", "agent failed", "fixhelp finished", "fixhelp failed", "fixhelp: 9 for you", "Autofix: blocked", "Fixhelp: blocked", "working elsewhere", "answering question", "question answered",
        ]) + 14
    }

    static let allRequiredLabel = "passing all required"

    static var checks: CGFloat { fit(CheckState.allCases.map(\.label) + [allRequiredLabel, "rerunning", "approve workflows", "approving"], trailing: true) }

    static var review: CGFloat {
        fit(ReviewState.allCases.map(\.label) + ["draft", "requested 99d", "99 comments", "test in codespace", "test blocked", "test failed", "test: 99 problems", "testing 45m"], trailing: true)
    }

    static func lane(_ spec: LaneSpec) -> CGFloat {
        fit([LaneState.passing, .pending, .failing].map(spec.text(for:)), trailing: true)
    }

    static var nextStep: CGFloat { max(copilot, checks, review) }

    static var plan: CGFloat {
        fit(["plan failed", "plan running", "plan queued", "planning in app", AppState.preparingCodespace, "working elsewhere", "answering question", "question answered", "build failed", "build starting", "draft ADR", "drafting ADR", "ADR starting", "ADR failed", "ADR opened", "Batched for rollout"] + PlanStatus.allCases.map(\.label), trailing: true) + 14
    }

    static let minTitle: CGFloat = 280

    private static var chrome: CGFloat { 3 + 36 + 12 * 4 + 8 + 8 + 24 }

    static func budget(listWidth: CGFloat) -> CGFloat {
        guard listWidth.isFinite else { return .infinity }
        return listWidth - chrome - minTitle
    }

    static func stackedRoom(listWidth: CGFloat) -> CGFloat {
        guard listWidth.isFinite else { return .infinity }
        return listWidth - chrome + 12
    }

    static func layout(budget: CGFloat, lanes: [LaneSpec], companion: Bool = false) -> PillLayout {
        if budget >= total(lanes: lanes, companion: companion) { return .collapsed }
        return .nextStep
    }

    static var companion: CGFloat {
        fit(["testing · 45m", "test queued", "initializing", "planning", "autofix", "fixhelp", "building", "drafting ADR", "answering"]) + 2
    }

    static func total(lanes: [LaneSpec], companion: Bool = false) -> CGFloat {
        let widths = [nextStep] + (companion ? [Self.companion] : []) + lanes.map(lane)
        return widths.reduce(0, +) + gap * CGFloat(widths.count - 1)
    }

    private static func fit(_ labels: [String], trailing: Bool = false) -> CGFloat {
        let key = labels.joined(separator: "\u{1f}") + (trailing ? "\u{1e}" : "")
        if let cached = cache[key] { return cached }
        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let text = labels.map { ceil(($0 as NSString).size(withAttributes: [.font: font]).width) }.max() ?? 0
        let width = text + 15 + 5 + (trailing ? 14 : 0) + 18 + 2
        cache[key] = width
        return width
    }
}

extension Color {
    init?(named name: String?) {
        switch name?.lowercased() {
        case "red": self = .red
        case "orange": self = .orange
        case "yellow": self = .yellow
        case "green": self = .green
        case "mint": self = .mint
        case "teal": self = .teal
        case "cyan": self = .cyan
        case "blue": self = .blue
        case "indigo": self = .indigo
        case "purple": self = .purple
        case "pink": self = .pink
        case "gray", "grey": self = .gray
        default: return nil
        }
    }
}

struct AgentResults: View {
    let pr: WorkItem
    let run: AgentRun
    let state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var responses: [Int: IssueResponse] = [:]
    @State private var explain: Set<String> = []
    @State private var answers: [String: String] = [:]

    private var hasInput: Bool {
        !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || answers.values.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private var roundBadge: String? {
        guard let round = run.round, run.kind == .plan || round > 1 else { return nil }
        return "round \(round)"
    }

    var body: some View {
        SheetScaffold(
            kind: .agent, pr: pr, state: state,
            title: run.kind == .plan ? "Plan" : nil,
            badge: roundBadge,
            detail: run.model,
            width: run.kind == .plan ? 820 : nil
        ) {
            if let note = run.locationNote {
                Label(note, systemImage: "desktopcomputer")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
            if run.phase == .failed {
                Label(run.error ?? "the agent run failed", systemImage: "exclamationmark.octagon.fill")
                    .foregroundStyle(.red)
                if let message = run.finalMessage, !message.isEmpty, !state.redacted {
                    ScrollView {
                        Text(message)
                            .font(.system(size: 14, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 240)
                }
            } else if run.kind == .plan, run.isActive, run.resultPath == nil {
                Label {
                    Text("Running in the Copilot CLI on this Mac\(run.model.map { " with \($0)" } ?? ""), against local checkouts under \(CLIRunner.clonesFolder.path). It can't stop to ask anything; questions come back in the plan. Retry restarts it, and Clear stops it.")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    ProgressView().controlSize(.small)
                }
                .font(.system(size: 16))
            } else if run.kind == .plan, run.isActive, let path = run.resultPath {
                Label {
                    Text("Running in a Copilot app project. Pull List picks up the round when the session writes \(URL(fileURLWithPath: path).lastPathComponent) to its plan-rounds folder. If the session asks to read or write files outside its repos, allow it.")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    ProgressView().controlSize(.small)
                }
                .font(.system(size: 16))
            } else if run.kind == .plan {
                planReview
            } else {
                if let count = run.resolvedThreads, count > 0 {
                    Label("Resolved \(count) bot review thread\(count == 1 ? "" : "s") as you", systemImage: "checkmark.bubble")
                        .foregroundStyle(.green)
                }
                if let previous = run.previousBody {
                    BodyChangeView(run: run, previous: previous, redacted: state.redacted) {
                        state.undoBody(pr)
                    }
                }
                if let note = run.bodyNote {
                    Label(note, systemImage: "doc.text.magnifyingglass")
                        .foregroundStyle(.orange)
                }
                if let note = run.resolveNote {
                    Label(note, systemImage: "bubble.left.and.exclamationmark.bubble.right")
                        .foregroundStyle(.orange)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if !state.redacted {
                            ForEach(pr.ciDetails, id: \.self) { detail in
                                Text(verbatim: detail).textSelection(.enabled)
                            }
                        }
                        ForEach(sorted) { issue in
                            AgentIssueRow(
                                issue: issue,
                                redacted: state.redacted,
                                interactive: run.phase == .done,
                                approval: run.phase == .done && (issue.status == .complete || issue.status == .rejected)
                                    ? run.isSettled(issue) : nil,
                                onApprove: { state.approveFindings(pr, [issue.id]) },
                                response: Binding(
                                    get: { responses[issue.id] ?? IssueResponse() },
                                    set: { responses[issue.id] = $0 }
                                )
                            )
                        }
                    }
                }
                .frame(minHeight: 120, maxHeight: 460)
                if run.phase == .done {
                    replyBox("Anything else for the next round (optional)")
                }
            }
        } footer: {
            if run.kind == .plan {
                planButtons
            } else {
                autofixButtons
            }
        }
    }

    @ViewBuilder
    private var planReview: some View {
        let status = run.planStatus ?? .needsWork
        let disabled = state.buildDisabled.contains(pr.key)
        let path: PlanPath = disabled ? .neither : run.path
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Label(status.label, systemImage: status.symbol)
                        .font(.system(size: 16, weight: .semibold))
                    if run.planApproved == true {
                        Label("approved", systemImage: "checkmark.seal.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.green)
                    }
                    Label("Path: \(path.label)" + (disabled || run.pathOverride != nil ? " (your choice)" : ""), systemImage: path.symbol)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.secondary)
                    if run.descriptionAccurate == false {
                        Label("description out of date", systemImage: "doc.badge.ellipsis")
                            .font(.system(size: 16))
                            .foregroundStyle(.purple)
                    }
                }
                if let doc = run.document, !state.redacted {
                    if !doc.summary.isEmpty {
                        section("Summary") { markdown(doc.summary) }
                    }
                    if !doc.questions.isEmpty {
                        section("Questions (\(doc.openQuestions) open)") {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(doc.questions) { question in
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                                            Text(question.answered ? "answered" : "open")
                                                .font(.system(size: 13, weight: .bold))
                                                .foregroundStyle(question.answered ? Color.green : Color.purple)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1)
                                                .background((question.answered ? Color.green : Color.purple).opacity(0.14), in: Capsule())
                                            Text(question.id)
                                                .font(.system(size: 13, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                        }
                                        markdown(question.question)
                                        if !question.answered, run.phase == .done {
                                            ExplainButton(selected: Binding(
                                                get: { explain.contains(question.id) },
                                                set: { if $0 { explain.insert(question.id) } else { explain.remove(question.id) } }
                                            ))
                                            .padding(.top, 2)
                                        }
                                        if let answer = question.answer {
                                            markdown(answer)
                                                .padding(.leading, 10)
                                        }
                                        if run.phase == .done {
                                            TextField(question.answered ? "Change the answer (optional)" : "Your answer", text: Binding(
                                                get: { answers[question.id] ?? "" },
                                                set: { answers[question.id] = $0 }
                                            ), axis: .vertical)
                                            .textFieldStyle(.roundedBorder)
                                            .font(.system(size: 15))
                                            .lineLimit(1...5)
                                            .padding(.top, 2)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if !disabled, run.pathOverride == nil, let reason = run.pathReason {
                        section("Why \(path.label)") { markdown(reason) }
                    }
                    section("Goal") { markdown(doc.goal) }
                    section("Assessment") { markdown(doc.assessment) }
                    if !doc.plan.isEmpty {
                        section("Plan") {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(Array(doc.plan.enumerated()), id: \.offset) { index, step in
                                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                                        Text("\(index + 1).").monospacedDigit().foregroundStyle(.secondary)
                                        markdown(step)
                                    }
                                }
                            }
                        }
                    }
                    if !doc.sources.isEmpty {
                        section("Sources") {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(Array(doc.sources.enumerated()), id: \.offset) { _, source in
                                    if let url = URL(string: source), url.scheme?.hasPrefix("http") == true {
                                        Link(source, destination: url).font(.system(size: 16)).lineLimit(1).truncationMode(.middle)
                                    } else {
                                        markdown(source)
                                    }
                                }
                            }
                        }
                    }
                } else if run.document == nil, !state.redacted {
                    Text("The plan state couldn't be read.").foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: 200, maxHeight: 460)

        replyBox("Your input for the next round")
    }

    private func replyBox(_ title: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
            TextEditor(text: $input)
                .font(.system(size: 16))
                .frame(height: 110)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.3)))
        }
    }

    private var planButtons: some View {
        HStack {
            Button("Open Issue") { state.open(pr) }
            if run.taskURL != nil {
                Button("Open Task") { state.openAgentTask(pr) }
            }
            Button("Retry") {
                state.retryPlan(pr)
                dismiss()
            }
            .help("run this round again with the same inputs, replacing its result")
            if run.previous != nil {
                Button("Revert") { state.revertPlan(pr) }
                    .help("go back to the previous round's result")
            }
            Button("Clear") {
                state.clearAgentRun(pr)
                dismiss()
            }
            .help("forget this plan; the next run starts from the first round")
            Spacer()
            Button("Close") { dismiss() }
            if run.phase == .done, run.planStatus == .complete {
                if run.planApproved == true {
                    Button("Unapprove") { state.setPlanApproved(pr, false) }
                        .help("take back approval for this plan")
                } else {
                    Button("Approve Plan") {
                        state.setPlanApproved(pr, true)
                        dismiss()
                    }
                    .disabled(hasInput)
                    .help(!hasInput
                        ? "approve this plan"
                        : "you've typed input for the agent. send it with Next Round, or clear it, before approving")
                }
            }
            if run.phase == .done, run.planState != nil {
                Button("Next Round") {
                    state.continuePlan(pr, input: AgentPrompt.planResponse(notes: input, explain: explain, answers: answers))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .help("send the current plan and your input to a new planning round")
            }
        }
    }

    private var autofixButtons: some View {
        HStack {
            if run.taskURL != nil {
                Button("Open on GitHub") { state.openAgentTask(pr) }
            }
            Button("Start Over") {
                state.clearAgentRun(pr)
                state.startAgent(pr)
                dismiss()
            }
            .disabled(!state.canRunAgent(pr))
            .help("forget these findings and run autofix fresh")
            Button("Clear") {
                state.clearAgentRun(pr)
                dismiss()
            }
            Spacer()
            if run.phase == .done, !run.unacknowledged.isEmpty {
                Button("Approve All (\(run.unacknowledged.count))") {
                    state.approveFindings(pr, run.unacknowledged.map(\.id))
                }
                .help(run.needsApproval == true
                    ? "you've read what the agent shipped on this ready PR. pending thread resolves and description updates are applied once everything is approved"
                    : "mark every finished or declined item as seen")
            }
            if run.phase == .done, run.issues != nil {
                Button("Close") { dismiss() }
                let reply = AgentPrompt.autofixResponse(run.issues ?? [], responses: responses, notes: input)
                Button("Next Round") {
                    state.continueAutofix(pr, input: reply)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!state.canRunAgent(pr) || reply.isEmpty)
                .help("send these findings and your response to a new autofix round on this branch")
            } else {
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
            content()
        }
    }

    private func markdown(_ text: String) -> some View {
        Text((try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text))
            .font(.system(size: 16))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var sorted: [AgentIssue] {
        (run.issues ?? []).sorted { a, b in
            let aOpen = a.status.needsYou || run.awaitingApproval(a)
            let bOpen = b.status.needsYou || run.awaitingApproval(b)
            if aOpen != bOpen { return aOpen }
            return a.id < b.id
        }
    }
}

struct AgentIssueRow: View {
    let issue: AgentIssue
    let redacted: Bool
    var interactive = false
    var approval: Bool? = nil
    var onApprove: () -> Void = {}
    @Binding var response: IssueResponse
    @State private var addingFeedback = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(issue.status.label)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(tint)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(tint.opacity(0.14), in: Capsule())
                Text(redacted ? Redactor.title(issue.title, true) : issue.title)
                    .font(.system(size: 17, weight: .semibold))
            }
            if !issue.description.isEmpty, !redacted {
                Text(issue.description)
                    .font(.system(size: 16))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if interactive {
                controls
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(issue.status.needsYou ? 0.10 : 0.05), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private var controls: some View {
        switch issue.status {
        case .blocked:
            EmptyView()
        case .proposal:
            HStack(spacing: 6) {
                decisionButton("Accept", .accept, symbol: "checkmark")
                decisionButton("Reject", .reject, symbol: "xmark")
                explainButton
            }
            .padding(.top, 2)
            if response.decision == .reject {
                feedbackField("What should happen instead?")
            }
        case .humanInput:
            explainButton
                .padding(.top, 2)
            if response.decision != .explain {
                feedbackField("Your reply")
            }
        case .complete where approval == false, .rejected where approval == false:
            HStack(spacing: 6) {
                Button(action: onApprove) {
                    Label("Approve", systemImage: "checkmark")
                        .font(.system(size: 14, weight: .semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .foregroundStyle(Color.green)
                        .background(Color.secondary.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
                .help(issue.status == .complete ? "you've seen this change, which is already pushed" : "you agree with not acting on this")
                if !addingFeedback, response.feedback.isEmpty {
                    Button("Push Back") { addingFeedback = true }
                        .buttonStyle(.link)
                        .font(.system(size: 14))
                }
                explainButton
            }
            .padding(.top, 2)
            if addingFeedback || !response.feedback.isEmpty {
                feedbackField("What should change? Sent with Next Round")
            }
        case .complete, .rejected:
            if approval == true {
                Label("approved", systemImage: "checkmark.seal.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.green)
            }
            if addingFeedback || !response.feedback.isEmpty {
                feedbackField("Feedback")
            } else {
                Button("Add Feedback") { addingFeedback = true }
                    .buttonStyle(.link)
                    .font(.system(size: 14))
            }
        }
    }

    private var explainButton: some View {
        ExplainButton(selected: Binding(
            get: { response.decision == .explain },
            set: { response.decision = $0 ? .explain : nil }
        ))
    }

    private func decisionButton(_ title: String, _ decision: IssueResponse.Decision, symbol: String) -> some View {
        let selected = response.decision == decision
        return Button {
            response.decision = selected ? nil : decision
        } label: {
            Label(title, systemImage: symbol)
                .font(.system(size: 14, weight: .semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .foregroundStyle(selected ? Color.white : decision == .accept ? Color.green : Color.red)
                .background(selected ? (decision == .accept ? Color.green : Color.red) : Color.secondary.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func feedbackField(_ prompt: String) -> some View {
        TextField(prompt, text: $response.text, axis: .vertical)
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 16))
            .lineLimit(1...5)
    }

    private var tint: Color {
        switch issue.status {
        case .humanInput: return .purple
        case .proposal: return .blue
        case .complete: return .green
        case .blocked, .rejected: return .secondary
        }
    }
}

struct AskAutofixSheet: View {
    let pr: WorkItem
    let state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var request = ""

    var body: some View {
        SheetScaffold(kind: .askAutofix, pr: pr, state: state) {
            Text(state.agentRuns[pr.key]?.issues != nil
                 ? "Starts the next autofix round on this branch with your request, along with the last round's findings."
                 : "Starts an autofix run on this branch with your autofix prompt plus this request.")
                .font(.system(size: 14))
                .fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $request)
                .font(.system(size: 16))
                .frame(height: 140)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.3)))
        } footer: {
            Spacer()
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Start") {
                state.askAutofix(pr, request: request)
                dismiss()
            }
            .keyboardShortcut(.defaultAction)
            .disabled(request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }
}

struct BodyChangeView: View {
    let run: AgentRun
    let previous: String
    let redacted: Bool
    let undo: () -> Void
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("Updated the PR description as you", systemImage: "doc.text")
                    .foregroundStyle(.green)
                    .font(.system(size: 16, weight: .semibold))
                Spacer()
                Button("Undo", action: undo)
                    .help("put back the description from before this round")
            }
            if !redacted {
                if let summary = run.bodySummary {
                    Text(summary)
                        .font(.system(size: 16))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let new = run.newBody {
                    let diff = AgentPrompt.bodyDiff(from: previous, to: new)
                    DisclosureGroup("Changed lines (\(diff.removed.count) removed, \(diff.added.count) added)", isExpanded: $expanded) {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(diff.removed.enumerated()), id: \.offset) { _, line in
                                Text("− " + line).foregroundStyle(.red)
                            }
                            ForEach(Array(diff.added.enumerated()), id: \.offset) { _, line in
                                Text("+ " + line).foregroundStyle(.green)
                            }
                        }
                        .font(.system(size: 14, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 4)
                    }
                    .font(.system(size: 14))
                }
            }
        }
        .padding(10)
        .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct WebSettings: View {
    @AppStorage(WebServer.enabledKey) private var enabled = false
    @AppStorage(WebServer.portKey) private var port = 8443
    @State private var server = WebServer.shared
    @State private var devices: [WebDevice] = []
    @State private var code: (code: String, expires: Date)?
    @State private var fingerprint = WebCertificate.fingerprint()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Serve Pull List to devices on my local network", isOn: $enabled)
                .onChange(of: enabled) { _, on in
                    if on { server.start() } else { server.stop() }
                    fingerprint = WebCertificate.fingerprint()
                }
            Text("HTTPS only, and only to this Mac and private home-network addresses. Tailscale and other public or carrier addresses are refused, so for remote access use a tunnel you control (for example ssh -L). Each device pairs once with a code from here.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Text("Port")
                TextField("8443", value: $port, format: .number.grouping(.never))
                    .frame(width: 80)
                    .disabled(server.running)
                Spacer()
                Label(server.running ? "Running" : "Stopped", systemImage: server.running ? "circle.fill" : "circle")
                    .foregroundStyle(server.running ? .green : .secondary)
            }
            if let error = server.lastError {
                Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
            if server.running {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(server.urls, id: \.self) { Text($0).font(.system(.callout, design: .monospaced)).textSelection(.enabled) }
                }
            }
            if let fingerprint {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Certificate SHA-256 (check it matches when your browser warns about the certificate)").font(.caption).foregroundStyle(.secondary)
                    Text(fingerprint).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                }
            }
            Divider()
            HStack {
                Button("Pair a Device") {
                    Task { code = await WebAuth.shared.newPairingCode() }
                }
                .disabled(!server.running)
                if let code {
                    Text(code.code).font(.system(size: 22, weight: .bold, design: .monospaced)).textSelection(.enabled)
                    Text("expires \(code.expires.formatted(date: .omitted, time: .shortened)), 5 tries").font(.caption).foregroundStyle(.secondary)
                }
            }
            Text("Paired devices").font(.headline)
            if devices.isEmpty {
                Text("None yet.").foregroundStyle(.secondary)
            }
            ForEach(devices) { device in
                HStack {
                    VStack(alignment: .leading) {
                        Text(device.name)
                        Text("paired \(device.pairedAt.formatted(date: .abbreviated, time: .shortened))" + (device.lastSeen.map { ", last seen \($0.formatted(date: .abbreviated, time: .shortened))" } ?? ""))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Revoke") {
                        Task {
                            await WebAuth.shared.revoke(device.id)
                            devices = await WebAuth.shared.list()
                        }
                    }
                }
            }
            Spacer()
        }
        .padding(20)
        .task {
            while !Task.isCancelled {
                devices = await WebAuth.shared.list()
                if code != nil, await !WebAuth.shared.pairingActive() { code = nil }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }
}

struct AutofixNotesSheet: View {
    let pr: WorkItem
    let state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var notes = ""

    var body: some View {
        SheetScaffold(kind: .notes, pr: pr, state: state) {
            Text("Standing guidance for this pull request. It's added to every autofix run on it, including follow-up rounds, Ask Autofix and codespace test fixes.")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $notes)
                .font(.system(size: 16))
                .frame(height: 180)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.3)))
        } footer: {
            Button("Clear") { notes = "" }
                .disabled(notes.isEmpty)
            Spacer()
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Save") {
                let text = notes.trimmingCharacters(in: .whitespacesAndNewlines)
                state.update(pr) { $0.autofixNotes = text }
                dismiss()
            }
            .keyboardShortcut(.defaultAction)
        }
        .onAppear { notes = state.annotation(for: pr).autofixNotes }
    }
}

struct ChatSheet: View {
    let pr: WorkItem
    let state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @FocusState private var focused: Bool

    private var chat: ChatThread? { state.chats[pr.key] }

    var body: some View {
        SheetScaffold(kind: .chat, pr: pr, state: state, detail: AgentDispatch.model(for: .chat)) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if chat?.messages.isEmpty ?? true {
                            Text("Ask anything about this \(pr.isIssue ? "issue" : "pull request"). Copilot reads it and the code first, so the first answer takes a little while.")
                                .font(.system(size: 15))
                                .foregroundStyle(.secondary)
                        }
                        ForEach(chat?.messages ?? []) { message in
                            bubble(message).id(message.id)
                        }
                        if chat?.isRunning == true {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text(chat?.progress ?? "thinking").font(.system(size: 14)).foregroundStyle(.secondary).lineLimit(1)
                            }
                            .id("progress")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
                }
                .frame(minHeight: 320, maxHeight: 520)
                .onChange(of: chat?.messages.count) { _, _ in
                    withAnimation { proxy.scrollTo(chat?.isRunning == true ? AnyHashable("progress") : AnyHashable(chat?.messages.last?.id), anchor: .bottom) }
                }
                .onAppear { proxy.scrollTo(chat?.messages.last?.id, anchor: .bottom) }
            }
            HStack(alignment: .bottom) {
                TextField("Message", text: $draft, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 16))
                    .lineLimit(1...6)
                    .focused($focused)
                    .onSubmit(send)
                Button("Send", action: send)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(chat?.isRunning == true || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        } footer: {
            if chat?.isRunning == true {
                Button("Stop") { state.stopChat(pr) }
            }
            Button("New Conversation") { state.clearChat(pr) }
                .disabled(chat == nil)
            Spacer()
            Button("Close") { dismiss() }
                .keyboardShortcut(.cancelAction)
            if chat?.awaitingDone == true {
                Button("Done") {
                    state.settleChat(pr)
                    dismiss()
                }
                .help("you're finished with this answer; the pr or issue goes back to its normal next step")
            }
        }
        .onAppear { focused = true }
    }

    private func send() {
        guard chat?.isRunning != true else { return }
        state.sendChat(pr, draft)
        draft = ""
    }

    @ViewBuilder
    private func bubble(_ message: ChatThread.Message) -> some View {
        let mine = message.role == .me
        HStack {
            if mine { Spacer(minLength: 60) }
            Group {
                if message.role == .copilot {
                    Text((try? AttributedString(markdown: message.text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(message.text))
                } else {
                    Text(message.text)
                }
            }
            .font(.system(size: 16))
            .foregroundStyle(message.role == .error ? Color.red : Color.primary)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .padding(10)
            .background(mine ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
            if !mine { Spacer(minLength: 60) }
        }
    }
}

struct TestResultsSheet: View {
    let pr: WorkItem
    let test: CodespaceTest
    let state: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SheetScaffold(kind: .test, pr: pr, state: state) {
            Label(statusText, systemImage: statusSymbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(statusTint)
            if let stack = test.stack, stack.count > 1, !state.redacted {
                Text("Tested together with " + stack.filter { $0 != pr.key }.joined(separator: ", "))
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
            if !state.redacted {
                if test.status == .running, let progress = test.progress {
                    Text(progress).font(.system(size: 16))
                }
                if let summary = test.summary {
                    Text(summary).font(.system(size: 16)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                if let problems = test.problems, !problems.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Problems (sent to autofix)").font(.system(size: 14, weight: .semibold)).textCase(.uppercase)
                        ForEach(Array(problems.enumerated()), id: \.offset) { _, problem in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(problem.title).font(.system(size: 16, weight: .semibold))
                                Text(problem.detail).font(.system(size: 15)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                if let count = test.screenshots, count > 0 {
                    Text("\(count) screenshot\(count == 1 ? "" : "s") in the PR description").font(.system(size: 14))
                }
                if let details = test.details, !details.isEmpty {
                    ScrollView {
                        Text(details)
                            .font(.system(size: 13, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 300)
                }
                if let name = test.codespace {
                    Text("Codespace: \(name)").font(.system(size: 14))
                }
            }
        } footer: {
                if let link = test.previewURL, let url = URL(string: link) {
                    Button("Open Preview") { NSWorkspace.shared.open(url) }
                }
                if test.needsFix || test.couldNotRun {
                    Button("Fix with Autofix") {
                        state.fixTest(pr, auto: false)
                        dismiss()
                    }
                    .disabled(state.agentRuns[pr.key]?.isActive == true || !state.canRunAgent(pr))
                }
                Button(test.status == .running ? "Restart" : "Test Again") {
                    state.retest(pr)
                    dismiss()
                }
                .disabled(!state.canTest(pr))
                if test.status != .skipped && test.status != .passed {
                    Button("Skip Test") {
                        state.skipTest(pr)
                        dismiss()
                    }
                }
                Button("Clear") {
                    state.clearTest(pr)
                    dismiss()
                }
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.defaultAction)
        }
    }

    private var statusText: String {
        switch test.status {
        case .queued: return "Waiting for a free codespace"
        case .running: return "Testing in a codespace"
        case .passed: return (test.problems ?? []).isEmpty ? "Passed" : "Passed, with problems"
        case .failed: return "Failed"
        case .blocked: return "Couldn't test"
        case .interrupted: return "Stopped before finishing"
        case .skipped: return "Skipped"
        }
    }

    private var statusSymbol: String {
        switch test.status {
        case .queued, .running: return "hourglass"
        case .passed: return "checkmark.seal.fill"
        case .failed: return "xmark.octagon.fill"
        case .blocked, .interrupted: return "exclamationmark.triangle.fill"
        case .skipped: return "forward.fill"
        }
    }

    private var statusTint: Color {
        switch test.status {
        case .queued, .running: return .teal
        case .passed: return .green
        case .failed: return .red
        case .blocked, .interrupted: return .purple
        case .skipped: return .secondary
        }
    }
}

struct ExplainButton: View {
    @Binding var selected: Bool

    var body: some View {
        Button { selected.toggle() } label: {
            Label("Explain Simpler", systemImage: "text.bubble")
                .font(.system(size: 14, weight: .semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .foregroundStyle(selected ? Color.white : Color.purple)
                .background(selected ? Color.purple : Color.secondary.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
        .help("ask the agent to explain this again in plainer language before you decide")
    }
}

struct AgentSettings: View {
    enum Page: Hashable {
        case general, workflow, codespaces, web
        case agent(AgentKind)
    }

    @State private var page: Page? = .general

    var body: some View {
        NavigationSplitView {
            List(selection: $page) {
                Label("General", systemImage: "gearshape").tag(Page.general)
                Label("Workflow", systemImage: "list.bullet.rectangle").tag(Page.workflow)
                Label("Codespaces", systemImage: "shippingbox").tag(Page.codespaces)
                Label("Web", systemImage: "network").tag(Page.web)
                Section("Agents") {
                    ForEach(AgentKind.allCases, id: \.self) { kind in
                        Label(kind.title, systemImage: kind.symbol).tag(Page.agent(kind))
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 240)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            ScrollView {
                switch page ?? .general {
                case .general: GeneralSettings()
                case .workflow: WorkflowSettings(state: .shared)
                case .codespaces: CodespaceSettings(state: .shared)
                case .web: WebSettings()
                case .agent(let kind): AgentSettingsDetail(kind: kind).id(kind)
                }
            }
            .navigationTitle(title)
        }
        .frame(minWidth: 860, minHeight: 620)
    }

    private var title: String {
        switch page ?? .general {
        case .general: return "General"
        case .workflow: return "Workflow"
        case .codespaces: return "Codespaces"
        case .web: return "Web"
        case .agent(let kind): return kind.title
        }
    }
}

struct AgentSettingsDetail: View {
    let kind: AgentKind
    @AppStorage(FocusRequest.scopeKey) private var scope = "*"
    @State private var draftScope = ""
    @AppStorage private var environment: String
    @AppStorage private var model: String
    @State private var models = AgentModels.cached

    init(kind: AgentKind) {
        self.kind = kind
        _environment = AppStorage(wrappedValue: AgentDispatch.environment(for: kind).rawValue, AgentDispatch.environmentKey(kind))
        _model = AppStorage(wrappedValue: "", AgentDispatch.modelKey(kind))
    }

    private var places: [AgentEnvironment] {
        if kind == .watch { return kind.environments }
        guard kind == .focus else { return AgentEnvironment.allCases }
        guard let target = RepositoryScope(rawValue: scope),
              FocusRequest.pool(for: target, in: AppState.shared.codespaces.pools) != nil else { return [.cli] }
        return kind.environments
    }

    private var chosen: AgentEnvironment {
        let saved = AgentDispatch.environment(for: kind)
        return places.contains(saved) ? saved : .cli
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if kind == .focus {
                HStack {
                    TextField("Applies to", text: $draftScope, prompt: Text("owner/repo, owner, or *"))
                        .onChange(of: scope, initial: true) { draftScope = scope }
                    Button("Apply") {
                        if let target = RepositoryScope(rawValue: draftScope) { scope = target.rawValue }
                    }
                    .disabled(RepositoryScope(rawValue: draftScope) == nil || draftScope == scope)
                }
                Text("Use owner/repo, owner, or * for all repositories. This also applies on this Mac.")
                    .font(.caption)
                if !places.contains(.codespace) {
                    Text("Only This Mac is available. Enable an agent group covering \(scope) in Settings > Codespaces.")
                        .font(.callout)
                }
            }
            Picker("Runs on", selection: kind == .focus ? Binding(get: { chosen.rawValue }, set: { environment = $0 }) : $environment) {
                ForEach(places) { place in
                    Text(place.label).tag(place.rawValue)
                        .selectionDisabled(kind.unsupported(in: place) != nil)
                }
            }
            .fixedSize()
            Text(kind.access(in: chosen))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(places.filter { kind.unsupported(in: $0) != nil }) { place in
                Text("\(place.label) isn't available: \(kind.unsupported(in: place) ?? "")")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if chosen == .cli, !CLIRunner.isAvailable {
                Text("The copilot cli isn't installed. Install it with brew install copilot-cli.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Picker("Model", selection: $model) {
                Text("Default (\(AgentClient.model ?? "Auto"))").tag("")
                Divider()
                ForEach(models) { Text($0.name).tag($0.id) }
                if !model.isEmpty, !models.contains(where: { $0.id == model }) {
                    Text("\(model) (not currently enabled)").tag(model)
                }
            }
            .fixedSize()
            .disabled(chosen == .app)
            .task { models = await AgentModels.refresh() }
            if chosen == .app {
                Text("The Copilot app chooses its own model.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if kind.usesExtraRepos, chosen != .cloud {
                ExtraRepositoriesEditor(kind: kind)
            }
            if kind == .test || chosen == .codespace {
                Text(kind == .test
                     ? "Tests require a matching test group in Settings > Codespaces."
                     : "If no enabled agent group matches the repository, this runs using Copilot CLI on this Mac.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Divider()
            AgentPromptEditor(kind: kind, title: "\(kind.title) prompt", detail: Self.promptHelp(kind))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
    }

    static func promptHelp(_ kind: AgentKind) -> String {
        switch kind {
        case .focus: return "Pull List adds the board summary and asks for one item or no pick."
        case .watch: return "Pull List adds merged PRs, flags and rollout progress. Instructions can't grant tool access."
        case .autofix: return "Sent to the agent when you start autofix on a pull request. {url}, {repo}, {number}, {head} and {base} are filled in."
        case .fixhelp: return "Used instead of autofix once a pr is ready for review. The first round only proposes: Pull List tells it not to commit, push, post, resolve or edit anything, and to report every change as a proposal. Next Round makes only what you accepted. {url}, {repo}, {number}, {head} and {base} are filled in."
        case .plan: return "Sent to the agent for each planning round. {url}, {repo}, {number} and {base} are filled in, {lastRound} gets the previous round's JSON (or \"first round\") and {humanInput} gets your comments (or \"none\"). Either is added at the end if missing. Pull List always adds the reply format (the plan JSON's fields, status meanings and question rules), so the prompt doesn't need to describe it."
        case .build: return "Sent to the agent when you click build on a planned issue. It starts from the default branch and opens a pull request; Pull List doesn't read a reply. {url}, {repo}, {number} and {base} are filled in, and {plan} gets the plan's JSON (added at the end if missing)."
        case .adr: return "Sent to the agent when you click draft ADR on a planned issue whose plan chose the ADR path. It starts from the default branch, writes the ADR following the repo's conventions, and opens a draft pull request; after that it's an ordinary pull request. {url}, {repo}, {number} and {base} are filled in, and {plan} gets the plan's JSON (added at the end if missing)."
        case .test: return "Runs for draft PRs covered by a test group. {url}, {repo}, {number}, {head} and {base} are filled in. {codespace} is the assigned Codespace. Tests wait when all matches are busy. Pull List adds a fresh working directory and instructions for the reply (passed, failed or blocked, with a summary and details). A failed test sends its findings to autofix and is tested again after."
        case .chat: return "Sent ahead of your first message when you choose Ask Copilot… on a pull request or issue. It runs in a checkout of the pr's branch (or the repo's default branch for issues), and later messages continue the same session. {url}, {repo}, {number}, {head} and {base} are filled in."
        }
    }
}

private struct ExtraRepositoriesEditor: View {
    let kind: AgentKind
    @AppStorage private var global: String
    @State private var overrides: [String: String]
    @State private var newScope = ""

    init(kind: AgentKind) {
        self.kind = kind
        _global = AppStorage(wrappedValue: "", AgentDispatch.reposKey(kind))
        _overrides = State(initialValue: AgentDispatch.repoOverrides(for: kind))
    }

    private var scope: String? {
        guard let key = RepositoryScope(rawValue: newScope)?.rawValue, key != "*", overrides[key] == nil else { return nil }
        return key
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Extra repos").font(.headline)
            Text("The agent can access these repos alongside the item's own repo. Pull List uses the first list that applies: repository, owner, then default. Leave an override empty for no extra repos.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            repoField("Default", text: $global)
            ForEach(overrides.keys.sorted(), id: \.self) { key in
                HStack {
                    repoField(key, text: Binding(get: { overrides[key] ?? "" }, set: { overrides[key] = $0 }))
                    Button("Remove") { overrides.removeValue(forKey: key) }
                }
            }
            HStack {
                TextField("Owner or owner/repo", text: $newScope)
                Button("Add override") {
                    guard let scope else { return }
                    overrides[scope] = ""
                    newScope = ""
                }
                .disabled(scope == nil)
            }
            if !newScope.isEmpty, scope == nil {
                Text("Enter an owner or owner/repo that doesn't already have an override.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .onChange(of: overrides) {
            UserDefaults.standard.set(overrides, forKey: AgentDispatch.repoOverridesKey(kind))
        }
    }

    private func repoField(_ label: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading) {
            LabeledContent(label) {
                TextField(label, text: text, prompt: Text("owner/api, owner/docs")).labelsHidden()
            }
            let invalid = ExtraRepositories(text.wrappedValue).invalid
            if !invalid.isEmpty {
                Text("Ignored (use owner/repo): \(invalid.joined(separator: ", "))")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }
}

struct GeneralSettings: View {
    @Bindable var state = AppState.shared
    @AppStorage(AgentPrompt.generalKey) private var prompt: String?
    @AppStorage(AgentClient.modelKey) private var model = ""
    @AppStorage(CLIRunner.clonesKey) private var clones = ""
    @State private var models = AgentModels.cached

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Board color scheme", selection: $state.boardColorScheme) {
                Text("Interaction Based").tag(BoardColorScheme.interactionBased)
                Text("Classic").tag(BoardColorScheme.classic)
            }
            .fixedSize()
            Picker("Default model", selection: $model) {
                Text("Auto").tag("")
                Divider()
                ForEach(models) { Text($0.name).tag($0.id) }
                if !model.isEmpty, !models.contains(where: { $0.id == model }) {
                    Text("\(model) (not currently enabled)").tag(model)
                }
            }
            .fixedSize()
            .task { models = await AgentModels.refresh() }
            Text("Used by every agent that doesn't pick its own model under Agents. Auto lets GitHub choose. The list is the chat models currently enabled for your Copilot account.")
                .font(.caption)
                .foregroundStyle(.secondary)
            LabeledContent("Local clones folder") {
                TextField("Local clones folder", text: $clones, prompt: Text("~/workspace"))
                    .labelsHidden()
            }
            Text("Agents on this Mac use worktrees from clones here. Pull List looks in owner/repo first, then repo if its origin matches. New clones use owner/repo, or owner+repo if owner is already a clone.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Divider()
            SettingsTransferView(state: state)
            Divider()
            Text("General instructions")
                .font(.headline)
            Text("Added to every agent's prompt, before its own. Use it for standing preferences, like coding conventions or how you want things explained. The same placeholders work here. For instructions loaded into the cloud agent's system prompt instead, add .copilot/copilot-instructions.md to a dotfiles repo and turn it on under Copilot > Cloud in your GitHub settings.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextEditor(text: Binding(
                get: { prompt ?? AgentPrompt.defaultGeneralPrompt },
                set: { prompt = $0 == AgentPrompt.defaultGeneralPrompt ? nil : $0 }
            ))
            .font(.system(size: 12, design: .monospaced))
            .frame(minHeight: 220)
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.3)))
            HStack {
                Spacer()
                Button("Clear") { prompt = "" }
                    .disabled(prompt == "")
                Button("Restore Default") { prompt = nil }
                    .disabled(prompt == nil)
            }
        }
        .padding(20)
    }
}

struct AgentPromptEditor: View {
    let kind: AgentKind
    let title: String
    let detail: String
    @AppStorage private var prompt: String

    init(kind: AgentKind, title: String, detail: String) {
        self.kind = kind
        self.title = title
        self.detail = detail
        _prompt = AppStorage(wrappedValue: "", AgentPrompt.key(kind))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.headline)
            Text(kind.isFix ? detail + " Pull List always adds instructions for the reply format." : detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextEditor(text: Binding(
                get: { prompt.isEmpty ? AgentPrompt.defaultPrompt(kind) : prompt },
                set: { prompt = $0 == AgentPrompt.defaultPrompt(kind) ? "" : $0 }
            ))
            .font(.system(size: 12, design: .monospaced))
            .frame(minHeight: 220)
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.3)))
            HStack {
                Spacer()
                Button("Restore Default") { prompt = "" }
                    .disabled(prompt.isEmpty)
            }
        }
    }
}
