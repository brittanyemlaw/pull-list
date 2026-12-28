import Foundation
import Testing
@testable import PullListCore

private func pool(_ scope: String, tests: Bool = true, agents: Bool = true,
                  reservation: CodespacePool.Reservation = .automatic) throws -> CodespacePool {
    CodespacePool(id: UUID(), enabled: true, scope: try #require(RepositoryScope(rawValue: scope)),
                  source: .repository("team/dev"), tests: tests, agents: agents, reservation: reservation)
}

private func space(_ name: String, repo: String = "team/dev", state: String = "Available") -> CLIRunner.Codespace {
    CLIRunner.Codespace(name: name, displayName: name, repository: repo, state: state, lastUsedAt: nil)
}

@Test func cancelledStartupDoesNotStartAStoppedCodespace() async {
    let startup = Task {
        try await CodespaceRunner.ensureStarted(space("dev", state: "Shutdown")) { command, _ in
            if command.contains("/start") {
                Issue.record("Started a Codespace after cancellation")
                return nil
            }
            withUnsafeCurrentTask { $0?.cancel() }
            return Data("Shutdown".utf8)
        }
    }
    await #expect(throws: CancellationError.self) { try await startup.value }
}

@Test func waitsForShutdownBeforeStartingATester() async throws {
    var states = ["ShuttingDown", "ShuttingDown", "Shutdown", "Available"]
    var requests: [String] = []
    let started = try await CodespaceRunner.ensureStarted(space("dev", state: "Shutdown"), forTests: true, pollInterval: 0) { command, _ in
        if command.hasSuffix("--jq .state") { return Data(states.removeFirst().utf8) }
        #expect(states == ["Available"])
        requests.append(command)
        return Data()
    }
    #expect(started)
    #expect(requests == ["gh api -X POST user/codespaces/dev/start"])
}

@Test func shutdownWaitDoesNotTakeOwnershipOfSomeoneElsesStart() async throws {
    var states = ["ShuttingDown", "Starting", "Available"]
    let started = try await CodespaceRunner.ensureStarted(space("dev", state: "ShuttingDown"), forTests: true, pollInterval: 0) { command, _ in
        #expect(command.hasSuffix("--jq .state"))
        return Data(states.removeFirst().utf8)
    }
    #expect(!started)
}

@Test func readinessTimeoutStopsOnlyCodespacesStartedForTests() async {
    let post = "gh api -X POST user/codespaces/dev"
    for (state, forTests, expected) in [
        ("Shutdown", true, ["\(post)/start", "\(post)/stop"]),
        ("ShuttingDown", true, []),
        ("Starting", true, []),
        ("Shutdown", false, ["\(post)/start"])
    ] {
        var requests: [String] = []
        await #expect(throws: CLIRunner.Failure.self) {
            try await CodespaceRunner.ensureStarted(space("dev", state: state), forTests: forTests, readinessTimeout: 0) { command, _ in
                if command.hasSuffix("--jq .state") { return Data(state.utf8) }
                requests.append(command)
                return Data()
            }
        }
        #expect(requests == expected)
    }
}

@Test func disabledPoolsDoNotDiscoverOrRoute() throws {
    var disabled = try pool("*")
    disabled.enabled = false
    #expect(CodespacePool.match("team/api", role: .tests, in: [disabled]) == nil)
    #expect(CodespacePool.match("team/api", role: .agents, in: []) == nil)
    var fetched = false
    let listed = try CLIRunner.codespaces(for: [disabled]) { fetched = true; return nil }
    #expect(!fetched)
    #expect(listed.isEmpty)
}

@Test func focusPoolMustCoverTheWholeConfiguredScope() throws {
    let all = try pool("*")
    let owner = try pool("team")
    let repo = try pool("team/api")
    let tests = try pool("*", agents: false)
    var disabled = all
    disabled.enabled = false
    let pools = [all, owner, repo]
    #expect(FocusRequest.pool(for: repo.scope, in: pools) == repo)
    #expect(FocusRequest.pool(for: owner.scope, in: pools) == owner)
    #expect(FocusRequest.pool(for: all.scope, in: pools) == all)
    #expect(FocusRequest.pool(for: repo.scope, in: [all, owner]) == owner)
    #expect(FocusRequest.pool(for: owner.scope, in: [all, repo]) == all)
    #expect(FocusRequest.pool(for: all.scope, in: [owner, repo, tests, disabled]) == nil)
}

@Test func poolsMatchPerRoleAndRejectAmbiguousScopes() throws {
    let global = try pool("*")
    let owner = try pool("TEAM", agents: false)
    let repo = try pool("team/api", tests: false)
    let pools = [global, owner, repo]
    #expect(CodespacePool.match("Team/API", role: .tests, in: pools) == owner)
    #expect(CodespacePool.match("Team/API", role: .agents, in: pools) == repo)
    #expect(CodespacePool.match("team/docs", role: .agents, in: pools) == global)
    let duplicate = try pool("team")
    #expect(duplicate.conflict(in: pools) != nil)
    let otherRole = try pool("team", tests: false)
    #expect(otherRole.conflict(in: pools) == nil)
}

@Test func namedPoolEditsRoundTripWithoutExpandingToTheSourceRepository() throws {
    var draft = PoolDraft()
    draft.scope = "Team/API"
    draft.byName = true
    draft.source = "dev-one, dev-two"
    draft.agents = true
    draft.reservation = .dedicated
    draft.dedicated = "dev-one"
    let saved = try draft.pool()
    let restored = try JSONDecoder().decode(CodespacePool.self, from: JSONEncoder().encode(saved))
    let edited = try PoolDraft(restored).pool()
    #expect(edited == saved)
    let list = [space("dev-one"), space("unrelated"), space("dev-two", repo: "other/dev")]
    #expect(edited.members(in: list).map(\.name) == ["dev-one", "dev-two"])
    draft.source = "dev-two"
    #expect(throws: CLIRunner.Failure.self) { try draft.pool() }
    draft.source = "dev-one, bad/name"
    #expect(throws: CLIRunner.Failure.self) { try draft.pool() }
}

