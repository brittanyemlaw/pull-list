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

    static func ensureDiskSpace(in codespace: String) throws {
        let script = "set -- \(root) \(minimumFreeKiB)\n" + diskSpaceScript
        let fields = ssh(codespace, script, timeout: 600).map {
            String(decoding: $0, as: UTF8.self).split(whereSeparator: \.isWhitespace)
        }
        if fields == ["ready"] { return }
        guard let fields, fields.count == 2, ["low", "busy"].contains(fields[0]),
              let free = Int(fields[1]), free >= 0 else {
            throw CLIRunner.Failure(message: "Couldn't check free disk space in \(codespace). Verify SSH in Settings > Codespaces.")
        }
        let detail = fields[0] == "busy"
            ? "Cleanup was skipped because another agent may still be running. Retry after it finishes or free space manually."
            : "Pull List couldn't reclaim enough space from unused worktrees. Free space or use another Codespace."
        throw CLIRunner.Failure(message: "\(codespace) has only \(free / 1024) MiB free in /workspaces (needs \(minimumFreeGiB) GiB). \(detail)")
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

    static let diskSpaceScript = diskMeasurement + "\n" + #"""
    export GIT_OPTIONAL_LOCKS=0 GIT_NO_LAZY_FETCH=1
    shopt -s nullglob
    legacy="${root%/*}/pull-list"
    minimum_free=$2

    free=$(free_kib) || exit 1
    if (( free >= minimum_free )); then echo ready; exit 0; fi

    for marker in "$root"/runs/*.pid "$legacy"/runs/*.pid; do
      [[ -e "$marker" ]] || continue
      [[ -f "${marker%.pid}.exit" ]] && continue
      if ! read -r pid < "$marker" || [[ ! $pid =~ ^[1-9][0-9]*$ ]] || kill -0 "$pid" 2>/dev/null; then
        echo "busy $free"
        exit 0
      fi
    done

    reclaim() {
      local storage=$1 tree=$2 group=$3 scope=$4 common head history ref commit status
      local managed='-[0-9]+-[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}$'
      case "$group" in
        build) [[ $scope =~ ^pull-list-.+-[0-9]+$ ]] || return 1 ;;
        *) [[ $storage == "$legacy" || $scope =~ $managed ]] || return 1 ;;
      esac
      [[ -f "$tree/.git" && ! -L "$tree/.git" ]] || return 1
      [[ $(cd -P -- "$tree" && pwd -P) == "$tree" ]] || return 1
      [[ -n $(find "$tree/.git" -mmin +59 -print) ]] || return 1
      [[ $(git -C "$tree" rev-parse --show-toplevel) == "$tree" ]] || return 1
      common=$(git -C "$tree" rev-parse --path-format=absolute --git-common-dir) || return 1
      case "$common" in "$storage"/clones/*/.git) ;; *) return 1;; esac
      [[ $(cd -P -- "$common" && pwd -P) == "$common" ]] || return 1
      head=$(git -C "$tree" rev-parse --verify HEAD) || return 1
      history=$(git -C "$tree" reflog show --format=%H HEAD) || return 1
      # Removing a worktree also removes its HEAD reflog.
      if [[ $group == build ]]; then
        ref=$(git -C "$tree" symbolic-ref -q HEAD) || return 1
        [[ $ref == refs/heads/pull-list/* ]] || return 1
        for commit in $history; do
          [[ $commit == "$head" ]] || git -C "$tree" merge-base --is-ancestor "$commit" "$head" || return 1
        done
      else
        git -C "$tree" symbolic-ref -q HEAD >/dev/null
        [[ $? -eq 1 && $history == "$head" ]] || return 1
        ref=$(git -C "$tree" for-each-ref --count=1 --contains="$head" --format='%(refname)' refs/remotes/origin/) || return 1
        [[ -n $ref ]] || return 1
      fi
      status=$(git -C "$tree" -c core.fsmonitor=false status --porcelain --untracked-files=normal --ignored=matching) || return 1
      [[ -z $status ]] || return 1
      git --git-dir="$common" -c core.fsmonitor=false worktree remove -- "$tree"
    }

    for storage in "$legacy" "$root"; do
      for tree in "$storage"/worktrees/build/*/* "$storage"/worktrees/plan/*/* \
                  "$storage"/worktrees/plan/* "$storage"/worktrees/autofix/*; do
        relative=${tree#"$storage"/worktrees/}
        group=${relative%%/*}
        scope=${relative#*/}
        scope=${scope%%/*}
        if reclaim "$storage" "$tree" "$group" "$scope"; then
          free=$(free_kib) || exit 1
          if (( free >= minimum_free )); then echo ready; exit 0; fi
        fi
      done
    done
    echo "low $free"
    """#
}
