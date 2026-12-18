# Pull List

Pull List is an Electron app for Windows, Linux, and macOS. It brings together open GitHub.com pull requests you authored, pull requests assigned to you, and your assigned issues across repositories and organizations.

Each row shows **what needs attention next**. If a required check fails while you're waiting for review, the row offers a rerun. Once CI passes, the review can take its place. You can use the board on its own or let Copilot handle selected steps.

[Get started](#get-started) · [Read the board](#read-the-board) · [Workflow](#workflow) · [Agents](#agents) · [Codespaces](#codespaces) · [Check lanes](#check-lanes) · [Transfer settings](#transfer-settings) · [Web access](#web-access)

## Get started

To build from source, install Node.js 24, Git, and [Swift 6.3](https://www.swift.org/install/) for your OS. On Windows, follow Swift's Visual Studio prerequisites and use a new terminal after installation. On macOS, use macOS 14 or later. From the repository root:

```sh
npm ci
npm start
```

Choose **Sign in with GitHub**, open GitHub in your browser, and enter the code the app copied to your clipboard. If your organization hasn't approved the app, you can use a personal access token instead. Classic tokens need `repo` and `read:org`. Electron encrypts your sign-in using the system credential store. Linux needs a supported, unlocked Secret Service or KWallet keyring; Pull List won't use plaintext storage.

**Coming from the SwiftUI app?** Export your settings in the old app, then import them in Electron. Your previous installation and its local data stay separate. Sign in again and re-pair devices. Quit the old app before enabling Auto in the new one so both copies don't act on the same work.

The board works without Copilot, Codespaces, the GitHub CLI, or local clones of the repositories you follow.

## Read the board

Click a title to open it on GitHub. Right-click a row for actions specific to that PR or issue.

The **main pill** shows the current step. A smaller pill can show work running alongside it, such as `testing` while a PR is waiting for review. [Check lanes](#check-lanes) appear separately when there's room.

An accent bar marks rows that need you. The badge beside the PR number shows conflicts, readiness, or merge queue status.

| When you see | What to do |
| --- | --- |
| `failing` with a retry arrow | Rerun failed jobs or request a fresh check. If GitHub isn't ready, Pull List queues the rerun for up to 30 minutes. |
| `failing` with a play button | Start an agent to investigate a failure that can't be rerun or has already been retried. |
| `approve workflows` | Review the pending workflow runs. This always requires a person. |
| `draft` | Open the PR on GitHub and decide whether to mark it ready. |
| `review required` | After asking someone for review, click to record that locally. This doesn't send a review request. New feedback clears the marker. |
| `ready to ship` | Open the PR for a final check. Pull List doesn't merge it. |

Pull List checks branch protection and repository rules to identify required CI. If it can't identify required checks, it counts all checks except those in [check lanes](#check-lanes). `passing all required` means an optional check failed. When a repo doesn't require reviews or CI, Pull List looks for a clean merge state from GitHub before showing the PR as ready.

### Organize your work

- **Find a row.** Press `Ctrl+F` and enter a title, `#42`, or `owner/repo#42`. Search reveals matches inside collapsed groups. Press `Esc` to clear it. Use `⌘` instead of `Ctrl` on macOS.
- **Expand an issue.** See linked PRs already on the board and open sub-issues assigned to you or unassigned. Collapsing a group doesn't pause automation.
- **Set your own order.** Add emoji, set priorities, or drag rows to switch to manual sorting. You can also sort by priority, repository, or last update.
- **Quiet a row.** The hammer marks it as yours until the next push. **Working Elsewhere** stays on across pushes. **Blocked** also moves the row down in priority. Blocked and Working Elsewhere rows are dimmed and skipped by Auto.

The board refreshes every minute unless GitHub's rate limit is low. Press `Ctrl+R` to refresh manually. Each refresh searches for up to 30 authored PRs, 15 assigned PRs, and 30 assigned issues, excluding archived repositories.

## Workflow

Open **Settings › Workflow** (`Ctrl+,`) to choose which steps belong on your board. Click **Save changes** to apply edits. Auto and web access change immediately. On a new installation, Auto and the optional workflows are off, and no issue types are hidden.

| Setting | Effect |
| --- | --- |
| Request Copilot reviews | Offer to request a missing or stale review. Existing reviews and findings still count when this is off. |
| Group Codespace tests by emoji | Test PRs together when they share an emoji, repository owner, and test pool. Each PR gets its own result. |
| Batch issues for rollout | A merged PR linked to or referencing an open issue replaces its planning step with `merged`. Mark the issue batched here or from its menu. This is a local marker, not a deployment. |
| Hidden issue types | Enter comma-separated names to hide those issue rows on the next refresh. Eligible children still appear. |

### What Auto can do

**Auto can make changes on GitHub.** Turn it on from the header or Workflow settings to run eligible steps without clicking each one. It can rerun checks, request Copilot reviews if enabled, run configured Codespace tests, and start agents that can push fixes or post replies.

Auto stops after three consecutive automatic autofix runs on a PR and highlights it for you. It doesn't approve workflow runs, mark PRs ready, merge them, or approve issue plans. Turning Auto off stops new automatic actions, not jobs already running.

## Agents

### Work through a pull request

On a draft PR, **Autofix** can address review comments, CI failures, merge conflicts, and test findings. The default prompt asks it to make small, clear fixes and propose riskier changes. Open the results to accept or reject proposals, answer questions, or ask for a simpler explanation. **Next Round** sends your decisions back to the agent.

Once a PR is ready for review, **Fixhelp** proposes changes first. The next round applies only what you accepted. **Ask Autofix…** is different: your explicit request authorizes a fix even on a ready PR. Use **Autofix Notes…** for instructions that should apply every round on that PR.

Pull List can update the PR description and resolve completed bot-started threads on your behalf. It leaves human-started threads open. You can review description changes and undo them from the results.

For a question rather than a fix, choose **Ask Copilot…**. On fork PRs, chat uses a verified read-only checkout of the PR head. Autofix and Codespace tests are unavailable on forks.

### Go from issue to draft PR

1. Click **Plan** on an issue. Read **Summary** for the proposed approach and **Plan** for the detailed steps. Answer questions and use **Next Round** to revise the plan.
2. Choose **Approve Plan** when the plan is complete. Revising, retrying, or reverting a plan clears approval.
3. Click **Build** for an implementation or **Draft ADR** for an architecture decision record. Both ask the agent to open a draft PR. A plan can also recommend **Neither** if there's nothing to build.

Right-click the issue to switch paths or disable builds without losing the plan.

### Choose where agents run

In **Settings › Agents**, select an agent to choose its environment, model, and prompt. The available environments depend on the task.

| Environment | How it works |
| --- | --- |
| Cloud agent | Runs against the item's repository using GitHub's Copilot cloud agent. Requires access to cloud agent tasks. |
| Copilot app | Opens a local project for planning, builds, or ADRs. Requires a Copilot app that handles `ghapp://` links. The app chooses the model. |
| This computer | Runs Copilot CLI in local Git worktrees using your access. Install Git, [GitHub CLI](https://cli.github.com/) and Copilot CLI on `PATH` and sign in first. On Windows use native executables, not `.cmd` wrappers. |
| Codespace | Runs Copilot CLI in a reserved Codespace using that Codespace's access. If it can read but can't push to the primary repo, a write task can fall back to your computer. |

For Plan, Build, and Draft ADR outside the cloud, you can add extra repositories. A repository override replaces the owner's list, and an owner override replaces the default. Leave an override empty to include no extras. For example, put `team/api` and `team/docs` on the `team` owner so personal projects don't pick them up.

**Settings › General** controls the default model, local clones folder, and instructions sent before every agent prompt. **Clear** leaves general instructions blank. **Restore Default** brings back the built-in guidance. Updates preserve saved custom prompts.

## Codespaces

New installations have no pools. A pool tells Pull List **which work it covers** and **which Codespaces it can use**. These can be different repositories. For example, PRs across `team` can use Codespaces created from `team/dev`.

1. Open **Settings › Codespaces › Add Pool…**.
2. Set **Applies to** to `owner/repo`, `owner`, or `*` for all repositories. The most specific enabled match wins for each role.
3. Choose a source repository or enter individual Codespace names, not display names.
4. Select **Test pull requests**, **Run agents**, or both. For agents, choose **Automatic** to reserve a Codespace or **Dedicated** to name one.
5. Click **Verify** to check access and tools on running Codespaces without starting stopped ones. Save the pool and choose the Codespace environment for any agents you want to run there.

**Agents always have a reserved Codespace.** Tests can't use it, even through another pool. You need at least two Codespaces to run both roles. A tests-only pool doesn't reserve one. Enabled pools allow background discovery and read-only checks of Pull List's test worktrees. Jobs can start stopped Codespaces and incur charges.

The **Codespace test** agent runs on your computer and connects over SSH. Its default prompt compares the PR's base and head in isolated worktrees. It asks for evidence appropriate to the change, such as CLI output, API responses, or before-and-after screenshots. For visual changes it can update the PR's screenshots section. Right-click a PR to see results, retry, skip the test, or turn testing off for that repository.

**Upgrading from a version without pools?** If past test assignments or an agent reservation identify one source repository, Pull List creates an editable pool covering all repositories. You can narrow its scope or delete it. Pull List won't recreate a deleted pool.

## Check lanes

A check lane takes matching checks out of the main CI result. For example, you can show a deployment approval separately from build and test failures.

To share your setup, choose **Settings › Workflow › Export Check Lanes…** and save `check-lanes.json`. The export includes hidden lanes and rules from enabled plugins, with your local overrides applied. Review the file for internal links before sharing it. Recipients can import the rules without installing your plugins.

If you don't have any lanes yet, Export is disabled. You can start by saving a JSON file like this:

```json
[
  {
    "id": "deploy",
    "label": "Deploy",
    "match": "deploy-approval",
    "link": "https://example.com/{owner}/{repo}/approvals/{number}",
    "passingTint": "teal"
  }
]
```

Choose **Settings › Workflow › Import Check Lanes…** and review the preview before importing. Each `id` must be unique in the file. Importing an existing ID replaces that lane or overrides a plugin lane, leaving unrelated lanes alone.

Only `id`, `label`, and `match` are required. Matching is a case-insensitive substring of the check name. `link` is a fallback when the check has no URL. Set `"hidden": true` to exclude a check without showing a separate pill.

**Lanes apply across repositories.** They can change when Pull List shows `ready to ship`, but they don't change GitHub's merge rules.

## Transfer settings

Choose **Settings › General › Export Settings…** to save `pull-list-settings.json`. It includes your prompts, models, agent environments, clone path, repository overrides, workflow preferences, Codespace pools, repository test exclusions, active check lanes, disabled plugins, sort order, and screenshot redaction preference.

On the receiving computer, choose **Import settings…**, review the file, then click **Replace settings**. This replaces the settings above rather than merging them. Empty lists clear previous entries. Export your current setup first if you want a backup. Check that the local clones path makes sense on the new OS.

**Auto and web access are never exported. Import turns both off.** Re-enable them in Workflow and Web if needed. Your local port, paired devices, sign-in, per-item notes, chats, and run history stay on the computer.

Settings files are plain text. Review prompts, internal links, repository names, and paths before sharing. Only import files you trust: enabled pools allow background Codespace checks, and prompts guide future agent actions. To share just the CI rules, use [Export Check Lanes](#check-lanes) instead.

## Web access

To use the board on another device, leave Pull List running on your computer. In **Settings › Web**, enable local network access and open one of the listed HTTPS addresses on the device. The default port is `8443`.

The certificate is self-signed. Compare its SHA-256 fingerprint with the one in Settings before proceeding. Click **Pair a device** on the desktop and enter the six-digit code in the browser. The code expires after five minutes or five attempts. Use **Revoke** in Settings to remove a device.

Paired devices can take actions, including approving proposals and retrying jobs. They can't change desktop settings, approve workflow runs directly, send free text to agents that run locally or could fall back to this computer, or turn on Auto when an agent could run locally.

## Local data and privacy

The board cache, annotations, imported `lanes.json`, chats, agent results, logs, and worktrees live in `Pull List Desktop/data` under `%APPDATA%` on Windows, `$XDG_CONFIG_HOME` (usually `~/.config`) on Linux, or `~/Library/Application Support` on macOS. Swift preferences use a separate suite per profile. These files can contain private repository details. To share check lanes, send only the JSON file, not the whole folder.

Local clones default to `~/workspace/<owner>/<repo>`. Pull List reuses an existing `~/workspace/<repo>` clone when its origin matches. Codespace agent checkouts live under `/workspaces/.pull-list`.

Use **Settings › General › Redact the board for screenshots** (`Ctrl+Shift+H` on the board) to hide repository names, numbers, and titles. Check the rest of the window before sharing.

## Development

| Command | Purpose |
| --- | --- |
| `npm start` | Build Swift and launch Electron. |
| `npm run preview` | Use a separate `Pull List Preview` profile, starting with Auto and web access off. |
| `npm run package` | Build the current OS and architecture into `dist/`. Distribute the whole output directory or Mac app, not just the executable. |
| `npm test` | Run Swift Testing and Node HTTPS tests. |
| `npm run build` then `npm run smoke` | Exercise the Electron renderer and backend with a temporary profile. |
| `swift Icon/draw-icon.swift Icon/icon-1024.png` | Regenerate the source icon on macOS only. |

Electron serves the desktop UI on a private application scheme and starts a bundled Swift executable over standard input and output. It doesn't open a listening port unless web access is enabled. Build on each target OS: Linux packages statically link Swift, Windows packages include the Swift runtime DLLs, and macOS supplies its system runtime. Packaging doesn't sign for distribution or notarize the app.

### Plugins

Plugins are Swift packages compiled into the backend. Copy [plugins.example.txt](plugins.example.txt) to `plugins.txt`, add one `<module> <location>` per line, and rebuild with `npm start` or `npm run package`. A location can be a local package path or a Git URL whose `main` branch will be used. Toggle installed plugins in **Settings › Plugins**.

Each package depends on `PullListCore` and exports `@MainActor public func pullListPlugins() -> [any PullListPlugin]`. See [PullListPlugin](Sources/PullListCore/Plugins.swift) for hooks to add lanes, mark work in progress or flag rows for attention. SwiftUI views don't render in Electron. Plugins must support the target platform and use stderr for diagnostics; stdout is reserved for the desktop connection.

Emoji search uses English CLDR annotations © Unicode, Inc., under the [Unicode License v3](https://www.unicode.org/license.txt). The app also uses [Octicons](https://github.com/primer/octicons) under the MIT license.
