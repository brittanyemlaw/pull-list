import Foundation
import Testing
@testable import PullListCore

private func pool(_ scope: String, tests: Bool = true, agents: Bool = true,
                  reservation: CodespacePool.Reservation = .automatic,
                  source: CodespacePool.Source = .repository("team/dev")) throws -> CodespacePool {
    CodespacePool(id: UUID(), enabled: true, scope: try #require(RepositoryScope(rawValue: scope)),
                  source: source, tests: tests, agents: agents, reservation: reservation)
}

@Test func onlyReadOnlyPrimaryReposNeedFallback() throws {
    let original = try pool("team")
    let legacy = try JSONDecoder().decode(CodespacePool.self, from: JSONEncoder().encode(original))
    var draft = PoolDraft(legacy)
    #expect(!draft.neverFallBack)
    #expect(try legacy.shouldFallBack(for: "team/app", readOnly: ["team/app"]))
    draft.neverFallBack = true
    let remote = try draft.pool()
    #expect(try !remote.shouldFallBack(for: "team/app", readOnly: ["team/docs"]))
    do {
        _ = try remote.shouldFallBack(for: "team/app", readOnly: ["team/app"])
        Issue.record("Expected a failure before launching the local runner")
    } catch let failure as CLIRunner.Failure {
        #expect(failure.message.contains("team/app"))
    }
}

@Test func pendingFixRejectsFallbackEnabledWhileFetchingLogs() throws {
    var group = try pool("team")
    group.neverFallBack = true
    let accepted = CodespacePool.match("team/app", role: .agents, in: [group])
    try CodespacePool.validateAgentGroup(accepted, for: "team/app", in: [group])
    group.neverFallBack = nil
    #expect(throws: CLIRunner.Failure.self) {
        try CodespacePool.validateAgentGroup(accepted, for: "team/app", in: [group])
    }
}

@Test @MainActor func webNotesFollowCurrentAgentPoolsWithoutDiscardingSavedText() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let pr = BlockedFindingTests().pull()
    let state = AppState(previewItems: [pr], previewDefaults: defaults)
    for kind in [AgentKind.autofix, .fixhelp, .build, .adr] {
        defaults.set("codespace", forKey: AgentDispatch.environmentKey(kind))
        #expect(state.agentOnMac(kind, pr))
    }
    var wildcard = try pool("*")
    wildcard.neverFallBack = true
    let owner = try pool("sample")
    var exact = try pool(pr.repo)
    exact.neverFallBack = true
    state.codespaces.save([wildcard, owner, exact])
    #expect(!state.webCanTurnAutoOn)
    #expect(!state.agentOnMac(.build, pr))
    #expect(!state.agentOnMac(.adr, pr))
    #expect(state.webItem(key: pr.key)?.notesEditable == true)
    #expect(state.runFromWeb(key: pr.key, command: "notes", fields: ["text": "Keep the API"]) != nil)
    exact.enabled = false
    state.codespaces.save([wildcard, owner, exact])
    #expect(state.runFromWeb(key: pr.key, command: "notes", fields: ["text": "Replace"]) == "/?refused=text")
    #expect(state.runFromWeb(key: pr.key, command: "askAutofix", fields: ["text": "Push"]) == "/?refused=text")
    state.codespaces.save([wildcard, try pool(pr.repo, agents: false)])
    #expect(!state.notesOnMac(pr))
    defaults.set("cli", forKey: AgentDispatch.environmentKey(.autofix))
    #expect(state.notesOnMac(pr))
    let notes = state.annotation(for: pr).autofixNotes
    #expect(AgentPrompt.render(for: pr, kind: .autofix, notes: notes, defaults: defaults).contains("Keep the API"))
}

private func space(_ name: String, repo: String = "team/dev", state: String = "Available") -> CLIRunner.Codespace {
    CLIRunner.Codespace(name: name, displayName: name, repository: repo, state: state, lastUsedAt: nil)
}

