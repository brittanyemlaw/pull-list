import Darwin
import Foundation
import Testing
@testable import PullListCore

@Test func agentDiskReadingDoesNotReclaimLowSpace() throws {
    let fixture = try DiskFixture()
    defer { fixture.cleanUp() }
    let plan = try fixture.worktree("plan")
    #expect(try fixture.reading(free: "0") == "0")
    #expect(FileManager.default.fileExists(atPath: plan.path))
    #expect(throws: CLIRunner.Failure.self) { try fixture.reading(free: "unknown") }
}

@Test func agentDiskReadingRequiresOneNonnegativeKiBValue() {
    #expect(CodespaceRunner.parseFreeKiB("18874368\n") == 18 * 1024 * 1024)
    for invalid in ["", "-1", "0.5", "12\n34", "12 KiB", "999999999999999999999999"] {
        #expect(CodespaceRunner.parseFreeKiB(invalid) == nil)
    }
}

@Test func agentDiskWarningUsesUnroundedSpace() {
    let threshold = 10 * 1024 * 1024
    #expect(AgentDisk.free(threshold - 1).isLow)
    #expect(!AgentDisk.free(threshold).isLow)
    #expect(!AgentDisk.free(threshold + 1).isLow)
}

@Test func agentDiskCleanupLeavesWorktreesAloneWhileThereIsEnoughSpace() throws {
    let fixture = try DiskFixture()
    defer { fixture.cleanUp() }
    let plan = try fixture.worktree("plan")

    #expect(try fixture.check(free: 200) == "ready")
    #expect(FileManager.default.fileExists(atPath: plan.path))
}

@Test func agentDiskCleanupRemovesEveryIdleWorktreeIncludingLocalState() throws {
    let fixture = try DiskFixture()
    defer { fixture.cleanUp() }
    let tracked = try fixture.worktree("plan")
    let ignored = try fixture.worktree("autofix")
    let locked = try fixture.worktree("plan")
    let chat = try fixture.worktree("chat")
    let removable = try fixture.worktree("autofix")
    try Data("changed".utf8).write(to: tracked.appendingPathComponent("tracked"))
    try Data("notes".utf8).write(to: ignored.appendingPathComponent("ignored"))
    try fixture.git("-C", fixture.clone.path, "worktree", "lock", locked.path)

    #expect(try fixture.check(free: 0, enoughAfterRemoving: removable) == "ready")
    for removed in [tracked, ignored, locked, chat, removable] {
        #expect(!FileManager.default.fileExists(atPath: removed.path))
    }
    #expect(!FileManager.default.fileExists(atPath: tracked.deletingLastPathComponent().path))
}

@Test func agentDiskCleanupKeepsWorktreesInUseRecentOrOutsidePullList() throws {
    let fixture = try DiskFixture()
    defer { fixture.cleanUp() }
    let running = try fixture.worktree("build")
    let added = try fixture.worktree("plan")
    let wrapped = try fixture.worktree("plan")
    let recent = try fixture.worktree("autofix", old: false)
    let foreign = try fixture.worktree("plan", fromOutsidePullList: true)
    let removable = try fixture.worktree("autofix")
    try fixture.process(cwd: running.appendingPathComponent("sub"), arguments: ["copilot", "--add-dir", added.path])
    try fixture.process(cwd: fixture.root, arguments: ["sh", "-c", "copilot -p x --add-dir '\(wrapped.path)' > log"])

    #expect(try fixture.check(free: 0) == "low 0")
    #expect(!FileManager.default.fileExists(atPath: removable.path))
    for preserved in [running, added, wrapped, recent, foreign] {
        #expect(FileManager.default.fileExists(atPath: preserved.path))
    }
}

@Test func agentDiskCleanupReclaimsLegacyBuildWithoutRemovingItsUnpushedBranch() throws {
    let fixture = try DiskFixture()
    defer { fixture.cleanUp() }
    let build = try fixture.legacyBuild()
    try fixture.git("-C", build.path, "commit", "-qm", "unpublished build", "--allow-empty")
    let head = try fixture.git("-C", build.path, "rev-parse", "HEAD")
    let branch = try fixture.git("-C", build.path, "symbolic-ref", "HEAD")

    #expect(try fixture.check(free: 0, enoughAfterRemoving: build) == "ready")
    #expect(!FileManager.default.fileExists(atPath: build.path))
    #expect(try fixture.git("-C", fixture.legacyClone.path, "rev-parse", branch) == head)
}

