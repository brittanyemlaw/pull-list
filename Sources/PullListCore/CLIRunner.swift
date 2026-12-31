import Foundation

enum CLIRunner {
    static let clonesKey = "agentClonesFolder"

    static var clonesFolder: URL {
        let saved = UserDefaults.standard.string(forKey: clonesKey)?.trimmingCharacters(in: .whitespaces) ?? ""
        let path = saved.isEmpty ? "~/workspace" : saved
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
    }

    static let folder: URL = {
        let url = Storage.directory.appendingPathComponent("cli-runs", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    static let worktrees = Storage.directory.appendingPathComponent("worktrees", isDirectory: true)

    static var executable: String? {
        ["/opt/homebrew/bin/copilot", "/usr/local/bin/copilot", (("~/.local/bin/copilot") as NSString).expandingTildeInPath]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static var isAvailable: Bool { executable != nil }

    private static let searchPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    static var cleanEnvironment: [String: String] {
        let inherited = ProcessInfo.processInfo.environment
        var env = ["PATH": searchPath, "GIT_TERMINAL_PROMPT": "0"]
        for key in ["HOME", "USER", "LOGNAME", "LANG", "TMPDIR", "SSH_AUTH_SOCK", "SHELL"] {
            if let value = inherited[key] { env[key] = value }
        }
        return env
    }

    struct Checkout {
        let repo: String
        let path: String
    }

    struct Failure: Error {
        let message: String
    }

    @discardableResult
    private static func git(_ args: [String], in directory: String? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = (directory.map { ["-C", $0] } ?? []) + args
        process.environment = cleanEnvironment
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errors = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure(message: "git \(args.first ?? ""): " + (String(data: errors, encoding: .utf8) ?? "failed").trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func fetch(_ branch: String, in clone: String) throws {
        try git(["fetch", "--quiet", "origin", "+refs/heads/\(branch):refs/remotes/origin/\(branch)"], in: clone)
    }

    static func clone(of repo: String) -> String? {
        do {
            let location = try cloneLocation(of: repo, in: clonesFolder)
            if !location.existing {
                try FileManager.default.createDirectory(at: location.url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try git(["clone", "--quiet", "--filter=blob:none", "https://github.com/\(repo).git", location.url.path])
            }
            return location.url.path
        } catch {
            lastError = (error as? Failure)?.message ?? error.localizedDescription
            return nil
        }
    }

    static func cloneLocation(of repo: String, in root: URL) throws -> (url: URL, existing: Bool) {
        guard let target = RepositoryScope(repository: repo) else { throw Failure(message: "invalid repository: \(repo)") }
        let nested = root.appendingPathComponent(repo)
        let flat = root.appendingPathComponent(nested.lastPathComponent)
        let alternate = root.appendingPathComponent(slug(repo))
        let files = FileManager.default
        for url in [nested, flat, alternate] where files.fileExists(atPath: url.appendingPathComponent(".git").path) {
            if let remote = try? git(["remote", "get-url", "origin"], in: url.path),
               repoName(fromRemote: remote) == target.rawValue {
                return (url, true)
            }
        }
        // An existing flat clone can occupy the owner directory. Don't clone into its working tree.
        let owner = nested.deletingLastPathComponent()
        let destination = files.fileExists(atPath: owner.appendingPathComponent(".git").path) ? alternate : nested
        guard !files.fileExists(atPath: destination.path) else {
            throw Failure(message: "\(destination.path) exists but isn't a clone of \(repo)")
        }
        return (destination, false)
    }

    static func defaultBranch(of clone: String, hint: String?) throws -> String {
        if let hint, !hint.isEmpty { return hint }
        let head = try git(["ls-remote", "--symref", "origin", "HEAD"], in: clone)
        let prefix = "ref: refs/heads/"
        let suffix = "\tHEAD"
        guard let line = head.split(separator: "\n").first(where: { $0.hasPrefix(prefix) && $0.hasSuffix(suffix) }),
              line.count > prefix.count + suffix.count else {
            throw Failure(message: "couldn't determine origin's default branch")
        }
        return String(line.dropFirst(prefix.count).dropLast(suffix.count))
    }

    // Unlike a hyphen, '+' can't occur in either part of a GitHub repository name.
    static func slug(_ repo: String) -> String {
        repo.lowercased().replacingOccurrences(of: "/", with: "+")
    }

    nonisolated(unsafe) static var lastError: String?

    /// Read-only worktrees of each repo's default branch, in a folder of their own for `scope` so concurrent runs never share a checkout.
    static func planCheckouts(repos: [String], baseHint: [String: String], scope: String) -> (checkouts: [Checkout], missing: [String]) {
        var checkouts: [Checkout] = []
        var missing: [String] = []
        for repo in repos {
            guard let clone = clone(of: repo) else {
                missing.append(repo)
                continue
            }
            let folder = worktrees.appendingPathComponent("plan/\(scope)")
            let path = folder.appendingPathComponent(slug(repo)).path
            do {
                let branch = try defaultBranch(of: clone, hint: baseHint[repo])
                try fetch(branch, in: clone)
                if FileManager.default.fileExists(atPath: path) {
                    try git(["checkout", "--quiet", "--detach", "--force", "refs/remotes/origin/\(branch)"], in: path)
                } else {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try git(["worktree", "add", "--quiet", "--detach", path, "refs/remotes/origin/\(branch)"], in: clone)
                }
                checkouts.append(Checkout(repo: repo, path: path))
            } catch {
                lastError = (error as? Failure)?.message ?? error.localizedDescription
                missing.append(repo)
            }
        }
        return (checkouts, missing)
    }

    static func buildCheckouts(repos: [String], baseHint: [String: String], branch: String) -> (checkouts: [Checkout], missing: [String]) {
        var checkouts: [Checkout] = []
        var missing: [String] = []
        let root = worktrees.appendingPathComponent("build/\(branch.replacingOccurrences(of: "/", with: "-"))")
        for repo in repos {
            guard let clone = clone(of: repo) else {
                missing.append(repo)
                continue
            }
            let path = root.appendingPathComponent(slug(repo)).path
            do {
                let base = try defaultBranch(of: clone, hint: baseHint[repo])
                try fetch(base, in: clone)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                try git(["worktree", "add", "--quiet", "-b", branch, path, "refs/remotes/origin/\(base)"], in: clone)
                checkouts.append(Checkout(repo: repo, path: path))
            } catch {
                lastError = (error as? Failure)?.message ?? error.localizedDescription
                missing.append(repo)
            }
        }
        return (checkouts, missing)
    }

    static func scope(_ pr: WorkItem, _ kind: String = "") -> String {
        (kind.isEmpty ? "" : kind + "+") + slug(pr.repo) + "-\(pr.number)"
    }

    static func buildBranch(for pr: WorkItem, kind: AgentKind) -> String {
        "pull-list/\(scope(pr, kind == .adr ? "adr" : ""))-\(Int(Date().timeIntervalSince1970))"
    }

    static func describe(_ checkouts: [Checkout], missing: [String]) -> String {
        var lines = checkouts.map { "- \($0.repo): \($0.path)" }
        if !missing.isEmpty {
            lines.append("No local checkout for: \(missing.joined(separator: ", ")). Read those through the GitHub tools instead.")
        }
        return "Local checkouts:\n" + lines.joined(separator: "\n")
    }

    static let planDenied = [
        "shell(git push)", "shell(git commit)", "shell(gh pr create)", "shell(gh pr comment)",
        "shell(gh issue comment)", "shell(gh issue edit)", "shell(gh pr edit)", "shell(gh api)",
    ]

    static func requireToolFreeCLI(_ output: Data?, on host: String, agent: String = "Focus") throws {
        // Older versions treat an empty --available-tools list as all tools.
        guard let output, let line = String(decoding: output, as: UTF8.self).split(whereSeparator: \.isNewline).first,
              let version = line.wholeMatch(of: /(?:GitHub Copilot CLI )?v?([0-9]+)\.([0-9]+)\.([0-9]+)\.?/),
              let major = Int(version.1), let minor = Int(version.2), let patch = Int(version.3),
              (major, minor, patch) >= (1, 0, 115) else {
            throw Failure(message: "\(agent) requires stable Copilot CLI 1.0.115 or newer on \(host). Check copilot --version and update the CLI.")
        }
    }

    static func permissions(readOnly: Bool, toolFree: Bool = false, watch: Bool = false) -> [String] {
        if watch { return WatchRequest.permissions }
        if toolFree {
            return ["--no-custom-instructions", "--disable-builtin-mcps", "--available-tools=",
                    "--deny-tool=shell", "--deny-tool=write", "--deny-tool=read"]
        }
        if readOnly {
            return ["--no-custom-instructions", "--available-tools=view,glob,grep,github-mcp-server-pull_request_read",
                    "--allow-tool=read", "--allow-tool=github-mcp-server(pull_request_read)", "--deny-tool=shell", "--deny-tool=write"]
        }
        return ["--allow-all-tools", "--allow-all-paths"]
    }

    struct PromptInput {
        let arguments: [String]
        let stdin: FileHandle?

        init(_ prompt: String, toolFree: Bool) throws {
            guard toolFree else {
                arguments = ["-p", prompt]
                stdin = nil
                return
            }
            // An unlinked file avoids both argv limits and blocking on a full pipe before launch.
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try Data().write(to: url, options: .withoutOverwriting)
            let file = try FileHandle(forUpdating: url)
            try FileManager.default.removeItem(at: url)
            try file.write(contentsOf: Data(prompt.utf8))
            try file.seek(toOffset: 0)
            arguments = []
            stdin = file
        }
    }

    static func start(prompt: String, directory: String, extraDirs: [String], model: String?, denied: [String], resume: String? = nil, readOnly: Bool = false, toolFree: Bool = false, watch: Bool = false) throws -> String {
        guard let executable else { throw Failure(message: "the copilot cli isn't installed") }
        if toolFree || watch {
            try requireToolFreeCLI(shell("\(quoted(executable)) --version"), on: "this Mac", agent: watch ? "Watch" : "Focus")
            try Task.checkCancellation()
        }
        let base = folder.appendingPathComponent(UUID().uuidString).path
        let input = try PromptInput(prompt, toolFree: toolFree || watch)
        var args = [executable] + input.arguments + ["--no-ask-user", "--output-format", "json"]
        args += permissions(readOnly: readOnly, toolFree: toolFree, watch: watch)
        if let model { args += ["--model", model] }
        if let resume { args += ["--resume", resume] }
        for dir in extraDirs { args += ["--add-dir", dir] }
        for rule in denied { args += ["--deny-tool", rule] }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "\"$@\" >\"$PL_BASE.jsonl\" 2>\"$PL_BASE.log\"; echo $? >\"$PL_BASE.exit\"", "sh"] + args
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        if let stdin = input.stdin { process.standardInput = stdin }
        var env = cleanEnvironment
        env["PL_BASE"] = base
        process.environment = env
        try process.run()
        try String(process.processIdentifier).write(toFile: base + ".pid", atomically: true, encoding: .utf8)
        return base
    }

    struct Outcome {
        let exitCode: Int32
        let message: String
        let error: String
        var successfulTools: Set<String> = []
    }

    static func outcome(_ base: String) -> Outcome? {
        guard let code = (try? String(contentsOfFile: base + ".exit", encoding: .utf8))
            .flatMap({ Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) })
        else { return nil }
        var message = ""
        var tools: [String: String] = [:]
        var successful: Set<String> = []
        if let log = try? String(contentsOfFile: base + ".jsonl", encoding: .utf8) {
            for line in log.split(separator: "\n") {
                guard let data = line.data(using: .utf8),
                      let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      let payload = event["data"] as? [String: Any] else { continue }
                if let id = payload["toolCallId"] as? String {
                    if event["type"] as? String == "tool.execution_start" {
                        tools[id] = payload["toolName"] as? String
                    } else if event["type"] as? String == "tool.execution_complete",
                              payload["success"] as? Bool == true, let name = tools[id] {
                        successful.insert(name)
                    }
                }
                guard event["type"] as? String == "assistant.message",
                      let content = payload["content"] as? String,
                      !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else { continue }
                message = content
            }
        }
        let error = (try? String(contentsOfFile: base + ".log", encoding: .utf8)) ?? ""
        return Outcome(exitCode: code, message: message, error: String(error.suffix(400)), successfulTools: successful)
    }

    static func latestStep(_ base: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: base + ".jsonl") else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 200_000 ? size - 200_000 : 0)
        guard let data = try? handle.readToEnd(), let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n").reversed() {
            guard line.contains("\"assistant.intent\"") || line.contains("\"assistant.message\""),
                  let json = line.data(using: .utf8).flatMap({ (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }),
                  let data = json["data"] as? [String: Any]
            else { continue }
            let text = ((data["intent"] as? String) ?? (data["content"] as? String) ?? "")
                .split(whereSeparator: \.isNewline).first.map(String.init)?
                .trimmingCharacters(in: .whitespaces) ?? ""
            if !text.isEmpty, !text.hasPrefix("{"), !text.hasPrefix("```") { return String(text.prefix(80)) }
        }
        return nil
    }

    static let autofixDenied = [
        "shell(git push --force)", "shell(git push -f)", "shell(gh pr merge)", "shell(gh pr close)", "shell(gh pr ready)",
        "shell(gh pr edit)", "shell(gh pr create)", "shell(gh issue)",
    ]

    struct PullHead: Sendable {
        let ref: String
        let oid: String

        init(_ pr: WorkItem) throws {
            guard !pr.isIssue, pr.number > 0, let oid = pr.headOid, oid.count == 40, oid.allSatisfy(\.isHexDigit) else {
                throw Failure(message: "couldn't verify the head commit of \(pr.key); refresh and try again")
            }
            self.ref = "refs/pull/\(pr.number)/head"
            self.oid = oid
        }
    }

    static func chatCheckout(_ pr: WorkItem, scope: String, existing: String?) throws -> String {
        if pr.readOnlyChat {
            let head = try PullHead(pr)
            guard let clone = clone(of: pr.repo) else { throw Failure(message: lastError ?? "couldn't clone \(pr.repo)") }
            let path = worktrees.appendingPathComponent("chat/\(scope)").path
            try pullCheckout(head, in: clone, path: path)
            return path
        }
        if let existing, FileManager.default.fileExists(atPath: existing) { return existing }
        if let head = pr.originHead {
            if let path = branchCheckout(repo: pr.repo, number: pr.number, head: head, folder: "chat") { return path }
        } else {
            let setup = planCheckouts(repos: [pr.repo], baseHint: [pr.repo: pr.baseRef ?? ""], scope: scope)
            if let path = setup.checkouts.first?.path { return path }
        }
        throw Failure(message: lastError ?? "couldn't check out \(pr.key)")
    }

    static func pullCheckout(_ head: PullHead, in clone: String, path: String) throws {
        try git(["fetch", "--quiet", "origin", "+\(head.ref):\(head.ref)"], in: clone)
        guard try git(["rev-parse", head.ref], in: clone) == head.oid else {
            throw Failure(message: "the pull request head changed; refresh and try again")
        }
        try checkout(head.oid, in: clone, path: path)
    }

    private static func checkout(_ revision: String, in clone: String, path: String) throws {
        if FileManager.default.fileExists(atPath: path) {
            try git(["checkout", "--quiet", "--detach", "--force", revision], in: path)
            try git(["clean", "-fdq"], in: path)
        } else {
            try FileManager.default.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
            try git(["worktree", "add", "--quiet", "--detach", path, revision], in: clone)
        }
    }

    static func branchCheckout(repo: String, number: Int, head: String, folder: String = "autofix") -> String? {
        guard let clone = clone(of: repo) else { return nil }
        let root = worktrees.appendingPathComponent(folder)
        let path = root.appendingPathComponent("\(slug(repo))-\(number)").path
        do {
            try fetch(head, in: clone)
            try checkout("refs/remotes/origin/\(head)", in: clone, path: path)
            return path
        } catch {
            lastError = (error as? Failure)?.message ?? error.localizedDescription
            return nil
        }
    }

    static let fixhelpReviewDenied = autofixDenied + [
        "shell(git push)", "shell(git commit)", "shell(gh pr comment)", "shell(gh pr review)", "shell(gh api)",
    ]

    static let testDenied = [
        "shell(git push)", "shell(git commit)", "shell(gh pr create)", "shell(gh pr comment)", "shell(gh pr review)",
        "shell(gh pr merge)", "shell(gh pr close)", "shell(gh pr ready)", "shell(gh issue)", "shell(gh api)", "shell(gh codespace delete)",
        "shell(gh codespace create)",
    ]

    /// When a run's log was created, which is when its session started.
    nonisolated static func startTime(_ base: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: base + ".jsonl"))?[.creationDate] as? Date
    }