@Test @MainActor func agentsFallBackToMacWithoutAnEnabledAgentGroup() throws {
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let testsOnly = try pool("team", agents: false)
    let agents = try pool("team/dev", tests: false)
    for kind in [AgentKind.plan, .autofix, .fixhelp, .build, .adr, .chat] {
        defaults.set("codespace", forKey: AgentDispatch.environmentKey(kind))
        #expect(AgentDispatch.environment(for: kind, repo: "team/dev", pools: [testsOnly], defaults: defaults) == .cli)
        #expect(AgentDispatch.environment(for: kind, repo: "team/dev", pools: [testsOnly, agents], defaults: defaults) == .codespace)
    }
}

struct CodespaceRotationTests {
    @Test @MainActor func rotationCountsTheWholeAccountAndWaitsForAnIdleSpaceInAnotherGroup() async throws {
        let rotation = CodespaceRotation()
        let tests = try pool("team", agents: false, source: .names(["busy", "old", "newer"]))
        let agents = try pool("other", tests: false, source: .names(["agent"]))
        let newer = CLIRunner.Codespace(name: "newer", displayName: "newer", repository: "team/dev",
                                       state: "Available", lastUsedAt: Date())
        var stops: [String] = []
        var shutdownChecks = 0
        let started = try await rotation.prepare("agent", groups: { [tests, agents] }, busy: { ["busy"] },
                                                 isCurrent: { true }, inventory: {
            if !stops.isEmpty { shutdownChecks += 1 }
            return [space("outside"), space("busy"), newer, space("launching", state: "Starting"),
                    space("old", state: shutdownChecks == 0 ? "Available" : shutdownChecks == 1 ? "ShuttingDown" : "Shutdown"),
                    space("agent", state: "Shutdown")]
        }, stop: { stops.append($0) }, start: { target, _ in
            #expect(target.name == "agent")
            #expect(shutdownChecks == 2)
            return true
        }, pollInterval: .zero)
        #expect(started)
        #expect(stops == ["old"])
    }

    @Test @MainActor func concurrentGroupsCannotBothClaimTheLastAccountSlot() async throws {
        let rotation = CodespaceRotation()
        let tests = try pool("team", agents: false, source: .names(["tester"]))
        let agents = try pool("other", tests: false, source: .names(["agent"]))
        let outside = (1...4).map { space("outside-\($0)") }
        var started: Set<String> = []
        @MainActor func attempt(_ name: String, forTests: Bool) async throws -> Bool {
            do {
                return try await rotation.prepare(name, forTests: forTests, groups: { [tests, agents] },
                                                  busy: { ["tester", "agent"] }, isCurrent: { true }, inventory: {
                    outside + ["tester", "agent"].map { space($0, state: started.contains($0) ? "Available" : "Shutdown") }
                }, stop: { Issue.record("Stopped a busy or unmanaged Codespace: \($0)") }, start: { target, isTest in
                    #expect(isTest == forTests)
                    await Task.yield()
                    started.insert(target.name)
                    return true
                }, pollInterval: .zero)
            } catch is CodespaceRotation.Full {
                return false
            }
        }
        let test = Task { @MainActor in try await attempt("tester", forTests: true) }
        let agent = Task { @MainActor in try await attempt("agent", forTests: false) }
        let results = try await [test.value, agent.value]
        #expect(results.filter { $0 }.count == 1)
        #expect(started.count == 1)
    }
}

