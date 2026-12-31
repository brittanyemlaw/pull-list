import Foundation
import Observation

@MainActor
@Observable
final class CodespacePools {
    typealias Inventory = @Sendable ([CodespacePool]) throws -> [CLIRunner.Codespace]
    private static let key = "codespacePools"
    private let defaults: UserDefaults
    @ObservationIgnored var now: () -> Date = { Date() }
    private(set) var pools: [CodespacePool] = []
    private(set) var list: [CLIRunner.Codespace] = []
    private(set) var checkedAt: Date?
    private var refreshedAt: Date?
    private var revision = 0
    private(set) var agentDisks: [String: AgentDisk] = [:]
    private(set) var checking = false
    private(set) var snapshots: [String: CodespaceSnapshot] = [:]
    private(set) var error: String?
    private var preparing: [String: Task<Void, Error>] = [:]
    @ObservationIgnored private let rotation = CodespaceRotation()

    init(defaults: UserDefaults = .standard, loadSaved: Bool = true) {
        self.defaults = defaults
        guard loadSaved, let data = defaults.data(forKey: Self.key) else { return }
        do {
            pools = try JSONDecoder().decode([CodespacePool].self, from: data)
        } catch {
            self.error = "Couldn't read saved Codespace groups: \(error.localizedDescription)"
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
            self.error = "Couldn't save Codespace groups: \(error.localizedDescription)"
        }
    }

    func store(_ updated: [CodespacePool], encoded: Data) {
        defaults.set(encoded, forKey: Self.key)
        revision += 1
        pools = updated
        list = []
        checkedAt = nil
        refreshedAt = nil
        agentDisks = [:]
        snapshots = [:]
        error = nil
    }