    static func testDirectory(for repo: String) -> String {
        let url = Storage.directory.appendingPathComponent("test-runs/\(slug(repo))/\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    static func sessionID(_ base: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: base + ".jsonl") else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 64_000), let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") where line.contains("\"session.start\"") {
            if let json = line.data(using: .utf8).flatMap({ (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }),
               let id = (json["data"] as? [String: Any])?["sessionId"] as? String {
                return id
            }
        }
        return nil
    }

    static let chatDenied = [
        "shell(git push --force)", "shell(git push -f)", "shell(gh pr merge)", "shell(gh pr close)", "shell(gh issue close)",
    ]

    struct Codespace: Sendable {
        let name: String
        let displayName: String
        let repository: String
        let state: String
        let lastUsedAt: Date?

        var available: Bool { state == "Available" }
        var shuttingDown: Bool { state == "ShuttingDown" }
    }

    struct CodespaceCheckout: Codable, Hashable, Sendable {
        let repo: String
        let ref: String
        let sha: String
    }

    static func codespaces(for pools: [CodespacePool], fetch: () -> Data? = fetchInventory) throws -> [Codespace] {
        let enabled = pools.filter(\.enabled)
        guard !enabled.isEmpty else { return [] }
        return try codespaceInventory(fetch: fetch).filter { item in enabled.contains { $0.contains(item) } }
    }

    private static func fetchInventory() -> Data? {
        shell("gh api --paginate --slurp 'user/codespaces?per_page=100'")
    }

    static func codespaceInventory(fetch: () -> Data? = fetchInventory) throws -> [Codespace] {
        guard let data = fetch() else {
            throw Failure(message: "Couldn't list Codespaces. Check gh login and Codespaces access in Settings > Codespaces.")
        }
        return try decodeCodespaces(data)
    }

    static func decodeCodespaces(_ data: Data) throws -> [Codespace] {
        struct Page: Decodable {
            struct Entry: Decodable {
                struct Repository: Decodable { let full_name: String }
                let name: String
                let display_name: String?
                let repository: Repository
                let state: String
                let last_used_at: String?
            }
            let codespaces: [Entry]
        }
        guard let pages = try? JSONDecoder().decode([Page].self, from: data) else {
            throw Failure(message: "Couldn't read the Codespaces list. Check your GitHub CLI version.")
        }
        let dates = ISO8601DateFormatter()
        dates.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return try pages.flatMap(\.codespaces).map { entry in
            guard CodespacePool.validName(entry.name) else { throw Failure(message: "Invalid name in the Codespaces list.") }
            let used = entry.last_used_at.flatMap { dates.date(from: $0) ?? ISO8601DateFormatter().date(from: $0) }
            return Codespace(name: entry.name, displayName: entry.display_name ?? "", repository: entry.repository.full_name,
                             state: entry.state, lastUsedAt: used)
        }
    }

    static func verify(_ pool: CodespacePool) throws -> [String] {
        guard shell("gh --version && env -u GH_TOKEN -u GITHUB_TOKEN gh codespace ssh --help") != nil else {
            throw Failure(message: "Install or update GitHub CLI (gh) on this Mac.")
        }
        guard shell("gh auth status --hostname github.com --active") != nil else {
            throw Failure(message: "Sign in with gh auth login on this Mac, then verify again.")
        }
        if pool.tests {
            guard let executable, shell("\(quoted(executable)) --version") != nil else {
                throw Failure(message: "Tests require Copilot CLI on this Mac. Install it and run copilot login.")
            }
        }
        var candidate = pool
        candidate.enabled = true
        let list = try codespaces(for: [candidate])
        if let message = pool.missing(in: list) { throw Failure(message: message) }
        var report = [pool.tests ? "GitHub CLI is signed in and Copilot CLI is installed. Check Copilot sign-in with copilot login." : "GitHub CLI is signed in."]
        for item in list {
            let label = "\(item.name) · \(item.repository) · \(item.state)"
            guard item.available else {
                report.append("\(label). Start it on GitHub to verify SSH and tools.")
                continue
            }
            let agent = pool.runsAgents(on: item.name)
            let tools = agent ? "git gh python3 copilot setsid base64" : "git"
            var check = "for t in \(tools); do command -v \"$t\" >/dev/null || echo \"Missing $t\"; done; test -w /workspaces || echo 'Cannot write to /workspaces'"
            if agent {
                check += "; gh auth status --hostname github.com >/dev/null 2>&1 || echo 'Check GitHub CLI sign-in in this Codespace'"
                check += "; copilot --version >/dev/null 2>&1 || echo 'Cannot run Copilot CLI'"
            }
            guard let output = CodespaceRunner.ssh(item.name, check, timeout: 60) else {
                throw Failure(message: "\(label). SSH failed. Check gh codespace ssh access and the Codespace's SSH setup.")
            }
            let errors = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            report.append("\(label). " + (errors.isEmpty ? "SSH and required tools available." : errors))
        }
        return report
    }

    private nonisolated static let checkoutProbe = #"for d in \#(CodespaceRunner.root)/tests/*/*; do [ -e "$d/.git" ] || continue; printf '%s|%s|%s\n' "$(git -C "$d" config --get remote.origin.url)" "$(git -C "$d" symbolic-ref -q --short HEAD || echo HEAD)" "$(git -C "$d" rev-parse HEAD)"; done"#

    /// What each repo in a running codespace has checked out. Read-only: it never takes git's index lock, so it's safe during a test.
    nonisolated static func checkouts(in codespace: String) -> [CodespaceCheckout]? {
        guard let data = CodespaceRunner.ssh(codespace, checkoutProbe, timeout: 60),
              let text = String(data: data, encoding: .utf8)
        else { return nil }
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 3, let repo = repoName(fromRemote: parts[0]), parts[2].count >= 40 else { return nil }
            return CodespaceCheckout(repo: repo, ref: parts[1], sha: parts[2])
        }
    }

