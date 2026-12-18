import Foundation

struct PoolDraft: Identifiable, Equatable {
    enum Reservation { case automatic, dedicated }
    var id = UUID()
    var enabled = true
    var scope = ""
    var byName = false
    var source = ""
    var tests = true
    var agents = false
    var reservation = Reservation.automatic
    var dedicated = ""

    init(_ pool: CodespacePool? = nil) {
        guard let pool else { return }
        id = pool.id
        enabled = pool.enabled
        scope = pool.scope.rawValue
        tests = pool.tests
        agents = pool.agents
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
                throw .init(message: "Include the dedicated Codespace in the pool's names.")
            }
            choice = .dedicated(name)
        }
        return CodespacePool(id: id, enabled: enabled, scope: scope, source: selected, tests: tests, agents: agents, reservation: choice)
    }
}