@Test @MainActor func agentDiskRefreshChecksDistinctRunningReservations() async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let state = AppState(previewItems: [], previewDefaults: defaults)
    let settings = state.codespaces
    try settings.save([pool("*", tests: false), pool("team", tests: false, reservation: .dedicated("one")),
                       pool("team/api", tests: false, reservation: .dedicated("two")),
                       pool("other", tests: false, reservation: .dedicated("off"))])
    let list = [space("one"), space("two"), space("off", state: "Shutdown"), space("unused")]
    var checks: [String] = []
    await settings.refresh(for: state, force: false, inventory: { _ in list }) { name in
        checks.append(name)
        return name == "one" ? 18 * 1024 * 1024 : 0
    }
    #expect(checks.sorted() == ["one", "two"])
    #expect(state.codespaceUsage == nil)
    #expect(state.agentDiskUsage?.disk == .free(0))
    #expect(state.agentDiskUsage?.help.contains("off: Stopped") == true)
    await settings.refresh(for: state, force: false, inventory: { _ in Issue.record("Not due"); return [] })
    await settings.refresh(for: state, force: true, inventory: { _ in list }) { name in
        name == "one" ? 18 * 1024 * 1024 : nil
    }
    #expect(state.agentDiskUsage?.disk == .free(18 * 1024 * 1024))
    let help = try #require(state.agentDiskUsage?.help)
    #expect(help.contains("one: 18 GiB free"))
    #expect(help.contains("two: Check failed"))
    do {
        let previous = UserDefaults.standard.object(forKey: "redacted")
        defer { UserDefaults.standard.set(previous, forKey: "redacted") }
        state.redacted = true
        let masked = try #require(state.agentDiskUsage?.help)
        #expect(masked == """
        Agent disk space on /workspaces
        ********: Stopped
        ********: 18 GiB free
        ********: Check failed
        """)
    }
    try await settings.discover { _ in [space("new")] }
    #expect(state.agentDiskUsage?.disk == .unavailable("Not checked"))
    #expect(settings.agentDisks.isEmpty)
}

@Test @MainActor func discoveryDoesNotDelayAgentDiskRefresh() async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let state = AppState(previewItems: [], previewDefaults: defaults)
    let settings = state.codespaces
    try settings.save([pool("*", tests: false)])
    let inventory: CodespacePools.Inventory = { _ in [space("one")] }
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    var elapsed = 0
    settings.now = { start.addingTimeInterval(TimeInterval(elapsed)) }
    var checks: [Int] = []
    func refresh() async {
        await settings.refresh(for: state, force: false, inventory: inventory) { _ in
            checks.append(elapsed)
            return 8 * 1024 * 1024
        }
    }

    await refresh()
    for seconds in [60, 180, 299] {
        elapsed = seconds
        try await settings.discover(inventory: inventory)
        await refresh()
    }
    #expect(checks == [0])
    elapsed = 301
    await refresh()
    #expect(checks == [0, 301])
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["PULL_LIST_RUNNING_CODESPACE"] != nil))
@MainActor func liveAgentDiskRefresh() async throws {
    let environment = ProcessInfo.processInfo.environment
    let running = try #require(environment["PULL_LIST_RUNNING_CODESPACE"])
    let stopped = try #require(environment["PULL_LIST_STOPPED_CODESPACE"])
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let state = AppState(previewItems: [], previewDefaults: defaults)
    let pools = try [running, stopped].enumerated().map { index, name in
        CodespacePool(id: UUID(), enabled: true, scope: try #require(RepositoryScope(rawValue: "team/repo\(index)")),
                      source: .names([name]), tests: false, agents: true, reservation: .dedicated(name))
    }
    state.codespaces.save(pools)
    let before = try CLIRunner.codespaces(for: pools)
    try #require(before.first { $0.name == stopped }?.state == "Shutdown")
    try #require(before.first { $0.name == running }?.available == true)
    let df = try #require(CodespaceRunner.ssh(running, "df -Pk /workspaces", timeout: 30))
    let row = try #require(String(decoding: df, as: UTF8.self).split(separator: "\n").dropFirst().first)
    let fields = row.split(whereSeparator: \.isWhitespace)
    try #require(fields.count >= 4)
    let free = try #require(Int(fields[3]))

    await state.codespaces.refresh(for: state, force: true)

    let after = try CLIRunner.codespaces(for: pools)
    #expect(after.first { $0.name == stopped }?.state == "Shutdown")
    #expect(state.codespaces.agentDisks[stopped] == nil)
    let usage = try #require(state.agentDiskUsage)
    #expect(usage.disk.label == AgentDisk.free(free).label)
    #expect(usage.help.contains("\(running): \(usage.disk.label)"))
    #expect(usage.help.contains("\(stopped): Stopped"))
}

@Test @MainActor func agentDiskRefreshIgnoresResultsAfterEditingPools() async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let state = AppState(previewItems: [], previewDefaults: defaults)
    let settings = state.codespaces
    let original = try pool("*", tests: false)
    settings.save([original])
    await settings.refresh(for: state, force: true, inventory: { _ in [space("one")] }) { _ in
        settings.save([])
        settings.save([original])
        return 123
    }
    #expect(settings.agentDisks.isEmpty)
    try settings.save([pool("*", agents: false)])
    #expect(state.agentDiskUsage == nil)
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