@Test func testerDiskCleanupReclaimsAnIdleWorktreeFromThePrimaryCloneOnlyWhenLow() throws {
    let fixture = try DiskFixture()
    defer { fixture.cleanUp() }
    let test = try fixture.testWorktree()
    let agent = try fixture.worktree("plan")
    try Data("build output".utf8).write(to: test.appendingPathComponent("ignored"))

    #expect(try fixture.check(free: 200, forTests: true) == "ready")
    #expect(try fixture.check(free: 0) == "low 0")
    #expect(FileManager.default.fileExists(atPath: test.path))
    #expect(!FileManager.default.fileExists(atPath: agent.path))
    let otherAgent = try fixture.worktree("autofix")

    #expect(try fixture.check(free: 0, enoughAfterRemoving: test, forTests: true) == "ready")
    #expect(!FileManager.default.fileExists(atPath: test.deletingLastPathComponent().path))
    #expect(!(try fixture.git("-C", fixture.origin.path, "worktree", "list", "--porcelain")).contains(test.path))
    #expect(FileManager.default.fileExists(atPath: otherAgent.path))
    #expect(FileManager.default.fileExists(atPath: fixture.origin.appendingPathComponent("tracked").path))
}

@Test func testerDiskCleanupKeepsActiveRecentLockedAndUnregisteredCheckouts() throws {
    let fixture = try DiskFixture()
    defer { fixture.cleanUp() }
    let active = try fixture.testWorktree()
    let recent = try fixture.testWorktree(old: false)
    let locked = try fixture.testWorktree()
    try fixture.git("-C", fixture.origin.path, "worktree", "lock", locked.path)
    let outsideRun = try fixture.testWorktree(run: "manual")
    let independent = fixture.root.appendingPathComponent("tests/\(UUID().uuidString)/clone")
    try FileManager.default.createDirectory(at: independent.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fixture.git("clone", "-q", fixture.origin.path, independent.path)
    try fixture.process(cwd: active.appendingPathComponent("tmp"), arguments: ["ruby"])

    #expect(try fixture.check(free: 0, forTests: true) == "low 0")
    for preserved in [active, recent, locked, outsideRun, independent] {
        #expect(FileManager.default.fileExists(atPath: preserved.path))
    }
}

@MainActor private func queuedStack() -> AppState {
    let suite = UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let state = AppState(previewItems: [item(41, "First", .success, .none), item(42, "Second", .success, .none)], previewDefaults: defaults)
    let group = CodespacePool(id: UUID(), enabled: true, scope: RepositoryScope(rawValue: "*")!,
                              source: .repository(testBox.repository), tests: true, agents: false, reservation: .automatic)
    state.codespaces.save([group])
    for pr in state.pullRequests {
        state.codespaceTests[pr.key] = CodespaceTest(status: .queued, startedAt: Date(), updatedAt: Date())
    }
    return state
}

private let testBox = CLIRunner.Codespace(name: "test-box", displayName: "Test", repository: "sample/atlas",
                                         state: "Available", lastUsedAt: nil)

private let spareBox = CLIRunner.Codespace(name: "spare", displayName: "Spare", repository: testBox.repository,
                                          state: "Available", lastUsedAt: nil)

@MainActor private func testerInventory() async throws -> [CLIRunner.Codespace] { [testBox, spareBox] }

@Test @MainActor func movedTestLaunchesFirstAfterRelaunchAndKeepsItsPlaceOnRetry() async throws {
    let state = queuedStack()
    let first = state.pullRequests[0], second = state.pullRequests[1]
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = CodespaceTestStore(directory: directory)
    for (index, pr) in state.pullRequests.enumerated() {
        state.codespaceTests[pr.key]?.startedAt = Date(timeIntervalSince1970: 100 + Double(index))
        state.codespaceTests[pr.key]?.queueID = nil
    }
    store.save(state.codespaceTests)
    state.codespaceTests = store.load()
    #expect(state.workQueue.waiting.map(\.id) == [first.key, second.key])
    let move = ["revision": state.workQueue.revision, "from": "1", "to": "0"]
    try #require(state.moveTestFromWeb(move))
    #expect(!state.moveTestFromWeb(move))
    store.save(state.codespaceTests)
    let reopened = queuedStack()
    reopened.codespaceTests = store.load()
    #expect(reopened.codespaceTests[first.key]?.startedAt == Date(timeIntervalSince1970: 100))
    #expect(reopened.workQueue.waiting.map(\.id) == [second.key, first.key])
    let stale = ["revision": reopened.workQueue.revision, "from": "0", "to": "1"]
    let routing = CodespaceRouting(list: [testBox, spareBox], pools: reopened.codespaces.pools,
                                   kept: [:], busyTests: [spareBox.name], busyAgents: [])
    var tasks: [Task<Void, Never>] = []
    reopened.dispatchQueuedTests(using: routing, eligible: { _ in true }) { members, box, alternative in
        if let task = reopened.launchTest(members, codespace: box, hasAlternative: alternative, inventory: testerInventory,
                                          ssh: { _, _, _ in Data("low 63488".utf8) }, start: { _, _ in
            Issue.record("Launched on a full tester")
            return "unexpected"
        }) { tasks.append(task) }
    }
    #expect(reopened.workQueue.running.map(\.id) == [second.key])
    #expect(reopened.codespaceTests[second.key]?.codespace == testBox.name)
    #expect(!reopened.moveTestFromWeb(stale))
    for task in tasks { await task.value }
    #expect(reopened.workQueue.waiting.map(\.id) == [second.key, first.key])
    #expect(!reopened.moveTestFromWeb(stale))
}

@Test @MainActor func queueGroupsStacksAndRejectsMovesAfterReplacementOrCancellation() throws {
    let state = queuedStack()
    state.codespaceTests = [:]
    state.workflow.groupsEmojiTests = true
    for i in state.pullRequests.indices {
        state.pullRequests[i].headRef = "branch-\(i)"
        state.pullRequests[i].isCrossRepository = false
        state.update(state.pullRequests[i]) { $0.emoji = "🔥" }
    }
    let stack = state.pullRequests
    let other = item(43, "Other", .success, .none, repo: "other/maps")
    state.pullRequests.append(other)
    state.enqueueTest(other)
    state.enqueueTest(stack[0])
    try #require(state.moveTest(from: 1, to: 0, revision: state.workQueue.revision))
    #expect(state.testJobs.map(\.keys) == [stack.map(\.key), [other.key]])
    let fields = ["revision": state.workQueue.revision, "from": "1", "to": "0"]
    state.codespaceTests[other.key] = nil
    state.enqueueTest(other)
    #expect(!state.moveTestFromWeb(fields))
    let revision = state.workQueue.revision
    state.codespaceTests[other.key] = nil
    state.clearTest(stack[1])
    #expect(state.codespaceTests.isEmpty)
    #expect(!state.moveTest(from: 0, to: 1, revision: revision))
}

@Test @MainActor func busyTestGroupDoesNotHoldUpAnotherGroup() throws {
    let state = queuedStack()
    let other = item(43, "Other", .success, .none, repo: "other/maps")
    state.pullRequests.append(other)
    state.enqueueTest(other)
    let pools = try [("sample/atlas", testBox), (other.repo, spareBox)].map { repo, box in
        CodespacePool(id: UUID(), enabled: true, scope: try #require(RepositoryScope(rawValue: repo)),
                      source: .names([box.name]), tests: true, agents: false, reservation: .automatic)
    }
    state.codespaces.save(pools)
    let routing = CodespaceRouting(list: [testBox, spareBox], pools: pools, kept: [:], busyTests: [], busyAgents: [testBox.name])
    var launches: [String] = []
    state.dispatchQueuedTests(using: routing, eligible: { _ in true }) { members, box, _ in
        #expect(box.name == spareBox.name)
        launches += members.map(\.key)
    }
    #expect(launches == [other.key])
}

@Test @MainActor func lowDiskRetriesTheWholeStackOnAnotherTester() async throws {
    let state = queuedStack()
    let spare = spareBox
    let members = state.pullRequests
    let first = state.launchTest(members, codespace: testBox, hasAlternative: true, inventory: testerInventory, ssh: { _, _, _ in
        Data("low 63488".utf8)
    }) { _, _ in
        Issue.record("Launched on the full tester")
        return "unexpected"
    }
    await first?.value
    #expect(state.testCodespacesInUse.isEmpty)
    for member in members {
        let test = try #require(state.codespaceTests[member.key])
        #expect(test.status == .queued)
        #expect(test.stack == members.map(\.key))
        #expect(test.codespace == nil)
        #expect(test.runningSince == nil)
        #expect(state.testCandidates([testBox, spare], since: test.startedAt).map(\.name) == [spare.name])
    }

    let second = state.launchTest(members, codespace: spare, inventory: testerInventory, ssh: { _, _, _ in Data("ready".utf8) }) { _, _ in
        "spare-run"
    }
    await second?.value
    #expect(state.testCodespacesInUse == [spare.name])
    #expect(members.allSatisfy { state.codespaceTests[$0.key]?.base == "spare-run" })
    #expect(state.testCandidates([testBox], since: Date().addingTimeInterval(1)).map(\.name) == [testBox.name])
}

@Test func missingDiskResponseRechecksSpaceWithoutRepeatingCleanup() throws {
    let fixture = try DiskFixture()
    defer { fixture.cleanUp() }
    let tree = try fixture.testWorktree()
    var attempts = 0
    do {
        try CodespaceRunner.ensureDiskSpace(in: testBox.name, forTests: true, retryDelay: 0) { _, script, _ in
            attempts += 1
            return attempts == 1 ? nil : try fixture.preflight(script)
        }
        Issue.record("Accepted a low disk reading")
    } catch let failure as CodespaceRunner.DiskCheckFailure {
        #expect(failure.localizedDescription.contains("4 MiB free"))
        #expect(failure.localizedDescription.contains("Couldn't confirm cleanup"))
    }
    #expect(attempts == 2)
    #expect(FileManager.default.fileExists(atPath: tree.path))
}

@Test func transientDiskProbeFailureRecoversOnTheSameTester() throws {
    var attempts = 0
    try CodespaceRunner.ensureDiskSpace(in: testBox.name, forTests: true, retryDelay: 0) { _, _, _ in
        attempts += 1
        return Data((attempts == 1 ? "invalid" : "ready").utf8)
    }
    #expect(attempts == 2)
}

@Test @MainActor func failedDiskProbeRequeuesTheStackForAnotherTester() async throws {
    let state = queuedStack()
    let task = state.launchTest(state.pullRequests, codespace: testBox, hasAlternative: true, inventory: testerInventory, ssh: { _, _, _ in nil }) { _, _ in
        Issue.record("Launched without checking disk space")
        return "unexpected"
    }
    await task?.value
    for member in state.pullRequests {
        let test = try #require(state.codespaceTests[member.key])
        #expect(test.status == .queued)
        #expect(test.codespace == nil)
        #expect(test.stack == state.pullRequests.map(\.key))
        #expect(state.testCandidates([testBox], since: test.startedAt).isEmpty)
    }
}

@Test @MainActor func testerPreflightBlocksTheStackWhenCleanupIsNotEnough() async throws {
    let fixture = try DiskFixture()
    defer { fixture.cleanUp() }
    let tree = try fixture.testWorktree()
    let state = queuedStack()
    let task = state.launchTest(state.pullRequests, codespace: testBox, inventory: testerInventory, ssh: { _, script, _ in
        try fixture.preflight(script)
    }) { _, _ in
        Issue.record("Tester launched with insufficient space")
        return "unexpected"
    }
    #expect(state.testCodespacesInUse == [testBox.name])
    await task?.value
    #expect(!FileManager.default.fileExists(atPath: tree.path))
    #expect(state.testCodespacesInUse.isEmpty)
    for pr in state.pullRequests {
        let test = try #require(state.codespaceTests[pr.key])
        #expect(test.status == .blocked)
        #expect(test.summary?.contains("test-box has only 4 MiB free in /workspaces (needs 10 GiB)") == true)
        #expect(test.summary?.contains("idle Pull List test worktrees") == true)
        #expect(test.base == nil)
    }
}

@Test @MainActor func cancellingDuringPreparationReleasesTheStackWithoutLaunching() async throws {
    let state = queuedStack()
    let task = state.launchTest(state.pullRequests, codespace: testBox, inventory: testerInventory, ssh: { _, _, _ in
        Issue.record("Cleanup ran after cancellation")
        return Data("ready".utf8)
    }) { _, _ in
        Issue.record("Cancelled tester launched")
        return "unexpected"
    }
    state.clearTest(try #require(state.pullRequests.last))
    #expect(state.codespaceTests.isEmpty)
    #expect(state.testCodespacesInUse == [testBox.name])
    await task?.value
    #expect(state.codespaceTests.isEmpty)
    #expect(state.testCodespacesInUse.isEmpty)
}

@Test @MainActor func testerStartsOnceForTheStackAfterCleanupFreesSpace() async throws {
    let fixture = try DiskFixture()
    defer { fixture.cleanUp() }
    let tree = try fixture.testWorktree()
    let state = queuedStack()
    var launches = 0
    let task = state.launchTest(state.pullRequests, codespace: testBox, inventory: testerInventory, ssh: { _, script, _ in
        try fixture.preflight(script, enoughAfterRemoving: tree)
    }) { _, _ in
        #expect(!FileManager.default.fileExists(atPath: tree.path))
        launches += 1
        return "stack-run"
    }
    await task?.value
    #expect(launches == 1)
    for pr in state.pullRequests {
        let test = try #require(state.codespaceTests[pr.key])
        #expect(test.status == .running)
        #expect(test.base == "stack-run")
    }
    #expect(state.testCodespacesInUse == [testBox.name])
    state.codespaceTests.removeAll()
    #expect(state.testCodespacesInUse.isEmpty)
}

private struct DiskFixture {
    let workspace: URL
    var root: URL { workspace.appendingPathComponent(".pull-list") }
    var clone: URL { root.appendingPathComponent("clones/team/project") }
    var legacy: URL { workspace.appendingPathComponent("pull-list") }
    var legacyClone: URL { legacy.appendingPathComponent("clones/team-project") }
    var origin: URL { workspace.appendingPathComponent("origin") }
    private var bin: URL { workspace.appendingPathComponent("bin") }
    private var proc: URL { workspace.appendingPathComponent("proc") }

    init() throws {
        let files = FileManager.default
        guard let temporaryPath = realpath(files.temporaryDirectory.path, nil) else {
            throw CLIRunner.Failure(message: "Couldn't resolve the test's temporary directory.")
        }
        defer { free(temporaryPath) }
        workspace = URL(fileURLWithPath: String(cString: temporaryPath)).appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: origin, withIntermediateDirectories: true)
        try files.createDirectory(at: clone.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createDirectory(at: bin, withIntermediateDirectories: true)
        try files.createDirectory(at: proc, withIntermediateDirectories: true)
        let df = bin.appendingPathComponent("df")
        try """
        #!/bin/sh
        if [ -n "$RECLAIMED_TREE" ] && [ ! -e "$RECLAIMED_TREE" ]; then FREE_KIB=10485760; fi
        printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\\nfixture 400 400 %s 100%% /workspaces\\n' "$FREE_KIB"
        """.write(to: df, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: df.path)
        try git("-C", origin.path, "init", "-qb", "main")
        try Data("original".utf8).write(to: origin.appendingPathComponent("tracked"))
        try Data("ignored\n".utf8).write(to: origin.appendingPathComponent(".gitignore"))
        try git("-C", origin.path, "add", ".")
        try git("-C", origin.path, "commit", "-qm", "base")
        try git("clone", "-q", origin.path, clone.path)
    }

    func worktree(_ group: String, old: Bool = true, fromOutsidePullList: Bool = false) throws -> URL {
        let scope = "team+project-1-\(UUID().uuidString)"
        let directory = root.appendingPathComponent("worktrees/\(group)/\(scope)")
        let tree = ["plan", "build"].contains(group) ? directory.appendingPathComponent("team+project") : directory
        try FileManager.default.createDirectory(at: tree.deletingLastPathComponent(), withIntermediateDirectories: true)
        let repo = fromOutsidePullList ? origin : clone
        if fromOutsidePullList {
            try git("-C", repo.path, "update-ref", "refs/remotes/origin/main", "HEAD")
        }
        try git("-C", repo.path, "worktree", "add", "-q", "--detach", tree.path, "origin/main")
        if old { try age(tree) }
        return tree
    }

    func process(cwd: URL, arguments: [String]) throws {
        let entry = proc.appendingPathComponent(String(Int.random(in: 1...999_999)))
        try FileManager.default.createDirectory(at: entry, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: entry.appendingPathComponent("cwd").path, withDestinationPath: cwd.path)
        try Data(arguments.map { $0 + "\0" }.joined().utf8).write(to: entry.appendingPathComponent("cmdline"))
    }

    func testWorktree(run: String = UUID().uuidString, old: Bool = true) throws -> URL {
        let tree = root.appendingPathComponent("tests/\(run)/base")
        try FileManager.default.createDirectory(at: tree.deletingLastPathComponent(), withIntermediateDirectories: true)
        try git("-C", origin.path, "worktree", "add", "-q", "--detach", tree.path, "HEAD")
        if old { try age(tree) }
        return tree
    }

    func legacyBuild() throws -> URL {
        let tree = legacy.appendingPathComponent("worktrees/build/pull-list-team-project-1730000000/team-project")
        try FileManager.default.createDirectory(at: tree.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: legacyClone.deletingLastPathComponent(), withIntermediateDirectories: true)
        try git("clone", "-q", origin.path, legacyClone.path)
        try git("-C", legacyClone.path, "worktree", "add", "-qb", "pull-list/team-project-1730000000", tree.path, "origin/main")
        try age(tree)
        return tree
    }

    private func age(_ tree: URL) throws {
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -2 * 3600)],
            ofItemAtPath: tree.appendingPathComponent(".git").path
        )
    }

    @discardableResult
    func git(_ arguments: String...) throws -> String {
        try run("/usr/bin/git", arguments)
    }

    func reading(free: String) throws -> String {
        try run("/bin/bash", ["-c", CodespaceRunner.diskReadingScript, "disk-test", root.path],
                extraEnvironment: ["FREE_KIB": free])
    }

    func check(free: Int, enoughAfterRemoving tree: URL? = nil, forTests: Bool = false) throws -> String {
        try run("/bin/bash", ["-c", CodespaceRunner.diskSpaceScript, "disk-test", root.path, "200", proc.path, forTests ? "tests" : "agents"],
                extraEnvironment: ["FREE_KIB": String(free), "RECLAIMED_TREE": tree?.path ?? ""])
    }

    func preflight(_ script: String, enoughAfterRemoving tree: URL? = nil) throws -> Data {
        let parts = script.split(separator: "\n", maxSplits: 1)
        try #require(parts.count == 2)
        let arguments = parts[0].split(separator: " ")
        try #require(arguments.count == 6 && arguments[5] == "tests")
        let result = try run("/bin/bash", ["-c", String(parts[1]), "disk-test",
                                          root.path, String(arguments[3]), proc.path, String(arguments[5])],
                             extraEnvironment: ["FREE_KIB": "4096", "RECLAIMED_TREE": tree?.path ?? ""])
        return Data(result.utf8)
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: workspace)
    }

    private func run(_ executable: String, _ arguments: [String], extraEnvironment: [String: String] = [:]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = [
            "PATH": "\(bin.path):/usr/bin:/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.invalid",
            "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.invalid",
        ].merging(extraEnvironment) { _, value in value }
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw CLIRunner.Failure(message: "\(executable) exited \(process.terminationStatus)")
        }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
    }
}
