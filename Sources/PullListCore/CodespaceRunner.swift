import Foundation

/// Runs Copilot CLI agents in their assigned Codespace using its own GitHub access.
/// A run's files live in the codespace; Pull List keeps a local copy under the same base path, refreshed by `sync`, so the readers in CLIRunner work unchanged.
enum CodespaceRunner {
    static let root = "/workspaces/.pull-list"
    typealias SSH = @Sendable (String, String, TimeInterval) -> Data?

    struct Remote: Codable {
        let codespace: String
        let base: String
    }

    private static func markerPath(_ base: String) -> String { base + ".remote" }

    static func remote(_ base: String) -> Remote? {
        guard let data = FileManager.default.contents(atPath: markerPath(base)) else { return nil }
        return try? JSONDecoder().decode(Remote.self, from: data)
    }

    /// Waits for an in-progress shutdown before starting the Codespace.
    @discardableResult
    static func ensureStarted(_ codespace: CLIRunner.Codespace, forTests: Bool = false,
                              readinessTimeout: TimeInterval = 300, pollInterval: TimeInterval = 10,
                              shell: (String, TimeInterval) -> Data? = CLIRunner.shell) async throws -> Bool {
        try Task.checkCancellation()
        if codespace.available { return false }
        let label = codespace.displayName.isEmpty ? codespace.name : codespace.displayName
        let endpoint = "user/codespaces/\(codespace.name)"
        func currentState() -> String? {
            shell("gh api \(endpoint) --jq .state", 30).map {
                String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        var state = currentState() ?? codespace.state
        if state == "ShuttingDown" {
            let deadline = Date().addingTimeInterval(readinessTimeout)
            while state == "ShuttingDown" {
                guard Date() < deadline else {
                    throw CLIRunner.Failure(message: "\(label) didn't finish shutting down within 5 minutes. Retry once it's stopped.")
                }
                try await Task.sleep(for: .seconds(pollInterval))
                state = currentState() ?? state
            }
        }
        try Task.checkCancellation()
        if state == "Available" { return false }
        let started = state != "Starting"
        if started, shell("gh api -X POST \(endpoint)/start", 60) == nil {
            throw CLIRunner.Failure(message: "Couldn't start \(label) (\(state)). Check its status on GitHub.")
        }
        let deadline = Date().addingTimeInterval(readinessTimeout)
        while Date() < deadline {
            try await Task.sleep(for: .seconds(pollInterval))
            if currentState() == "Available" { return started }
        }
        let timeout = "\(label) didn't start within 5 minutes."
        if forTests && started {
            do {
                try stopAfterFailedTestSetup(codespace.name, shell: shell)
            } catch {
                NSLog("%@", error.message)
                throw CLIRunner.Failure(message: "\(timeout) \(error.message)")
            }
            throw CLIRunner.Failure(message: "\(timeout) Pull List requested a stop. Retry the test.")
        }
        throw CLIRunner.Failure(message: "\(timeout) Retry once it's running.")
    }

    static func stopAfterFailedTestSetup(_ codespace: String,
                                         shell: (String, TimeInterval) -> Data? = CLIRunner.shell) throws(CLIRunner.Failure) {
        guard shell("gh api -X POST user/codespaces/\(codespace)/stop", 60) != nil else {
            throw CLIRunner.Failure(message: "Couldn't stop \(codespace) after test setup failed. Check its status on GitHub.")
        }
    }

    /// A git credential helper that hands git the codespace's own token whenever it's needed, including lazy blob fetches while the agent reads files. The token isn't stored.
    private static let credentialHelper = #"!f() { echo username=x-access-token; echo password=$(python3 -c "import json;print(json.load(open('/workspaces/.codespaces/shared/user-secrets-envs.json'))['GITHUB_TOKEN'])"); }; f"#

    private static let tokenLine = #"T=$(python3 -c "import json;print(json.load(open('/workspaces/.codespaces/shared/user-secrets-envs.json'))['GITHUB_TOKEN'])"); AUTH="Authorization: basic $(printf 'x-access-token:%s' "$T" | base64 -w0)""#

    /// What a run needs checked out in the codespace.
    struct Spec: Sendable {
        enum Mode: Sendable {
            /// A detached checkout of the default branch (or the hinted one).
            case readOnly(hint: String)
            /// A detached checkout of a pull request's branch.
            case branch(head: String)
            case pull(CLIRunner.PullHead)
            /// A new branch from the default branch (or the hinted one).
            case newBranch(hint: String, branch: String)
        }

        let repo: String
        let path: String
        let mode: Mode
        var needsWrite = false
        /// Keep an existing checkout at `path` instead of creating one.
        var reuse = false
    }

    struct Setup: Sendable {
        var checkouts: [CLIRunner.Checkout] = []
        var missing: [String] = []
        /// Repos checked out where the codespace's token can't push.
        var readOnly: [String] = []
    }

    static func worktree(_ group: String, _ name: String, repo: String? = nil) -> String {
        "\(root)/worktrees/\(group)/\(name)" + (repo.map { "/" + CLIRunner.slug($0) } ?? "")
    }

    static func cloneScript(for repo: String) throws -> String {
        guard let target = RepositoryScope(repository: repo), let basename = repo.split(separator: "/").last else {
            throw CLIRunner.Failure(message: "invalid repository: \(repo)")
        }
        let name = target.rawValue
        let legacy = repo.replacingOccurrences(of: "/", with: "-")
        return """
        matches() {
          [ -e "$1/.git" ] || return 1
          remote=$(git -C "$1" remote get-url origin | tr '[:upper:]' '[:lower:]')
          remote=${remote%/}
          case "${remote%.git}" in
            https://github.com/\(name)|git@github.com:\(name)|ssh://git@github.com/\(name)) return 0;;
            *) return 1;;
          esac
        }
        clone=\(root)/clones/\(name)
        if [ -e "${clone%/*}/.git" ]; then clone=\(root)/clones/\(CLIRunner.slug(repo)); fi
        if ! matches "$clone"; then
          if matches \(root)/clones/\(legacy); then
            clone=\(root)/clones/\(legacy)
          else
            [ ! -e "$clone" ] && mkdir -p "${clone%/*}" || return 1
            options=(--filter=blob:none)
            for ref in /workspaces/\(repo) /workspaces/\(basename); do
              if matches "$ref"; then options=(--reference "$ref"); break; fi
            done
            git -c credential.helper= -c \(quoted("credential.helper=" + credentialHelper)) clone -q --no-checkout "${options[@]}" https://github.com/\(repo) "$clone" || return 1
          fi
        fi
        cd "$clone" && git config credential.helper \(quoted(credentialHelper)) || return 1
        """
    }

    static func chatSpec(_ pr: WorkItem, scope: String, existing: String? = nil) throws -> Spec {
        let mode: Spec.Mode
        if pr.isIssue {
            mode = .readOnly(hint: pr.baseRef ?? "")
        } else if let head = pr.originHead {
            mode = .branch(head: head)
        } else {
            mode = .pull(try CLIRunner.PullHead(pr))
        }
        return Spec(repo: pr.repo, path: existing ?? worktree("chat", scope), mode: mode, reuse: existing != nil)
    }

    /// Prepares clones and worktrees in the codespace with plain git; no agent is involved.
    static func prepare(codespace: String, _ specs: [Spec]) throws -> Setup {
        var script = "mkdir -p \(root)/clones \(root)/runs\n"
        for spec in specs {
            let repo = spec.repo
            let tree = quoted(spec.path)
            var checkout: String
            switch spec.mode {
            case .readOnly(let hint):
                checkout = """
                B=\(quoted(hint)); [ -n "$B" ] || B=$(git ls-remote --symref origin HEAD | awk '/^ref:/{sub("refs/heads/","",$2); print $2}')
                [ -n "$B" ] && git fetch -q origin "+refs/heads/$B:refs/remotes/origin/$B" || return 1
                mkdir -p "$(dirname \(tree))" && git worktree add -q --detach \(tree) "origin/$B" || return 1
                """
            case .branch(let head):
                checkout = """
                B=\(quoted(head))
                git fetch -q origin "+refs/heads/$B:refs/remotes/origin/$B" || return 1
                mkdir -p "$(dirname \(tree))" && git worktree add -q --detach \(tree) "origin/$B" || return 1
                """
            case .pull(let head):
                guard !spec.needsWrite else { throw CLIRunner.Failure(message: "a pull request ref is read-only") }
                checkout = """
                git fetch -q origin "+\(head.ref):\(head.ref)" || return 1
                [ "$(git rev-parse \(head.ref))" = "\(head.oid)" ] || return 1
                mkdir -p "$(dirname \(tree))" && git worktree add -q --detach \(tree) \(head.oid) || return 1
                """
            case .newBranch(let hint, let branch):
                checkout = """
                B=\(quoted(hint)); [ -n "$B" ] || B=$(git ls-remote --symref origin HEAD | awk '/^ref:/{sub("refs/heads/","",$2); print $2}')
                [ -n "$B" ] && git fetch -q origin "+refs/heads/$B:refs/remotes/origin/$B" || return 1
                mkdir -p "$(dirname \(tree))" && git worktree add -q -b \(quoted(branch)) \(tree) "origin/$B" || return 1
                """
            }
            if spec.reuse {
                checkout = "if [ ! -f \(tree)/.git ]; then\n\(checkout)\nfi"
            }
            let write = spec.needsWrite
                ? "git push --dry-run -q origin \"refs/remotes/origin/$B:refs/heads/pull-list-write-check\" >/dev/null 2>&1 || W=no"
                : ""
            script += """
            prepare() {
            \(try cloneScript(for: repo))
            \(checkout)
              \(write)
              echo "${W:-ok}"
            }
            W=""; R=$( (prepare) 2>/dev/null | tail -1 )
            case "$R" in ok) echo "ok \(repo) \(spec.path)";; no) echo "nowrite \(repo) \(spec.path)";; *) echo "missing \(repo)";; esac

            """
        }
        guard let output = ssh(codespace, script, timeout: 1800), let text = String(data: output, encoding: .utf8) else {
            throw CLIRunner.Failure(message: "Couldn't prepare checkouts in \(codespace). Verify SSH and prerequisites in Settings > Codespaces.")
        }
        var setup = Setup()
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
            switch parts.first {
            case "ok"? where parts.count == 3:
                setup.checkouts.append(CLIRunner.Checkout(repo: parts[1], path: parts[2]))
            case "nowrite"? where parts.count == 3:
                setup.checkouts.append(CLIRunner.Checkout(repo: parts[1], path: parts[2]))
                setup.readOnly.append(parts[1])
            case "missing"? where parts.count >= 2:
                setup.missing.append(parts[1])
            default:
                break
            }
        }
        return setup
    }

    /// Fresh read-only worktrees of each repo's default branch (or the hinted branch) in the codespace.
    static func planCheckouts(codespace: String, repos: [String], baseHint: [String: String], scope: String) throws -> [CLIRunner.Checkout] {
        let setup = try prepare(codespace: codespace, repos.map { Spec(repo: $0, path: worktree("plan", scope, repo: $0), mode: .readOnly(hint: baseHint[$0] ?? "")) })
        guard !setup.checkouts.isEmpty else { throw CLIRunner.Failure(message: "couldn't check out \(repos.joined(separator: ", ")) in \(codespace)") }
        return setup.checkouts
    }

    /// Starts the copilot cli in the background in the codespace and returns a local base path for it.
    static func start(codespace: String, prompt: String, directory: String, extraDirs: [String], model: String?, denied: [String], resume: String? = nil, readOnly: Bool = false, toolFree: Bool = false, watch: Bool = false) throws -> String {
        if toolFree || watch {
            try CLIRunner.requireToolFreeCLI(ssh(codespace, "copilot --version", timeout: 30), on: codespace, agent: watch ? "Watch" : "Focus")
            try Task.checkCancellation()
        }
        let id = UUID().uuidString
        let remoteBase = "\(root)/runs/\(id)"
        let input = try CLIRunner.PromptInput(prompt, toolFree: toolFree || watch)
        var args = ["copilot", "--no-ask-user", "--output-format", "json"]
        let upload: String
        if input.stdin != nil {
            upload = """
            (umask 077; cat > \(remoteBase).prompt)
            test "$(wc -c < \(remoteBase).prompt)" -eq \(prompt.utf8.count) || { rm -f \(remoteBase).prompt; exit 1; }
            """
            args += ["<", "\(remoteBase).prompt"]
        } else {
            upload = "echo \(Data(prompt.utf8).base64EncodedString()) | base64 -d > \(remoteBase).prompt"
            args += ["-p", "\"$(cat \(remoteBase).prompt)\""]
        }
        args += CLIRunner.permissions(readOnly: readOnly, toolFree: toolFree, watch: watch).map(quoted)
        if let model { args += ["--model", quoted(model)] }
        if let resume { args += ["--resume", quoted(resume)] }
        for dir in extraDirs { args += ["--add-dir", quoted(dir)] }
        for rule in denied { args += ["--deny-tool", quoted(rule)] }
        let script = """
        set -e
        \(tokenLine)
        mkdir -p \(root)/runs
        \(upload)
        cd \(quoted(directory))
        GITHUB_TOKEN="$T" GH_TOKEN="$T" nohup setsid sh -c '\(args.joined(separator: " ").replacingOccurrences(of: "'", with: "'\\''")) > \(remoteBase).jsonl 2> \(remoteBase).log; echo $? > \(remoteBase).exit' > /dev/null 2>&1 &
        echo $! > \(remoteBase).pid
        echo started
        """
        guard let output = ssh(codespace, script, timeout: 120, stdin: input.stdin), String(data: output, encoding: .utf8)?.contains("started") == true else {
            throw CLIRunner.Failure(message: "Couldn't start the agent in \(codespace). Verify SSH and prerequisites in Settings > Codespaces.")
        }
        let base = CLIRunner.folder.appendingPathComponent(id).path
        let marker = try JSONEncoder().encode(Remote(codespace: codespace, base: remoteBase))
        try marker.write(to: URL(fileURLWithPath: markerPath(base)))
        FileManager.default.createFile(atPath: base + ".jsonl", contents: Data())
        try "remote".write(toFile: base + ".pid", atomically: true, encoding: .utf8)
        return base
    }

    /// Copies new log output, the exit code and whether the process is alive from the codespace into the local base files. Returns false if the codespace couldn't be reached, in which case the run is left as it was.
    @discardableResult
    static func sync(_ base: String, ssh: SSH = ssh) -> Bool {
        guard let remote = remote(base) else { return false }
        let offset = ((try? FileManager.default.attributesOfItem(atPath: base + ".jsonl"))?[.size] as? Int) ?? 0
        let script = """
        B=\(remote.base)
        if [ -f $B.pid ] && kill -0 $(cat $B.pid) 2>/dev/null; then echo alive; else echo dead; fi
        cat $B.exit 2>/dev/null || echo none
        tail -c 4000 $B.log 2>/dev/null | base64 -w0; echo
        tail -c +\(offset + 1) $B.jsonl 2>/dev/null
        """
        guard let output = ssh(remote.codespace, script, 60) else { return false }
        var lines = output.split(separator: UInt8(ascii: "\n"), maxSplits: 3, omittingEmptySubsequences: false)
        guard lines.count >= 3 else { return false }
        let alive = String(decoding: lines.removeFirst(), as: UTF8.self) == "alive"
        let exit = String(decoding: lines.removeFirst(), as: UTF8.self)
        let log = Data(base64Encoded: String(decoding: lines.removeFirst(), as: UTF8.self)) ?? Data()
        let appended = lines.first.map { Data($0) } ?? Data()
        if !appended.isEmpty, let handle = FileHandle(forWritingAtPath: base + ".jsonl") {
            handle.seekToEndOfFile()
            handle.write(appended)
            try? handle.close()
        }
        try? log.write(to: URL(fileURLWithPath: base + ".log"))
        if exit != "none" { try? exit.write(toFile: base + ".exit", atomically: true, encoding: .utf8) }
        try? (alive || exit != "none" ? "remote" : "gone").write(toFile: base + ".pid", atomically: true, encoding: .utf8)
        return true
    }

    /// Whether a remote run is still going, as of its last sync.
    static func isAlive(_ base: String) -> Bool {
        (try? String(contentsOfFile: base + ".pid", encoding: .utf8)) == "remote"
    }

    static func stop(_ base: String, ssh: SSH = ssh) {
        guard let remote = remote(base) else { return }
        _ = ssh(remote.codespace, "P=$(cat \(remote.base).pid 2>/dev/null) && pkill -TERM -s $P; kill $P 2>/dev/null; true", 60)
    }

    static func cleanUp(_ base: String, ssh: SSH = ssh) {
        guard let remote = remote(base) else { return }
        _ = ssh(remote.codespace, "rm -f \(remote.base).prompt \(remote.base).jsonl \(remote.base).log \(remote.base).exit \(remote.base).pid", 60)
        try? FileManager.default.removeItem(atPath: markerPath(base))
    }

    private static func quoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func ssh(_ codespace: String, _ script: String, timeout: TimeInterval) -> Data? {
        ssh(codespace, script, timeout: timeout, stdin: nil)
    }

    private static func ssh(_ codespace: String, _ script: String, timeout: TimeInterval, stdin: FileHandle?) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "env -u GH_TOKEN -u GITHUB_TOKEN gh codespace ssh -c \"$1\" -- \"$2\"", "sh", codespace, "bash -c \(quoted(script))"]
        if let stdin { process.standardInput = stdin }
        process.environment = CLIRunner.cleanEnvironment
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
}
