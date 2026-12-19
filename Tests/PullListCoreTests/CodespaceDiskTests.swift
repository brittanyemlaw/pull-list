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

@Test func agentDiskCleanupReclaimsOnlyUntilThereIsEnoughSpace() throws {
    let fixture = try DiskFixture()
    defer { fixture.cleanUp() }
    let plan = try fixture.worktree("plan")
    let autofix = try fixture.worktree("autofix")

    #expect(try fixture.check(free: 200) == "ready")
    #expect(FileManager.default.fileExists(atPath: plan.path))
    #expect(try fixture.check(free: 0, enoughAfterRemoving: plan) == "ready")
    #expect(!FileManager.default.fileExists(atPath: plan.path))
    #expect(FileManager.default.fileExists(atPath: autofix.path))
}

@Test func agentDiskCleanupPreservesWorkWithLocalState() throws {
    let fixture = try DiskFixture()
    defer { fixture.cleanUp() }
    let tracked = try fixture.worktree("plan")
    let ignored = try fixture.worktree("autofix")
    let unpublished = try fixture.worktree("autofix")
    let reflog = try fixture.worktree("plan")
    let locked = try fixture.worktree("plan")
    let recent = try fixture.worktree("autofix", old: false)
    let chat = try fixture.worktree("chat")
    let foreign = try fixture.worktree("plan", fromOutsidePullList: true)
    let removable = try fixture.worktree("autofix")
    try Data("changed".utf8).write(to: tracked.appendingPathComponent("tracked"))
    try Data("notes".utf8).write(to: ignored.appendingPathComponent("ignored"))
    try fixture.git("-C", unpublished.path, "commit", "-qm", "local", "--allow-empty")
    try fixture.git("-C", reflog.path, "commit", "-qm", "local", "--allow-empty")
    try fixture.git("-C", reflog.path, "reset", "--soft", "origin/main")
    try fixture.git("-C", fixture.clone.path, "worktree", "lock", locked.path)

    #expect(try fixture.check(free: 0) == "low 0")
    #expect(!FileManager.default.fileExists(atPath: removable.path))
    for preserved in [tracked, ignored, unpublished, reflog, locked, recent, chat, foreign] {
        #expect(FileManager.default.fileExists(atPath: preserved.path))
    }
}

@Test func agentDiskCleanupDefersWhileAnotherAgentIsRunning() throws {
    let fixture = try DiskFixture()
    defer { fixture.cleanUp() }
    let plan = try fixture.worktree("plan")
    for root in [fixture.root, fixture.legacy] {
        let runs = root.appendingPathComponent("runs")
        try FileManager.default.createDirectory(at: runs, withIntermediateDirectories: true)
        let marker = runs.appendingPathComponent("run.pid")
        try "\(ProcessInfo.processInfo.processIdentifier)\n".write(to: marker, atomically: true, encoding: .utf8)

        #expect(try fixture.check(free: 0) == "busy 0")
        #expect(FileManager.default.fileExists(atPath: plan.path))
        try FileManager.default.removeItem(at: marker)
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

@Test func agentDiskCleanupPreservesBuildCommitsOnlyInItsHeadReflog() throws {
    let fixture = try DiskFixture()
    defer { fixture.cleanUp() }
    let build = try fixture.legacyBuild()
    try fixture.git("-C", build.path, "commit", "-qm", "unpublished build", "--allow-empty")
    try fixture.git("-C", build.path, "reset", "--soft", "origin/main")

    #expect(try fixture.check(free: 0) == "low 0")
    #expect(FileManager.default.fileExists(atPath: build.path))
}

private struct DiskFixture {
    let workspace: URL
    var root: URL { workspace.appendingPathComponent(".pull-list") }
    var clone: URL { root.appendingPathComponent("clones/team/project") }
    var legacy: URL { workspace.appendingPathComponent("pull-list") }
    var legacyClone: URL { legacy.appendingPathComponent("clones/team-project") }
    private var origin: URL { workspace.appendingPathComponent("origin") }
    private var bin: URL { workspace.appendingPathComponent("bin") }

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
        let df = bin.appendingPathComponent("df")
        try """
        #!/bin/sh
        if [ -n "$RECLAIMED_TREE" ] && [ ! -e "$RECLAIMED_TREE" ]; then FREE_KIB=200; fi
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
        let tree = group == "plan" ? directory.appendingPathComponent("team+project") : directory
        try FileManager.default.createDirectory(at: tree.deletingLastPathComponent(), withIntermediateDirectories: true)
        let repo = fromOutsidePullList ? origin : clone
        if fromOutsidePullList {
            try git("-C", repo.path, "update-ref", "refs/remotes/origin/main", "HEAD")
        }
        try git("-C", repo.path, "worktree", "add", "-q", "--detach", tree.path, "origin/main")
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

    func check(free: Int, enoughAfterRemoving tree: URL? = nil) throws -> String {
        try run("/bin/bash", ["-c", CodespaceRunner.diskSpaceScript, "disk-test", root.path, "200"],
                extraEnvironment: ["FREE_KIB": String(free), "RECLAIMED_TREE": tree?.path ?? ""])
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
