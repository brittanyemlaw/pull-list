import SwiftUI

struct CodespaceSettings: View {
    let state: AppState
    @State private var editing: PoolDraft?

    private var settings: CodespacePools { state.codespaces }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Codespace groups").font(.headline)
                Spacer()
                if settings.checking { ProgressView().controlSize(.small) }
                Button("Refresh") { state.refreshCodespacePool(force: true) }
                    .disabled(settings.checking || !settings.pools.contains(where: \.enabled))
                Button("Add Group…") { editing = PoolDraft() }
            }
            if !settings.pools.contains(where: \.enabled) {
                Text("Codespaces are off. Add or enable a group to run tests or agents in Codespaces. Agents without a matching group run on this Mac.")
            }
            Text("Each role uses the most specific enabled group: repository, then owner, then all repositories. Choose where each agent runs under Agents.")
            Text("All groups share the five running slots on your GitHub account. If a job needs a slot, Pull List may stop the least recently used Codespace in any enabled group that isn't running a Pull List job, even if you started it yourself.")
            Text("Enabled groups allow background listing and read-only SSH checks of Pull List test checkouts. Jobs can start Codespaces and create checkouts under \(CodespaceRunner.root). Tests may stop a Codespace they started. Running Codespaces can incur charges.")
                .foregroundStyle(.secondary)
            if settings.pools.contains(where: { $0.enabled && $0.agents }) {
                Text("Group refreshes check free space on /workspaces over SSH without starting stopped agent Codespaces or removing worktrees. Before launching an agent, Pull List checks again. When space is low, it removes idle Pull List agent worktrees, including local changes. Branches stay in their clones, and chats check out again when resumed.")
                    .foregroundStyle(.secondary)
            }
            if settings.pools.contains(where: { $0.enabled && $0.tests }) {
                Text("Before launching a test, Pull List checks disk space and may remove idle Pull List test worktrees, including local build files. Other checkouts and shared tool installations are left alone.")
                    .foregroundStyle(.secondary)
            }
            if let error = settings.error { Text(error).foregroundStyle(.orange) }
            if settings.pools.contains(where: { $0.enabled && $0.tests }), !CLIRunner.isAvailable {
                Text("Tests need Copilot CLI on this Mac. Install it and run copilot login.").foregroundStyle(.orange)
            }
            ForEach(settings.pools) { pool in
                Divider()
                HStack {
                    Text(pool.scope.rawValue == "*" ? "All repositories" : pool.scope.rawValue).bold()
                    Text(pool.tests && pool.agents ? "Tests and agents" : pool.tests ? "Tests" : "Agents")
                    Spacer()
                    Button(pool.enabled ? "Disable" : "Enable") {
                        var changed = pool
                        changed.enabled.toggle()
                        save(changed)
                    }
                    Button("Edit…") { editing = PoolDraft(pool) }
                    Button("Remove", role: .destructive) {
                        settings.save(settings.pools.filter { $0.id != pool.id })
                        state.refreshCodespacePool(force: true)
                    }
                }
                Text(PoolDraft(pool).source).foregroundStyle(.secondary)
                if pool.agents {
                    switch pool.reservation {
                    case .automatic, .shared: Text("Automatic agent reservation")
                    case .dedicated(let name): Text("Dedicated agent Codespace: \(name)")
                    }
                }
                if !pool.enabled {
                    Text("Disabled")
                } else if settings.checkedAt != nil {
                    members(pool, routing: state.codespaceRouting)
                } else if settings.error == nil {
                    Text(settings.checking ? "Checking…" : "Refresh to see matching Codespaces.")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .sheet(item: $editing) { draft in
            PoolEditor(draft: draft, pools: settings.pools, save: save)
        }
    }

    private func save(_ pool: CodespacePool) {
        settings.save(settings.pools.filter { $0.id != pool.id } + [pool])
        state.refreshCodespacePool(force: true)
    }

    @ViewBuilder
    private func members(_ pool: CodespacePool, routing: CodespaceRouting) -> some View {
        let list = pool.members(in: routing.list)
        if let warning = pool.missing(in: routing.list) { Text(warning).foregroundStyle(.orange) }
        if pool.tests && !list.isEmpty && routing.tests(in: pool).isEmpty {
            Text("All matches are reserved for agents. Add another Codespace for tests.").foregroundStyle(.orange)
        }
        ForEach(list, id: \.name) { item in
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(item.name).monospaced().textSelection(.enabled)
                    Text(item.repository)
                    Spacer()
                    Text(item.state)
                    if routing.busyTests.contains(item.name) { Text("Testing") }
                    else if routing.busyAgents.contains(item.name) { Text("Agent running") }
                    else if routing.reservations.values.contains(item.name) { Text("Reserved for agents") }
                }
                if let snapshot = settings.snapshots[item.name] {
                    let prs = state.prsCheckedOut(in: item.name)
                    Text("Checked \(snapshot.probedAt.formatted(date: .omitted, time: .shortened)): " +
                         (prs.isEmpty ? "No open PRs checked out" : prs.map(\.key).joined(separator: ", ")))
                        .foregroundStyle(.secondary)
                }
            }
            .font(.callout)
        }
    }
}

