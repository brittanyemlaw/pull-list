import Foundation
import Testing
@testable import PullListCore

@Test func cloneLayoutChecksOriginAndPrefersOwnerDirectory() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let flat = root.appendingPathComponent("api")
    let nested = root.appendingPathComponent("team/api")
    try makeClone(flat, origin: "git@github.com:TEAM/API.git")
    let reused = try CLIRunner.cloneLocation(of: "team/api", in: root)
    #expect(reused.existing && reused.url.path == flat.path)
    let other = try CLIRunner.cloneLocation(of: "other/api", in: root)
    #expect(!other.existing && other.url.path == root.appendingPathComponent("other/api").path)
    try makeClone(nested, origin: "https://github.com/team/api.git/")
    #expect(try CLIRunner.cloneLocation(of: "team/api", in: root).url.path == nested.path)
    let sibling = try CLIRunner.cloneLocation(of: "api/docs", in: root)
    #expect(sibling.url.path == root.appendingPathComponent("api+docs").path)
}

@Test func occupiedAndMalformedClonePathsAreRejected() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try makeClone(root.appendingPathComponent("team/api"), origin: "https://example.com/team/api.git")
    #expect(throws: CLIRunner.Failure.self) { try CLIRunner.cloneLocation(of: "team/api", in: root) }
    for repo in ["team", "*", "team/..", "team/.git", "team/api/sub", "team/api;"] {
        #expect(throws: CLIRunner.Failure.self) { try CLIRunner.cloneLocation(of: repo, in: root) }
        #expect(throws: CLIRunner.Failure.self) { try CodespaceRunner.cloneScript(for: repo) }
    }
}

private func makeClone(_ url: URL, origin: String) throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    for args in [["init", "--quiet"], ["remote", "add", "origin", origin]] {
        let git = Process()
        let executable = try #require(CLIRunner.tool("git"))
        git.executableURL = executable
        git.currentDirectoryURL = url
        git.arguments = args
        try git.run()
        git.waitUntilExit()
        try #require(git.terminationStatus == 0)
    }
}

@Test func worktreeNamesPreserveOwnerBoundary() {
    let repos = ["a-b/c", "a/b-c", "other/c"]
    #expect(Set(repos.map(CLIRunner.slug)).count == repos.count)
    #expect(Set(repos.map { CodespaceRunner.worktree("plan", "scope", repo: $0) }).count == repos.count)
    #expect(CLIRunner.slug("Team/API") == CLIRunner.slug("team/api"))
}

@MainActor
@Test func projectNamesIncludeOwnerAndKeepTheNumberAndRound() {
    #expect(LocalPlan.projectName(repo: "team/api", number: 1) == "Build team/api#1")
    let name = LocalPlan.projectName(repo: "team/a-really-long-repository-name", number: 123, round: 4)
    #expect(name.count <= 40)
    #expect(name.hasPrefix("Plan team/"))
    #expect(name.hasSuffix("#123 round 4"))
}