    func discover(inventory: @escaping Inventory = { try CLIRunner.codespaces(for: $0) }) async throws {
        let requested = pools
        let version = revision
        guard requested.contains(where: \.enabled) else { return }
        do {
            let items = try await Task.detached { try inventory(requested) }.value
            guard revision == version else { return }
            list = items
            let running = Set(items.filter(\.available).map(\.name))
            agentDisks = agentDisks.filter { running.contains($0.key) }
            checkedAt = now()
            error = nil
        } catch {
            if revision == version {
                agentDisks = [:]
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
        if !agentDisks.keys.allSatisfy(routing.reservations.values.contains) {
            agentDisks = agentDisks.filter { routing.reservations.values.contains($0.key) }
        }
        return routing
    }

    func prepare(_ name: String, forTests: Bool = false, busy: @escaping @MainActor () -> Set<String>,
                 isCurrent: @escaping @MainActor () -> Bool = { true },
                 inventory: @escaping @MainActor () async throws -> [CLIRunner.Codespace] = CodespaceRotation.accountInventory) async throws -> Bool {
        let version = revision
        return try await rotation.prepare(name, forTests: forTests, groups: { self.pools }, busy: busy,
                                          isCurrent: { self.revision == version && isCurrent() }, inventory: inventory)
    }

    /// Serialize checkout setup per Codespace, not the agents themselves. They share a clone but never a worktree.
    func launch(_ selected: CLIRunner.Codespace, busy: @escaping @MainActor () -> Set<String>,
                operation: @escaping @Sendable (String) async throws -> Void) async throws {
        let previous = preparing[selected.name]
        let version = revision
        let task = Task {
            if let previous {
                _ = await previous.result
            }
            _ = try await prepare(selected.name, busy: busy, isCurrent: { self.revision == version })
            try await Task.detached {
                try CodespaceRunner.ensureDiskSpace(in: selected.name)
                try await operation(selected.name)
            }.value
        }
        preparing[selected.name] = task
        defer {
            if preparing[selected.name] == task { preparing[selected.name] = nil }
        }
        try await task.value
    }

    func refresh(for state: AppState, force: Bool,
                 inventory: @escaping Inventory = { try CLIRunner.codespaces(for: $0) },
                 disk: @MainActor (String) async -> Int? = { name in
                     await Task.detached { CodespaceRunner.freeKiB(in: name) }.value
                 }) async {
        guard !checking, pools.contains(where: \.enabled),
              force || refreshedAt.map({ now().timeIntervalSince($0) > 300 }) ?? true else { return }
        checking = true
        defer { checking = false }
        let version = revision
        do { try await discover(inventory: inventory) } catch { return } // discover reports the error in Settings.
        guard version == revision else { return }
        refreshedAt = now()
        for name in state.codespaceRouting.runningReservations.sorted() {
            guard state.codespaceRouting.runningReservations.contains(name) else { continue }
            let free = await disk(name)
            guard version == revision else { return }
            guard state.codespaceRouting.runningReservations.contains(name) else { continue }
            agentDisks[name] = free.map(AgentDisk.free) ?? .failed
        }
        let routing = state.codespaceRouting
        let available = Set(pools.flatMap { routing.tests(in: $0).filter(\.available).map(\.name) })
        snapshots = snapshots.filter { available.contains($0.key) }
        let known = Set(state.pullRequests.filter { !$0.isIssue }.map { $0.repo.lowercased() })
        for name in available {
            guard version == revision else { return }
            let checkouts = await Task.detached { CLIRunner.checkouts(in: name) }.value
            guard version == revision else { return }
            if let checkouts {
                snapshots[name] = CodespaceSnapshot(probedAt: Date(), checkouts: checkouts.filter { known.contains($0.repo) })
            } else {
                snapshots[name] = nil
                error = "Couldn't check test worktrees in \(name). Verify SSH in the group editor."
            }
        }
    }
}

extension AppState {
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
        for draft in cleanup.records.values.joined() {
            if let base = draft.base, let remote = CodespaceRunner.remote(base) { agents.insert(remote.codespace) }
        }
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

    var agentDiskUsage: (disk: AgentDisk, help: String)? {
        guard codespaces.pools.contains(where: { $0.enabled && $0.agents }) else { return nil }
        let routing = codespaceRouting
        var readings: [AgentDisk] = []
        var lines = ["Agent disk space on /workspaces"]
        for name in Set(routing.reservations.values).sorted() {
            guard let item = routing.list.first(where: { $0.name == name }) else { continue }
            let reading: AgentDisk
            if item.available {
                reading = codespaces.agentDisks[name] ?? .unavailable("Not checked")
            } else {
                reading = .unavailable(item.state == "Shutdown" ? "Stopped" : item.state)
            }
            readings.append(reading)
            lines.append("\(Redactor.text(name, redacted)): \(reading.label)")
        }
        let lowest = readings.compactMap { reading -> Int? in
            guard case .free(let kib) = reading else { return nil }
            return kib
        }.min()
        let fallback = readings.isEmpty ? "No reservation" : "Unavailable"
        let disk = lowest.map(AgentDisk.free) ?? (readings.count == 1 ? readings[0] : .unavailable(fallback))
        return (disk, lines.joined(separator: "\n"))
    }

    func refreshCodespacePool(force: Bool = false) {
        guard codespaces.pools.contains(where: \.enabled) else { return }
        Task { await codespaces.refresh(for: self, force: force) }
    }

    func runInCodespace(for repo: String, pinned: String? = nil,
                        operation: @escaping @Sendable (String) async throws -> Void,
                        onFailure: @escaping @MainActor (String) -> Void) {
        guard let pool = CodespacePool.match(repo, role: .agents, in: codespaces.pools) else {
            onFailure("Enable a group for agents covering \(repo) in Settings > Codespaces.")
            return
        }
        Task {
            do {
                try await codespaces.discover()
                guard pool == CodespacePool.match(repo, role: .agents, in: codespaces.pools) else {
                    throw CLIRunner.Failure(message: "The group for \(repo) changed. Retry to use its current settings.")
                }
                let selected = try codespaceRouting.agent(in: pool, pinned: pinned)
                try await codespaces.launch(selected, busy: { self.codespaceRouting.busy }, operation: operation)
            } catch {
                onFailure((error as? CLIRunner.Failure)?.message ?? error.localizedDescription)
            }
        }
    }
}
