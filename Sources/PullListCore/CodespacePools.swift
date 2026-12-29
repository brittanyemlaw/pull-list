import Foundation
import Observation

@MainActor
@Observable
final class CodespacePools {
    private static let key = "codespacePools"
    private let defaults: UserDefaults
    private(set) var pools: [CodespacePool] = []
    private(set) var list: [CLIRunner.Codespace] = []
    private(set) var checkedAt: Date?
    private(set) var checking = false
    private(set) var snapshots: [String: CodespaceSnapshot] = [:]
    private(set) var error: String?
    private var preparing: [String: Task<Void, Error>] = [:]

    init(defaults: UserDefaults = .standard, loadSaved: Bool = true) {
        self.defaults = defaults
        guard loadSaved, let data = defaults.data(forKey: Self.key) else { return }
        do {
            pools = try JSONDecoder().decode([CodespacePool].self, from: data)
        } catch {
            self.error = "Couldn't read saved Codespace pools: \(error.localizedDescription)"
        }
    }

    func migrateLegacyPool(inventory: @Sendable @escaping () throws -> [CLIRunner.Codespace] = { try CLIRunner.codespaceInventory() }) async {
        // Even an empty saved list is an explicit choice, not a pre-pool installation.
        guard defaults.object(forKey: Self.key) == nil, !checking else { return }
        let reserved = defaults.string(forKey: "agentsCodespaceReserved")
        let tested = defaults.dictionary(forKey: "testedOn") as? [String: String] ?? [:]
        guard reserved != nil || !tested.isEmpty else { return }
        checking = true
        defer { checking = false }
        do {
            let items = try await Task.detached(operation: inventory).value
            guard defaults.object(forKey: Self.key) == nil else { return }
            let pool = try CodespacePool.legacyPool(in: items, reserved: reserved, tested: Set(tested.values))
            if let reserved, pool.reservation == .automatic {
                defaults.set(reserved, forKey: "agentsCodespaceReserved.\(pool.id)")
            }
            save([pool])
        } catch {
            if defaults.object(forKey: Self.key) == nil {
                self.error = (error as? CLIRunner.Failure)?.message ?? error.localizedDescription
            }
        }
    }

    func save(_ updated: [CodespacePool]) {
        for pool in updated {
            if let conflict = pool.conflict(in: updated) {
                error = conflict
                return
            }
        }
        do {
            store(updated, encoded: try JSONEncoder().encode(updated))
        } catch {
            self.error = "Couldn't save Codespace pools: \(error.localizedDescription)"
        }
    }

    func store(_ updated: [CodespacePool], encoded: Data) {
        defaults.set(encoded, forKey: Self.key)
        pools = updated
        list = []
        checkedAt = nil
        snapshots = [:]
        error = nil
    }

    func discover() async throws {
        let requested = pools
        guard requested.contains(where: \.enabled) else { return }
        do {
            let items = try await Task.detached { try CLIRunner.codespaces(for: requested) }.value
            guard pools == requested else { return }
            list = items
            checkedAt = Date()
            error = nil
        } catch {
            if pools == requested {
                self.error = (error as? CLIRunner.Failure)?.message ?? error.localizedDescription
            }
            throw error
        }
    }

    func routing(busyTests: Set<String>, busyAgents: Set<String>) -> CodespaceRouting {
        var kept: [UUID: String] = [:]
        for pool in pools where pool.enabled && pool.agents {
            let key = "agentsCodespaceReserved.\(pool.id)"
            kept[pool.id] = defaults.string(forKey: key)
        }
        let routing = CodespaceRouting(list: list, pools: pools, kept: kept,
                                       busyTests: busyTests, busyAgents: busyAgents.union(preparing.keys))
        for (id, name) in routing.reservations where name != kept[id] {
            defaults.set(name, forKey: "agentsCodespaceReserved.\(id)")
        }
        return routing
    }

    /// Serialize checkout setup per Codespace, not the agents themselves. They share a clone but never a worktree.
    func launch(_ selected: CLIRunner.Codespace, operation: @escaping @Sendable (String) async throws -> Void) async throws {
        let previous = preparing[selected.name]
        let task = Task.detached {
            if let previous {
                _ = await previous.result
            }
            try await CodespaceRunner.ensureStarted(selected)
            try CodespaceRunner.ensureDiskSpace(in: selected.name)
            try await operation(selected.name)
        }
        preparing[selected.name] = task
        defer {
            if preparing[selected.name] == task { preparing[selected.name] = nil }
        }
        try await task.value
    }