    nonisolated static func repoName(fromRemote url: String) -> String? {
        let remote = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let prefixes = ["https://github.com/", "git@github.com:", "ssh://git@github.com/"]
        guard let prefix = prefixes.first(where: { remote.hasPrefix($0) }) else { return nil }
        var path = String(remote.dropFirst(prefix.count))
        if path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix(".git") { path = String(path.dropLast(4)) }
        return RepositoryScope(repository: path)?.rawValue
    }

    private nonisolated static func quoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    nonisolated static func shell(_ command: String, timeout: TimeInterval = 30) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.environment = cleanEnvironment
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let timer = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        timer.cancel()
        return process.terminationStatus == 0 ? data : nil
    }

    static func isAlive(_ base: String) -> Bool {
        if CodespaceRunner.remote(base) != nil { return CodespaceRunner.isAlive(base) }
        guard let pid = (try? String(contentsOfFile: base + ".pid", encoding: .utf8)).flatMap({ Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) else { return false }
        return kill(pid, 0) == 0
    }

    static let interrupted = "stopped before finishing, probably because Pull List or the Mac restarted. retry to run it again"

    @MainActor
    final class Commands {
        private let ssh: CodespaceRunner.SSH
        private(set) var pending: [String: Task<Void, Never>] = [:]
        private var cancellations: [String: Task<Void, Never>] = [:]

        init(ssh: @escaping CodespaceRunner.SSH = CodespaceRunner.ssh) {
            self.ssh = ssh
        }

        // A sync can still be writing the local files when the user cancels this run.
        @discardableResult
        private func enqueue(_ base: String, stopping: Bool = false,
                             _ work: @escaping @Sendable () -> Void) -> Task<Void, Never> {
            let previous = pending[base]
            let task = Task.detached {
                await previous?.value
                work()
            }
            pending[base] = task
            if stopping { cancellations[base] = task }
            Task {
                await task.value
                if cancellations[base] == task { cancellations[base] = nil }
                if pending[base] == task { pending[base] = nil }
            }
            return task
        }

        var hasPendingCancellations: Bool { !cancellations.isEmpty }

        func waitForCancellations() async {
            while let (base, task) = cancellations.first {
                await task.value
                if cancellations[base] == task { cancellations[base] = nil }
            }
        }

        func sync(_ base: String) async {
            await enqueue(base) { [ssh] in CodespaceRunner.sync(base, ssh: ssh) }.value
        }

        func stop(_ base: String) {
            guard cancellations[base] == nil else { return }
            guard CodespaceRunner.remote(base) != nil else { return stopLocal(base) }
            enqueue(base, stopping: true) { [ssh] in CodespaceRunner.stop(base, ssh: ssh) }
        }

        func cleanUp(_ base: String, stopping: Bool = false) {
            guard CodespaceRunner.remote(base) != nil else {
                if stopping { stopLocal(base) }
                return cleanUpLocal(base)
            }
            let needsStop = stopping && cancellations[base] == nil
            enqueue(base, stopping: stopping) { [ssh] in
                if needsStop { CodespaceRunner.stop(base, ssh: ssh) }
                CodespaceRunner.cleanUp(base, ssh: ssh)
                cleanUpLocal(base)
            }
        }
    }

    private static func stopLocal(_ base: String) {
        guard let pid = (try? String(contentsOfFile: base + ".pid", encoding: .utf8)).flatMap({ Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) else { return }
        let pgrep = Process()
        pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pgrep.arguments = ["-P", String(pid)]
        let out = Pipe()
        pgrep.standardOutput = out
        try? pgrep.run()
        let children = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        pgrep.waitUntilExit()
        for child in children.split(whereSeparator: \.isNewline).compactMap({ Int32($0) }) {
            kill(child, SIGTERM)
        }
        kill(pid, SIGTERM)
    }

    private static func cleanUpLocal(_ base: String) {
        for suffix in [".jsonl", ".log", ".exit", ".pid"] {
            try? FileManager.default.removeItem(atPath: base + suffix)
        }
    }
}