@Test func agentPoolsAlwaysReserveAcrossOverlappingTestPools() throws {
    let both = try pool("team")
    let tests = try pool("other", agents: false)
    let list = [space("agents"), space("second"), space("excluded", repo: "other/dev")]
    let testsOnly = CodespaceRouting(list: list, pools: [tests], kept: [:], busyTests: [], busyAgents: [])
    #expect(testsOnly.reservations.isEmpty)
    #expect(testsOnly.tests(in: tests).count == 2)
    let on = CodespaceRouting(list: list, pools: [both, tests],
                              kept: [both.id: "agents"], busyTests: ["agents"], busyAgents: [])
    #expect(on.reservations[both.id] == "second")
    #expect(on.tests(in: tests).map(\.name) == ["agents"])
}

@Test func singleCodespaceIsReservedEvenForPreviouslySharedPools() throws {
    for choice in [CodespacePool.Reservation.automatic, .shared, .dedicated("one")] {
        let both = try pool("*", reservation: choice)
        let held = CodespaceRouting(list: [space("one")], pools: [both], kept: [:], busyTests: [], busyAgents: [])
        #expect(held.tests(in: both).isEmpty)
        #expect(try held.agent(in: both, pinned: nil).name == "one")
        let busy = CodespaceRouting(list: [space("one")], pools: [both], kept: [:], busyTests: ["one"], busyAgents: [])
        #expect(throws: CLIRunner.Failure.self) { try busy.agent(in: both, pinned: nil) }
    }
    let missing = try pool("*", reservation: .dedicated("gone"))
    let routing = CodespaceRouting(list: [space("other")], pools: [missing], kept: [:], busyTests: [], busyAgents: [])
    #expect(throws: CLIRunner.Failure.self) { try routing.agent(in: missing, pinned: nil) }
}

@Test func chatCanOnlyResumeOnItsReservedCodespace() throws {
    let both = try pool("team")
    let routing = CodespaceRouting(list: [space("new"), space("old", state: "Shutdown")],
                                    pools: [both], kept: [both.id: "new"], busyTests: [], busyAgents: [])
    #expect(try routing.agent(in: both, pinned: "new").name == "new")
    #expect(throws: CLIRunner.Failure.self) { try routing.agent(in: both, pinned: "old") }
    #expect(throws: CLIRunner.Failure.self) { try routing.agent(in: both, pinned: "missing") }
}

@Test @MainActor func legacySetupBecomesAnEditablePoolExactlyOnce() async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = CodespacePools(defaults: defaults)
    await settings.migrateLegacyPool { Issue.record("Fresh installs must not list Codespaces"); return [] }
    #expect(settings.pools.isEmpty)
    defaults.set(["team/api#1": "test-box"], forKey: "testedOn")
    let agent = CLIRunner.Codespace(name: "dev-42", displayName: "Agents", repository: "Team/Dev", state: "Shutdown", lastUsedAt: nil)
    let list = [space("test-box"), agent, space("agents", repo: "other/dev")]
    await settings.migrateLegacyPool { list }
    let saved = try #require(CodespacePools(defaults: defaults).pools.first)
    #expect(saved.scope.rawValue == "*")
    #expect(saved.source == .repository("team/dev"))
    #expect(saved.enabled && saved.agents && saved.tests)
    #expect(saved.reservation == .dedicated("dev-42"))
    let routing = CodespaceRouting(list: list, pools: [saved], kept: [:], busyTests: [], busyAgents: [])
    #expect(routing.tests(in: saved).map(\.name) == ["test-box"])
    var draft = PoolDraft(saved)
    draft.scope = "team"
    settings.save([try draft.pool()])
    await settings.migrateLegacyPool { Issue.record("An edited pool must survive"); return [] }
    #expect(CodespacePools(defaults: defaults).pools.first?.scope.rawValue == "team")
    settings.save([])
    await settings.migrateLegacyPool { Issue.record("A deleted pool must stay deleted"); return [] }
    #expect(CodespacePools(defaults: defaults).pools.isEmpty)
}

@Test func legacyPoolDoesNotGuessBetweenRepositories() throws {
    let inventory = [space("one"), space("two", repo: "other/dev")]
    #expect(throws: CLIRunner.Failure.self) {
        try CodespacePool.legacyPool(in: inventory, reserved: "one", tested: ["two"])
    }
    #expect(throws: CLIRunner.Failure.self) {
        try CodespacePool.legacyPool(in: inventory, reserved: nil, tested: ["gone"])
    }
}

@Test func pagedInventoryIncludesStoppedCodespacesAndFiltersByFullRepository() throws {
    let data = Data("""
        [{"codespaces":[{"name":"one","repository":{"full_name":"Team/Dev"},"state":"Shutdown"}]},
         {"codespaces":[{"name":"two","repository":{"full_name":"other/dev"},"state":"Available"}]}]
        """.utf8)
    let scoped = try pool("team/api")
    let listing = try CLIRunner.decodeCodespaces(data)
    let matches = try CLIRunner.codespaces(for: [scoped]) { data }
    #expect(listing.count == 2)
    #expect(matches.map(\.name) == ["one"])
    #expect(!listing[0].available)
    #expect(throws: CLIRunner.Failure.self) { try CLIRunner.decodeCodespaces(Data("{}".utf8)) }
}