    func refresh(for state: AppState, force: Bool) async {
        guard !checking, pools.contains(where: \.enabled),
              force || checkedAt.map({ Date().timeIntervalSince($0) > 300 }) ?? true else { return }
        checking = true
        defer { checking = false }
        let requested = pools
        do { try await discover() } catch { return } // discover reports the error in Settings.
        guard requested == pools else { return }
        let routing = state.codespaceRouting
        let available = Set(pools.flatMap { routing.tests(in: $0).filter(\.available).map(\.name) })
        snapshots = snapshots.filter { available.contains($0.key) }
        let known = Set(state.pullRequests.filter { !$0.isIssue }.map { $0.repo.lowercased() })
        for name in available {
            guard requested == pools else { return }
            let checkouts = await Task.detached { CLIRunner.checkouts(in: name) }.value
            guard requested == pools else { return }
            if let checkouts {
                snapshots[name] = CodespaceSnapshot(probedAt: Date(), checkouts: checkouts.filter { known.contains($0.repo) })
            } else {
                snapshots[name] = nil
                error = "Couldn't check test worktrees in \(name). Verify SSH in the pool editor."
            }
        }
    }
}

extension AppState {
    func hasCodespaceRoute(for action: Step.Action, on pr: WorkItem) -> Bool {
        let kind: AgentKind
        switch action {
        case .plan: kind = .plan
        case .autofix, .fixTest: kind = pr.isDraft ? .autofix : .fixhelp
        case .build: kind = agentRuns[pr.key]?.path.kind ?? .build
        case .testCodespace: return canTest(pr)
        default: return true
        }
        return AgentDispatch.environment(for: kind) != .codespace || CodespacePool.match(pr.repo, role: .agents, in: codespaces.pools) != nil
    }

    func canChat(_ pr: WorkItem) -> Bool {
        !chatOnMac(pr) || CLIRunner.isAvailable
    }

    func testPool(for repo: String) -> CodespacePool? {
        guard !testsDisabled(in: repo) else { return nil }
        return CodespacePool.match(repo, role: .tests, in: codespaces.pools)
    }

    func canTest(_ pr: WorkItem) -> Bool {
        pr.originHead != nil && testPool(for: pr.repo) != nil && CLIRunner.isAvailable
    }

    var codespaceRouting: CodespaceRouting {
        let bases = agentRuns.values.flatMap { [$0.cliBase, $0.buildCLIBase].compactMap { $0 } } + chats.values.compactMap(\.base)
        var agents = Set(bases.compactMap { CodespaceRunner.remote($0)?.codespace })
        if let name = focus.codespace { agents.insert(name) }
        return codespaces.routing(busyTests: testCodespacesInUse, busyAgents: agents)
    }

    var codespaceUsage: (inUse: Int, total: Int, queued: Int)? {
        guard codespaces.checkedAt != nil || !testCodespacesInUse.isEmpty else { return nil }
        let routing = codespaceRouting
        let names = Set(codespaces.pools.flatMap { routing.tests(in: $0).map(\.name) }).union(routing.busyTests)
        guard !names.isEmpty else { return nil }
        return (names.intersection(routing.busy).count, names.count, codespaceTests.values.filter { $0.status == .queued }.count)
    }

    func refreshCodespacePool(force: Bool = false) {
        guard codespaces.pools.contains(where: \.enabled) else { return }
        Task { await codespaces.refresh(for: self, force: force) }
    }

    func runInCodespace(for repo: String, pinned: String? = nil,
                        operation: @escaping @Sendable (String) async throws -> Void,
                        onFailure: @escaping @MainActor (String) -> Void) {
        guard let pool = CodespacePool.match(repo, role: .agents, in: codespaces.pools) else {
            onFailure("Enable a pool for agents covering \(repo) in Settings > Codespaces.")
            return
        }
        Task {
            do {
                try await codespaces.discover()
                guard pool == CodespacePool.match(repo, role: .agents, in: codespaces.pools) else {
                    throw CLIRunner.Failure(message: "The pool for \(repo) changed. Retry to use its current settings.")
                }
                let selected = try codespaceRouting.agent(in: pool, pinned: pinned)
                try await codespaces.launch(selected, operation: operation)
            } catch {
                onFailure((error as? CLIRunner.Failure)?.message ?? error.localizedDescription)
            }
        }
    }
}