struct PoolDraft: Identifiable, Equatable {
    enum Reservation { case automatic, dedicated }
    var id = UUID()
    var enabled = true
    var scope = ""
    var byName = false
    var source = ""
    var tests = true
    var agents = false
    var neverFallBack = false
    var reservation = Reservation.automatic
    var dedicated = ""

    init(_ pool: CodespacePool? = nil) {
        guard let pool else { return }
        id = pool.id
        enabled = pool.enabled
        scope = pool.scope.rawValue
        tests = pool.tests
        agents = pool.agents
        neverFallBack = pool.neverFallBack == true
        switch pool.source {
        case .repository(let repo): source = repo
        case .names(let names):
            byName = true
            source = names.joined(separator: ", ")
        }
        switch pool.reservation {
        case .automatic, .shared: reservation = .automatic
        case .dedicated(let name):
            reservation = .dedicated
            dedicated = name
        }
    }

    func pool() throws(CLIRunner.Failure) -> CodespacePool {
        guard let scope = RepositoryScope(rawValue: scope) else {
            throw .init(message: "Enter owner/repo, an owner, or * for all repositories.")
        }
        guard tests || agents else { throw .init(message: "Choose tests, agents, or both.") }
        let selected: CodespacePool.Source
        if byName {
            let names = source.split { $0 == "," || $0.isWhitespace }.map(String.init)
            guard !names.isEmpty, names.allSatisfy(CodespacePool.validName), names.count == Set(names).count else {
                throw .init(message: "Enter unique Codespace names separated by commas, not display names.")
            }
            selected = .names(names)
        } else {
            guard let repo = RepositoryScope(rawValue: source), repo.rawValue.contains("/") else {
                throw .init(message: "Enter the source repository as owner/repo.")
            }
            selected = .repository(repo.rawValue)
        }
        let choice: CodespacePool.Reservation
        switch agents ? reservation : .automatic {
        case .automatic: choice = .automatic
        case .dedicated:
            let name = dedicated.trimmingCharacters(in: .whitespacesAndNewlines)
            guard CodespacePool.validName(name) else { throw .init(message: "Enter a dedicated Codespace name.") }
            if case .names(let names) = selected, !names.contains(name) {
                throw .init(message: "Include the dedicated Codespace in the group's names.")
            }
            choice = .dedicated(name)
        }
        return CodespacePool(id: id, enabled: enabled, scope: scope, source: selected, tests: tests, agents: agents,
                             reservation: choice, neverFallBack: agents && neverFallBack ? true : nil)
    }
}

private struct PoolEditor: View {
    @State var draft: PoolDraft
    let pools: [CodespacePool]
    let save: (CodespacePool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var checking = false
    @State private var report = ""

    private var validation: String? {
        do { return try draft.pool().conflict(in: pools) }
        catch { return error.message }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Codespace group").font(.headline)
            Form {
                TextField("Applies to", text: $draft.scope, prompt: Text("owner/repo, owner, or *"))
                Picker("Source", selection: $draft.byName) {
                    Text("Repository").tag(false)
                    Text("Specific Codespaces").tag(true)
                }
                TextField(draft.byName ? "Names" : "Source repository", text: $draft.source,
                          prompt: Text(draft.byName ? "name-one, name-two" : "owner/repo"))
                if draft.byName { Text("Use the Name column from gh codespace list, not display names.").font(.caption) }
                Toggle("Test pull requests", isOn: $draft.tests)
                Toggle("Run agents", isOn: $draft.agents)
                if draft.agents {
                    Picker("Agent reservation", selection: $draft.reservation) {
                        Text("Automatic").tag(PoolDraft.Reservation.automatic)
                        Text("Dedicated").tag(PoolDraft.Reservation.dedicated)
                    }
                    if draft.reservation == .dedicated { TextField("Dedicated name", text: $draft.dedicated) }
                    Text("Agents always need a reserved Codespace. Choose Automatic to let Pull List pick one, or Dedicated to specify its name. Tests need a separate Codespace, even in other groups.")
                        .font(.caption)
                    Toggle("Never fall back to this Mac", isOn: $draft.neverFallBack)
                    Text("Allows typed web instructions for Autofix and Fixhelp in this group. Write jobs fail if the Codespace can't push to the primary repository.")
                        .font(.caption)
                }
                Toggle("Enable this group when saved", isOn: $draft.enabled)
            }
            .disabled(checking)
            Text("Verify lists Codespaces with gh and checks SSH and tools on running matches only. It doesn't start anything or run an agent. Saving an enabled group allows background checks and jobs.")
                .foregroundStyle(.secondary)
            if let validation { Text(validation).foregroundStyle(.orange) }
            if !report.isEmpty {
                ScrollView { Text(report).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(height: 100)
            }
            HStack {
                Button("Verify") { verify() }.disabled(checking || validation != nil)
                if checking { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    guard let pool = try? draft.pool() else { return }
                    save(pool)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(checking || validation != nil)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(20)
        .frame(width: 550)
        .onChange(of: draft) { report = "" }
    }

    private func verify() {
        guard let pool = try? draft.pool() else { return }
        checking = true
        Task {
            defer { checking = false }
            do {
                report = try await Task.detached { try CLIRunner.verify(pool) }.value.joined(separator: "\n")
            } catch {
                report = (error as? CLIRunner.Failure)?.message ?? error.localizedDescription
            }
        }
    }
}
