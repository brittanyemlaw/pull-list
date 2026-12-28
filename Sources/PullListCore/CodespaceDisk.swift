import Foundation

enum AgentDisk: Equatable {
    case free(Int)
    case failed
    case unavailable(String)

    var label: String {
        switch self {
        case .free(let kib):
            let gib = Double(kib) / (1024 * 1024)
            return "\(gib.formatted(.number.precision(.fractionLength(0...1)))) GiB free"
        case .failed: return "Check failed"
        case .unavailable(let status): return status
        }
    }

    var isLow: Bool {
        guard case .free(let kib) = self else { return false }
        return kib < CodespaceRunner.minimumFreeKiB
    }
}

extension CodespaceRunner {
    private static let minimumFreeGiB = 10
    static let minimumFreeKiB = minimumFreeGiB * 1024 * 1024

    static func freeKiB(in codespace: String) -> Int? {
        let script = "set -- \(root)\n" + diskReadingScript
        guard let data = ssh(codespace, script, timeout: 30) else { return nil }
        return parseFreeKiB(String(decoding: data, as: UTF8.self))
    }

    static func parseFreeKiB(_ output: String) -> Int? {
        let value = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.wholeMatch(of: /[0-9]+/) != nil else { return nil }
        return Int(value)
    }

    enum DiskCheckFailure: LocalizedError {
        case low(codespace: String, freeKiB: Int, forTests: Bool, cleanupConfirmed: Bool)
        case unavailable(codespace: String)

        var errorDescription: String? {
            switch self {
            case let .low(codespace, freeKiB, forTests, cleanupConfirmed):
                let worktrees = forTests ? "Pull List test worktrees" : "Pull List agent worktrees"
                let detail = cleanupConfirmed ? " after cleanup of idle \(worktrees)" : ". Couldn't confirm cleanup"
                return "\(codespace) has only \(freeKiB / 1024) MiB free in /workspaces (needs \(minimumFreeGiB) GiB)\(detail). Free space or use another Codespace."
            case let .unavailable(codespace):
                return "Couldn't check free disk space in \(codespace). Verify SSH in Settings > Codespaces."
            }
        }
    }

    static func ensureDiskSpace(in codespace: String, forTests: Bool = false,
                                retryDelay: TimeInterval = 5,
                                ssh: (String, String, TimeInterval) throws -> Data? = CodespaceRunner.ssh) throws {
        let arguments = "set -- \(root) \(minimumFreeKiB) /proc \(forTests ? "tests" : "agents")\n"
        func check(_ script: String, timeout: TimeInterval, cleanup: Bool) throws -> Bool {
            guard let data = try ssh(codespace, arguments + script, timeout) else { return false }
            let fields = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace)
            if fields == ["ready"] { return true }
            guard fields.count == 2, fields[0] == "low",
                  let free = Int(fields[1]), free >= 0, free < minimumFreeKiB else { return false }
            throw DiskCheckFailure.low(codespace: codespace, freeKiB: free, forTests: forTests, cleanupConfirmed: cleanup)
        }
        if try check(diskSpaceScript, timeout: 1800, cleanup: true) { return }
        // A lost SSH response doesn't mean the cleanup didn't run.
        if forTests {
            Thread.sleep(forTimeInterval: retryDelay)
            if try check(diskProbeScript + "\necho \"low $free\"", timeout: 60, cleanup: false) { return }
        }
        throw DiskCheckFailure.unavailable(codespace: codespace)
    }

    private static let diskMeasurement = #"""
    export LC_ALL=C
    root=$1

    free_kib() {
      local free
      free=$(df -Pk "${root%/*}" | awk 'NR == 2 && $4 ~ /^[0-9]+$/ { print $4 }')
      [[ $free =~ ^[0-9]+$ ]] || return 1
      printf '%s\n' "$free"
    }
    """#

    static let diskReadingScript = diskMeasurement + "\nfree_kib"

    private static let diskProbeScript = diskMeasurement + "\n" + #"""
    export GIT_OPTIONAL_LOCKS=0 GIT_NO_LAZY_FETCH=1
    shopt -s nullglob
    legacy="${root%/*}/pull-list"
    minimum_free=$2
    proc=${3:-/proc}
    role=${4:-agents}

    free=$(free_kib) || exit 1
    if (( free >= minimum_free )); then echo ready; exit 0; fi
    """#

    /// Below the minimum, reclaims idle worktrees for the launching role, including local changes. Branches stay in their clones.
    static let diskSpaceScript = diskProbeScript + "\n" + #"""

    in_use=()
    for process in "$proc"/[0-9]*; do
      path=$(readlink "$process/cwd" 2>/dev/null) && in_use+=("$path")
      while IFS= read -r -d '' path; do
        in_use+=("$path")
      done < "$process/cmdline" 2>/dev/null
    done

    # Matches the tree as a working directory or anywhere in an argument, such as the agent's sh -c wrapper.
    used() {
      local path
      for path in "${in_use[@]}"; do
        case "$path" in
          "$1" | "$1"/* | *[\ \'\"=]"$1" | *[\ \'\"=]"$1"[/\ \'\"]*) return 0 ;;
        esac
      done
      return 1
    }

    reclaim() {
      local storage=$1 tree=$2 common admin
      [[ -f "$tree/.git" && ! -L "$tree/.git" ]] || return 1
      [[ $(cd -P -- "$tree" && pwd -P) == "$tree" ]] || return 1
      used "$tree" && return 1
      # Leave a launch time to start its agent after preparing the checkout.
      [[ -n $(find "$tree/.git" -mmin +10 -print) ]] || return 1
      common=$(git -C "$tree" rev-parse --path-format=absolute --git-common-dir) || return 1
      [[ $(cd -P -- "$common" && pwd -P) == "$common" ]] || return 1
      if [[ $role == tests ]]; then
        admin=$(git -C "$tree" rev-parse --absolute-git-dir) || return 1
        [[ ${admin%/*} == "$common/worktrees" && $(cd -P -- "$admin" && pwd -P) == "$admin" &&
           -f "$admin/gitdir" && ! -L "$admin/gitdir" &&
           $(cat "$admin/gitdir") == "$tree/.git" ]] || return 1
        git --git-dir="$common" worktree remove --force -- "$tree" >/dev/null 2>&1
        return
      fi
      case "$common" in "$storage"/clones/*/.git) ;; *) return 1;; esac
      git --git-dir="$common" worktree remove --force --force -- "$tree" 2>/dev/null && return 0
      rm -rf -- "$tree" && git --git-dir="$common" worktree prune
    }

    if [[ $role == tests ]]; then
      for run in "$root"/tests/*; do
        [[ ${run##*/} =~ ^[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}$ ]] || continue
        for tree in "$run"/*; do
          if reclaim "$root" "$tree"; then
            rmdir -- "$run" 2>/dev/null
          fi
        done
      done
    else
      for storage in "$legacy" "$root"; do
        for tree in "$storage"/worktrees/{build,plan}/*/* "$storage"/worktrees/{plan,autofix,chat}/*; do
          if reclaim "$storage" "$tree"; then
            rmdir -- "${tree%/*}" 2>/dev/null
          fi
        done
      done
    fi

    free=$(free_kib) || exit 1
    if (( free >= minimum_free )); then echo ready; else echo "low $free"; fi
    """#
}
