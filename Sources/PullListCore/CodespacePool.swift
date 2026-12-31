import Foundation

struct CodespacePool: Codable, Identifiable, Equatable, Sendable {
    enum Source: Codable, Equatable, Sendable {
        case repository(String)
        case names([String])
    }

    enum Reservation: Codable, Equatable, Sendable {
        case automatic, dedicated(String)
        case shared // Older settings: treat as automatic.
    }

    enum Role { case tests, agents }

    let id: UUID
    var enabled: Bool
    let scope: RepositoryScope
    let source: Source
    let tests: Bool
    let agents: Bool
    let reservation: Reservation
    var neverFallBack: Bool?

    func shouldFallBack(for repo: String, readOnly: [String]) throws -> Bool {
        guard readOnly.contains(repo) else { return false }
        if neverFallBack == true {
            throw CLIRunner.Failure(message: "The Codespace can't push to \(repo). This group doesn't allow fallback to this Mac.")
        }
        return true
    }

    static func legacyPool(in list: [CLIRunner.Codespace], reserved: String?, tested: Set<String>) throws -> Self {
        let known = list.filter { $0.name == reserved || tested.contains($0.name) }
        let sources = Set(known.map { $0.repository.lowercased() })
        guard sources.count == 1, let source = sources.first, RepositoryScope(repository: source) != nil,
              let scope = RepositoryScope(rawValue: "*") else {
            throw CLIRunner.Failure(message: "Couldn't identify the previous Codespace repository. Add a group in Settings > Codespaces.")
        }
        let members = list.filter { $0.repository.lowercased() == source }
        let named = members.filter { $0.displayName.caseInsensitiveCompare("agents") == .orderedSame }
        guard named.count <= 1 else {
            throw CLIRunner.Failure(message: "Multiple Codespaces are named agents. Add a group and choose the dedicated name in Settings > Codespaces.")
        }
        return Self(id: UUID(), enabled: true, scope: scope, source: .repository(source),
                    tests: true, agents: true, reservation: named.first.map { .dedicated($0.name) } ?? .automatic)
    }

    static func match(_ repo: String, role: Role, in pools: [Self]) -> Self? {
        let enabled = pools.filter { $0.enabled && (role == .tests ? $0.tests : $0.agents) }
        return RepositoryScope.bestMatch(for: repo, in: enabled, scope: \.scope)
    }

    static func validateAgentGroup(_ expected: Self?, for repo: String, in pools: [Self]) throws(CLIRunner.Failure) {
        guard let expected, expected == match(repo, role: .agents, in: pools) else {
            throw CLIRunner.Failure(message: "The group for \(repo) changed. Retry to use its current settings.")
        }
    }

    func conflict(in pools: [Self]) -> String? {
        guard enabled, pools.contains(where: {
            $0.id != id && $0.enabled && $0.scope == scope && (($0.tests && tests) || ($0.agents && agents))
        }) else { return nil }
        return "Another enabled group already handles this role for \(scope.rawValue). Edit or disable it first."
    }

    func contains(_ item: CLIRunner.Codespace) -> Bool {
        switch source {
        case .repository(let repo): return item.repository.lowercased() == repo
        case .names(let names): return names.contains(item.name)
        }
    }

    func members(in list: [CLIRunner.Codespace]) -> [CLIRunner.Codespace] {
        list.filter(contains)
    }

    func runsAgents(on name: String) -> Bool {
        guard agents else { return false }
        if case .dedicated(let dedicated) = reservation { return dedicated == name }
        return true
    }

    func missing(in list: [CLIRunner.Codespace]) -> String? {
        let members = members(in: list)
        switch source {
        case .repository(let repo) where members.isEmpty:
            return "No Codespaces found for \(repo). Create one on GitHub or change the group source."
        case .names(let names):
            let found = Set(members.map(\.name))
            let missing = names.filter { !found.contains($0) }
            if !missing.isEmpty { return "Codespaces not found: \(missing.joined(separator: ", ")). Check the names and your gh account." }
        default: break
        }
        if agents, case .dedicated(let name) = reservation, !members.contains(where: { $0.name == name }) {
            return "The dedicated Codespace \(name) isn't in this group."
        }
        return nil
    }

    static func validName(_ name: String) -> Bool {
        name.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9-]*/) != nil
    }
}

/// A Codespace can appear in several groups. Reservations and busy names apply across all of them.
struct CodespaceRouting {
    let list: [CLIRunner.Codespace]
    let reservations: [UUID: String]
    let busyTests: Set<String>
    let busyAgents: Set<String>

    init(list: [CLIRunner.Codespace], pools: [CodespacePool],
         kept: [UUID: String], busyTests: Set<String>, busyAgents: Set<String>) {
        self.list = list
        self.busyTests = busyTests
        self.busyAgents = busyAgents
        var reserved: [UUID: String] = [:]
        for pool in pools where pool.enabled && pool.agents {
            let members = pool.members(in: list)
            switch pool.reservation {
            case .dedicated(let name):
                if members.contains(where: { $0.name == name }) { reserved[pool.id] = name }
            case .automatic, .shared:
                let free = members.filter { !busyTests.contains($0.name) }
                let choice = free.first { $0.name == kept[pool.id] }
                    ?? free.first { busyAgents.contains($0.name) }
                    ?? free.first(where: \.available) ?? free.first ?? members.first
                reserved[pool.id] = choice?.name
            }
        }
        reservations = reserved
    }

    func tests(in pool: CodespacePool) -> [CLIRunner.Codespace] {
        guard pool.enabled, pool.tests else { return [] }
        return pool.members(in: list).filter { !reservations.values.contains($0.name) }
    }

    var busy: Set<String> { busyTests.union(busyAgents) }

    var runningReservations: Set<String> {
        Set(reservations.values).intersection(list.filter(\.available).map(\.name))
    }

    func agent(in pool: CodespacePool, pinned: String?) throws -> CLIRunner.Codespace {
        guard pool.enabled, pool.agents else { throw CLIRunner.Failure(message: "Enable agents in Settings > Codespaces.") }
        guard let reserved = reservations[pool.id], let selected = list.first(where: { $0.name == reserved }) else {
            throw CLIRunner.Failure(message: pool.missing(in: list) ?? "No Codespace is reserved for agents. Check Settings > Codespaces.")
        }
        if let pinned, pinned != reserved {
            throw CLIRunner.Failure(message: "This conversation belongs to \(pinned). Reserve it in Settings > Codespaces or start a new conversation.")
        }
        guard !busyTests.contains(reserved) else {
            throw CLIRunner.Failure(message: "The reserved Codespace is still running a test. Retry when it finishes.")
        }
        return selected
    }
}
