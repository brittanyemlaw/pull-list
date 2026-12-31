# Pull List usage guide

Pull List is a macOS app for keeping track of your work on GitHub.com. It brings together open pull requests you authored, pull requests assigned to you, and your assigned issues across repositories and organizations.

Each row shows **what needs attention next**. If a required check fails while you're waiting for review, the row offers a rerun. Once CI passes, the review can take its place. You can use the board on its own or let Copilot handle selected steps.

[Get started](#get-started) · [Read the board](#read-the-board) · [Workflow](#workflow) · [Agents](#agents) · [Codespaces](#codespaces) · [Check lanes](#check-lanes) · [Transfer settings](#transfer-settings) · [Web access](#web-access) · [Local data and privacy](#local-data-and-privacy) · [Development](#development) · [Plugins](#plugins)

## Get started

Pull List requires macOS 14 or later. On Apple silicon, you can [download a release](#macos-releases). Check the release notes for signing and update support.

To build from source, install Swift 6 from Xcode or the Command Line Tools. Quit any running copy of Pull List, then run these commands from the repository root:

```sh
./make-app.sh --install
open "$HOME/Applications/Pull List.app"
```

Choose **Sign in with GitHub**, open GitHub in your browser, and enter the code the app copied to your clipboard. If your organization hasn't approved the app, you can use a personal access token instead. Classic tokens need `repo` and `read:org`. Pull List stores your sign-in in the macOS Keychain.

The board works without Copilot, Codespaces, the GitHub CLI, or local clones of the repositories you follow.

## Read the board

Use the filter beside Sort on the Mac or **Repos** on the web to choose which repositories you see. Click **+** beside the tabs to copy your current selection into a named tab. The Mac saves tabs and shares changes with paired browsers on reload or within two minutes. Each window or browser chooses its own tab.

**Board** always includes new repositories. Custom tabs can turn **Include new repositories** on or off when you create them or later in the filter menu. This doesn’t change choices for repositories you’ve seen before, even if they leave the board and come back. **Show All** reveals all known repositories in this tab without changing that setting.

Use the same menu to rename or remove a custom tab. Removing a tab doesn’t remove work. Signing out clears custom tabs and resets Board.

**Hiding a repository doesn’t pause Auto.** Pull List still refreshes hidden work and runs eligible steps.

Number badges are lightly tinted blue for issues and purple for PRs. Click a title to open it on GitHub. Right-click a row for actions specific to that PR or issue.

Click **+** beside search in the Mac toolbar to create an issue in any GitHub.com repository where you can file issues. Start typing `owner/repo` for autocomplete or open the repository field's dropdown. It lists up to ten repositories with the most PRs, issues, and sub-issues on your board, even when you filter it. Ties are alphabetical.

You can edit the repository after picking it. Enter a title and an optional description. **Assign to me** is checked by default. The popup links to the new issue even if GitHub doesn't allow self-assignment.

The **main pill** shows the current step. A smaller pill can show work running alongside it, such as `testing` while a PR is waiting for review. [Check lanes](#check-lanes) appear separately when there's room.

An accent bar marks rows that need you. The badge beside the PR number shows conflicts, readiness, or merge queue status.

**Settings › General › Board color scheme** defaults to **Interaction Based**, including after an update. Choose **Classic** for the original colors. Changes show up immediately on the Mac and on paired browsers at their next refresh. The labels, actions and custom check lane colors stay the same.

| Interaction Based | Examples |
| --- | --- |
| Yellow — quick decision | Fixhelp or Autofix results, plan questions or approval |
| Magenta — more work | Drafts, requested changes, plans that need work, issue rewrites after approval |
| Green — ready to move on | Approved plans and PRs, Build or ADR, merged issues ready to batch |
| Blue — waiting | Pending checks, queued agents and reruns, requested reviews, batched rollouts |
| Dark purple — running | Planning, building, testing or answering a question |
| Orange — check a possible problem | Copilot findings to Autofix, test blocked |
| Pink — routine follow-up | Re-request a stale Copilot review, including one with resolved comments |
| Teal — optional next step | Start Fixhelp from the comment count, read an answer or request review |
| Gray — unavailable | Blocked or working elsewhere |
| Red — failure | Failed checks, tests or agents |

| When you see | What to do |
| --- | --- |
| `failing` with a retry arrow | Rerun failed jobs or request a fresh check. If GitHub isn't ready, Pull List queues the rerun for up to 30 minutes. |
| `failing` with a play button | Start an agent to investigate a failure that can't be rerun or has already been retried. |
| `approve workflows` | Review the pending workflow runs. This always requires a person. |
| `draft` | Open the PR on GitHub and decide whether to mark it ready. |
| `review required` | After asking someone for review, click to record that locally. This doesn't send a review request. New feedback clears the marker. |
| `ready to ship` | Open the title on GitHub for a final check. If Pull List can confirm you have permission and the PR is eligible, the badge becomes **Merge**. |

**Merge** asks you to confirm the PR and target branch. Choose **Add to merge queue** if the branch uses a queue. Otherwise, **Merge now** shows your GitHub merge method or lets you choose if that method isn't allowed. Pull List rechecks the PR before submitting. If it changed, check the refreshed board and confirm again. A failed queue request never falls back to a direct merge.

Pull List checks branch protection and repository rules to identify required CI. If it can't identify required checks, it counts all checks except those in [check lanes](#check-lanes). `passing all required` means an optional check failed. When a repo doesn't require reviews or CI, Pull List looks for a clean merge state from GitHub before showing the PR as ready.

**Base CI** means the failing job tested only the base revision. **Unrelated CI** includes failures reproduced on the base and infrastructure problems. The board shows whether the checks are required, advisory or have unknown requirements. Auto stops retrying those failures but can still address other checks and review feedback. Required or unverified checks keep a waiting step. Attribution never turns a red check green or enables merging. **Investigate CI** means the agent couldn't establish the cause and needs another look.

Open the agent results for the evidence. Pull List remembers it until the base, head or individual check run changes. PRs sharing the exact same execution can reuse the diagnosis. For different jobs, agents verify each failure before the board groups matching diagnostics in the same repository, target branch and check. **Start Over** clears the PR's findings and runs a fresh investigation.

### Organize your work

- **Find a row.** Press `⌘F` and enter a title, `#42`, or `owner/repo#42`. Search reveals matches inside collapsed groups. Press `Esc` to clear it.
- **Expand an issue.** See linked PRs already on the board and open sub-issues assigned to you or unassigned. Pull List checks the first 30 sub-issues and the last 40 links and cross-references per issue. Once a PR opens, follow its progress on the PR row instead of a `PR opened` pill. Collapsing a group doesn't pause automation.
- **Set your own order.** Add emoji, set priorities, or drag rows to switch to manual sorting. You can also sort by priority, repository, or last update.
- **Quiet a row.** The hammer marks it as yours until the next push. **Working Elsewhere** stays on across pushes. **Blocked** also moves the row down in priority. Blocked and Working Elsewhere rows are dimmed and skipped by Auto.

The board refreshes every two minutes unless GitHub's rate limit is low. Press `⌘R` to refresh manually. Pull List loads all open PRs you authored or are assigned to and all open issues assigned to you, excluding archived repositories. It loads PRs five at a time to avoid GitHub timeouts and issues 30 at a time. GitHub returns at most 1,000 results per search. Pull List warns if that leaves anything out. If a page fails, the board keeps its last successful refresh.

## Workflow

Open **Settings › Workflow** (`⌘,`) to choose which steps belong on your board. On a new installation, Auto and the optional workflows are off, and no issue types are hidden.

| Setting | Effect |
| --- | --- |
| Copilot Focus | Ask Copilot to highlight one useful next item in orange, independently of Auto and review requests. |
| Request Copilot reviews | Offer to request a missing or stale review. Existing reviews and findings still count when this is off. |
| Group Codespace tests by emoji | Test PRs together when they share an emoji, repository owner, and test group. Each PR gets its own result. |
| Batch issues for rollout | A merged PR linked to or referencing an open issue replaces its planning step with `merged`. Mark the issue batched here or from its menu. This is a local marker, not a deployment. |
| Hidden issue types | Enter comma-separated names to hide those issue rows on the next refresh. Eligible children still appear. |

### Copilot Focus

Focus is off by default. It requires Copilot CLI 1.0.115 or newer on the Mac or Codespace running it. It can suggest an unhighlighted item, like an issue you could start planning, or pick nothing. Look for the orange highlight on Mac and web, or an orange dot on a collapsed group. Other highlights keep their usual color. The choice stays in memory and never changes the order of the board.

In **Settings › Agents › Focus**, set the scope to `*` (all repositories, the default), `owner`, or `owner/repo` and click **Apply**. Focus runs on this Mac by default. Codespace is available only if an enabled agent group covers the whole scope. The most specific match wins. Without a match, Focus uses this Mac. **A run can start a stopped Codespace and incur charges.** Runs also count toward Copilot usage.

After the first successful refresh, Focus sends Copilot the general and Focus prompts plus in-scope titles, item keys, priorities, dates, relationships, attention and workflow steps. It doesn't send bodies, discussions, notes or transcripts. It runs without tools or a checkout and takes no action on GitHub. Focus skips repositories you hide on the board. Search and collapsed groups don't limit what it sees.

Focus asks again when those details or its settings change, including local changes between refreshes. An unchanged refresh doesn't cost another request. If a run fails, use **Retry Focus** on the Mac after fixing the problem. Settings exports include the Focus toggle and scope; older files leave it off.

### Rollout

Turn on **Batch issues for rollout** to show **Rollout** on the Mac and paired web app. Click `merged` or choose **Batch for Rollout** from the issue menu. If there's one active batch, the issue goes straight in. Otherwise, create your first batch or pick one. A merge alone never adds an issue.

Pull List checks Build PRs and explicit GitHub links for a merge. For mentions and older links with no known source, choose **Confirm link** only if the PR belongs to that issue. This confirms the link, not the merge. Use **Add PR** with a GitHub PR URL for work outside the board, including a teammate's PR without an issue. **Remove PR** removes only that direct link.

Only verified merges count. Choose **Retry** after a failed check, or refresh to check pending PRs again. Pull List remembers verified merges even when they disappear from the board or issue timeline.

Build, Autofix and Fixhelp report flags per PR. To supply or correct a list on Mac or paired web, enter comma-separated names and choose **Save flags**. Save a blank field for **No flags needed**. Until you save or an agent reports, the list is unknown. Your edits take precedence over later agent reports. There's no live flag check.

Enter a percentage from 0 to 100 next to a flag and choose **Save**. Shared flags have one entry for the batch. Flags can move at different speeds. If you roll back, save the lower value. **Not reported** is different from 0%.

Choose **Confirm full rollout** when you're done. You can confirm even if the last reported percentages are missing or below 100%. Saving 100% doesn't confirm anything. Confirmation records the time on the Mac, not a health check. Changing the batch membership, linked PRs, flag reports or percentages clears it.

**Also in** lists other active batches using the same flag. Each batch keeps its own percentages and confirmation time, even after a rename.

Use **Rollout** to create, rename or close batches and move or remove issues. An issue can be in only one active batch. Closing a batch frees its issues for another batch and keeps the old membership on the Mac. There's no history view yet. Nothing here changes flags or closes GitHub issues.

Batches are local to your GitHub account. Your previous checklist becomes **Default**. Board tabs, filters and search limits don't affect batches. Pull List checks missing issues separately and keeps the last known details with a warning if it can't verify them. A confirmed GitHub closure removes the issue from its active batch. Removing an issue doesn't delete PR reports. Turning off the workflow hides Rollout without clearing it.

**Start Watch** on Mac or paired web checks a batch now and every ten minutes for two hours. **Extend** adds two hours. **Restart** starts a fresh window. Stop only affects that batch. Pull List must be running and the Mac awake. Missed checks aren’t replayed.

Choose the runner, model and instructions under **Agents > Watch** on the Mac. A Codespace may start and incur charges. If the merged PRs don’t share an agent group, Watch uses the Mac. Both runners allow only specific read tools. Watch verifies linked PRs, reports what it checked and links to evidence. A failed check or missing evidence isn’t a production failure. Watch never confirms a rollout or approves cleanup.

### What Auto can do

**Auto can make changes on GitHub.** Turn it on from the header or Workflow settings to run eligible steps without clicking each one. It can rerun checks, request Copilot reviews if enabled, run configured Codespace tests, and start agents that can push fixes or post replies.

Auto stops after three consecutive automatic autofix runs on a PR and highlights it for you. It doesn't approve workflow runs, mark PRs ready, merge them, or approve issue plans. Turning Auto off stops new automatic actions, not jobs already running.

## Agents

### Work through a pull request

On a draft PR, **Autofix** can address review comments, CI failures, merge conflicts, and test findings. The default prompt asks it to make small, clear fixes and propose riskier changes. Open the results to accept or reject proposals, answer questions, or ask for a simpler explanation. **Next Round** sends your decisions back to the agent.

Once a PR is ready for review, **Fixhelp** proposes changes first. The next round applies only what you accepted. **Ask Autofix…** is different: your explicit request authorizes a fix even on a ready PR. Use **Autofix Notes…** for instructions that should apply every round on that PR.

**Autofix: blocked** or **Fixhelp: blocked** means the agent is waiting on something external, like another PR merging. Click the gray pill to see why. If you also have decisions to make, **for you** appears first. Auto waits until a push, a change in failing checks, new feedback, or you clear or replace the result. A commit the agent reports pushing in the blocked round doesn't count as a new push. Pull List doesn't poll the other PR. If the dependency clears without a visible change here, tell the agent what changed and click **Next Round**, or choose **Start Over** for a fresh run.

This doesn't set **Blocked** priority, which parks the whole PR. **Test blocked** means the Codespace tester couldn't finish its run.

Each Autofix and Fixhelp round uses review thread status from the latest board refresh. The agent is instructed to skip resolved threads and reconsider reopened ones, even if you accepted a proposal in an earlier round. Long discussions may be truncated. If you just resolved or reopened a thread on GitHub, refresh the board before starting the next round.

Pull List can update the PR description and resolve completed bot-started threads on your behalf. It leaves human-started threads open. You can review description changes and undo them from the results.

For a question rather than a fix, choose **Ask Copilot…**. On fork PRs, chat uses a verified read-only checkout of the PR head. Autofix and Codespace tests are unavailable on forks.

### Go from issue to draft PR

1. Click **Plan** on an issue. Read **Summary** for the proposed approach and **Plan** for the detailed steps. Answer questions and use **Next Round** to revise the plan.
2. Choose **Approve Plan** when the plan is complete. Revising, retrying, or reverting a plan clears approval.
3. Click **Build** for an implementation or **Draft ADR** for an architecture decision record. Both ask the agent to open a draft PR. A plan can also recommend **Neither** if there's nothing to build.

Right-click the issue to switch paths or disable builds without losing the plan.

### Choose where agents run

In **Settings › Agents**, select an agent to choose its environment, model, and prompt. On a new install, Plan, Build, Draft ADR, Autofix and Fixhelp default to the cloud agent. Ask Copilot, Focus and Codespace test default to this Mac.

| Environment | How it works |
| --- | --- |
| Cloud agent | Runs Plan, Build, Draft ADR, Autofix or Fixhelp against the item's repository. Requires access to GitHub's Copilot cloud agent tasks. |
| Copilot app | Opens a local project for planning, builds, or ADRs. The app chooses the model. |
| This Mac | Supports every agent. Install and sign in to [GitHub CLI](https://cli.github.com/) and Copilot CLI first. Repository work runs in local Git worktrees. |
| Codespace | Runs Copilot CLI in a reserved Codespace using that Codespace's access. If it can read but can't push to the primary repo, a write task can fall back to your Mac. The Codespace test agent runs on the Mac and connects over SSH instead. |

For Plan, Build, and Draft ADR outside the cloud, you can add extra repositories. A repository override replaces the owner's list, and an owner override replaces the default. Leave an override empty to include no extras. For example, put `team/api` and `team/docs` on the `team` owner so personal projects don't pick them up.

**Settings › General** controls the default model, local clones folder, and instructions sent before every agent prompt. **Clear** leaves general instructions blank. **Restore Default** brings back the built-in guidance. Updates preserve saved custom prompts.

Pull List appends the CI reporting rules to custom Autofix and Fixhelp prompts. Remove any custom instruction to fix every red check or mark every external CI failure as blocked. Use **Restore Default** in each agent's prompt editor only if you want to discard its customizations.

## Codespaces

New installations have no groups. A group tells Pull List **which work it covers** and **which Codespaces it can use**. These can be different repositories. For example, PRs across `team` can use Codespaces created from `team/dev`.

1. Open **Settings › Codespaces › Add Group…**.
2. Set **Applies to** to `owner/repo`, `owner`, or `*` for all repositories. The most specific enabled match wins for each role.
3. Choose a source repository or enter individual Codespace names, not display names.
4. Select **Test pull requests**, **Run agents**, or both. For agents, choose **Automatic** to reserve a Codespace or **Dedicated** to name one.
5. Click **Verify** to check access and tools on running Codespaces without starting stopped ones. Save the group and choose the Codespace environment for any agents you want to run there.

**Agents always have a reserved Codespace.** Tests can't use it, even through another group. You need at least two Codespaces to run both roles. A tests-only group doesn't reserve one. Enabled groups allow background discovery and read-only checks of Pull List's test worktrees. Jobs can start stopped Codespaces and incur charges.

If an agent is set to use a Codespace but no enabled group covers that repository for agents, it runs using Copilot CLI on this Mac instead. Existing conversations stay where they started.

**The five running slots belong to the GitHub account, not to each group.** Pull List counts Codespaces outside its groups too, but never stops them. If a job needs a slot, Pull List can stop the least recently used running Codespace in any enabled group that isn't in use by Pull List, including one you started manually. It does not detect work in other apps. It waits for the slot before starting the job's own Codespace, and never deletes anything. If all slots are occupied and none can be freed, tests wait in the queue and agents report why they couldn't start.

The Mac toolbar shows the lowest reported free space on `/workspaces` across agent reservations. It turns orange below 10 GiB. Hover for each Codespace's reading or status. Background group refreshes (at most every five minutes) and **Settings › Codespaces › Refresh** check running reservations over SSH. These checks don't start stopped Codespaces or remove worktrees.

Before launching an agent or test, Pull List checks for 10 GiB of free space in the Codespace's `/workspaces` volume. If space is low, it removes worktrees that no process is using and that are at least 10 minutes old, including local changes and ignored files. Agent launches clean up plan, autofix, build and chat worktrees in current and legacy storage. Test launches clean up only unlocked, registered Git worktrees inside Pull List's test-run folders. Other checkouts, shared caches and tool installations are left alone. Branches stay in their clones, and a resumed chat checks out its worktree again.

If a tester's disk check returns no usable result, Pull List waits five seconds and checks free space again without repeating cleanup. If space is still low or can't be verified, queued tests skip that Codespace and wait for another tester in the same group. A stack stays together. If no eligible tester passes the check, the test is blocked. A new test or manual retry checks space again. Agents stay on their reserved Codespace and report the failure. If the test folders are empty, check `docker system df` for unused images sharing the disk. Pull List doesn't delete Docker images, containers or volumes.

Tests prefer a Codespace that isn't shutting down. They may wait up to 15 minutes for a better match, such as a busy Codespace that already has the branch, even if another is free. If the selected Codespace is shutting down, Pull List waits up to five minutes for shutdown to finish before requesting a start.

The **Codespace test** agent runs on your Mac and connects over SSH. Its default prompt compares the PR's base and head in isolated worktrees. It asks for evidence appropriate to the change, such as CLI output, API responses, or before-and-after screenshots. For visual changes it can update the PR's screenshots section. Right-click a PR to see results, retry, skip the test, or turn testing off for that repository.

**Upgrading?** Existing pools appear as groups without any changes to their settings. If you're upgrading from before pools and past test assignments or an agent reservation identify one source repository, Pull List creates an editable group covering all repositories. You can narrow its scope or delete it. Pull List won't recreate a deleted group.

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

Choose **Settings › General › Export Settings…** to save `pull-list-settings.json`. It includes your prompts, models, agent environments, clone path, repository overrides, workflow preferences, Codespace groups, repository test exclusions, active check lanes, disabled plugins, sort order, board color scheme, and screenshot redaction preference. Importing a file without a color scheme selects **Interaction Based**.

On the receiving Mac, choose **Import Settings…**, review the file, then click **Replace Settings**. This replaces the settings above rather than merging them. Empty lists clear previous entries. Export your current setup first if you want a backup.

**Auto and web access are never exported. Import turns both off.** Re-enable them in Workflow and Web if needed. Your local port, paired devices, sign-in, per-item notes, chats, and run history stay on the Mac.

Settings files are plain text. Review prompts, internal links, repository names, and paths before sharing. Only import files you trust: enabled groups allow background Codespace checks and automatic rotation, and prompts guide future agent actions. To share just the CI rules, use [Export Check Lanes](#check-lanes) instead.

## Web access

To use the board on another device, leave Pull List running on your Mac. In **Settings › Web**, enable local network access and open one of the listed HTTPS addresses on the device. The default port is `8443`.

The certificate is self-signed. Compare its SHA-256 fingerprint with the one in Settings before proceeding. Click **Pair a Device** on the Mac and enter the six-digit code in the browser. The code expires after five minutes or five attempts. Use **Revoke** in Settings to remove a device.

Paired devices can merge PRs and add them to merge queues using your Mac's GitHub account, with the same confirmation as on the Mac. They can also approve proposals and retry jobs. The web view blocks free-text instructions to agents that run on the Mac or could fall back to it. You can turn Auto off from a paired device, but you need the Mac to turn it on.

## Local data and privacy

Pull List keeps the board cache, annotations, imported `lanes.json`, chats, agent results, logs, and worktrees under `~/Library/Application Support/PullList/`. These files can contain private repository details. To share check lanes, send only the JSON file, not the whole folder.

Local clones default to `~/workspace/<owner>/<repo>`. Pull List reuses an existing `~/workspace/<repo>` clone when its origin matches. Codespace agent checkouts live under `/workspaces/.pull-list`.

Use **Developer › Redact for Screenshots** (`⌘⇧H`) to hide repository names, numbers, and titles on the board. Check the rest of the window before sharing.

## Development

If you're adapting Pull List to your own workflow, start with [Workflow settings](#workflow), [agent prompts and environments](#choose-where-agents-run) and [check lanes](#check-lanes). To change which step comes next, look at [`Progression` in Progress.swift](../Sources/PullListCore/Progress.swift). It distinguishes steps that need you from steps Auto can run. [Plugins](#plugins) can add indicators and controls without changing those rules.

| Command | Purpose |
| --- | --- |
| `swift run PullList` | Run the app from source without plugins. |
| `./make-app.sh` | Build `build/Pull List.app` without replacing the installed copy. |
| `swift test` | Run the test suite with a toolchain that includes Swift Testing. |
| `swift Icon/draw-icon.swift Icon/icon-1024.png` | Regenerate the app icon. |

The build script uses a signing certificate named `Pull List Local Signing` if available. Set `PULL_LIST_SIGN_IDENTITY` to use a different certificate. Otherwise it signs ad hoc, which can cause repeated Keychain prompts after rebuilds.

### Testing from a Codespace

**Agents: use [Test Pull List](../.github/workflows/test.yml) for every Pull List PR, including nonvisual changes.** The Codespace controls the run. The workflow runs `swift test` on GitHub-hosted Macs for the exact PR base and head, not the simulated merge. Use the instructions on `main` if a branch predates this workflow.

From the Codespace or the test agent's scratch directory, find the automatic run for the current pair of commits. For a PR targeting your own fork, set `GH_REPO` to that fork instead.

```sh
export GH_REPO=brittanyemlaw/pull-list
pr=123 # Replace with the PR number
read -r base head < <(gh pr view "$pr" --json baseRefOid,headRefOid --jq '[.baseRefOid,.headRefOid] | @tsv')
gh run list -w test.yml --json databaseId,displayTitle,status,conclusion,url \
  --jq ".[] | select(.displayTitle == \"Test $base vs $head\")"
```

If there's no match or required artifacts expired, run `gh workflow run test.yml --ref main -f base="$base" -f head="$head"` once. Use the ID in the returned URL or repeat the lookup. Dispatch requires the workflow on `main` and Actions write access. If unavailable, report the command and error. Don't substitute another revision or dispatch a release.

```sh
run=456 # Replace with the matching run ID
gh run watch "$run" --exit-status
gh run view "$run" --log
```

If either job stops at `Failed to clone repository` while fetching Swift packages, tests didn't run on that side. Check `gh run view "$run" --log-failed` for the package and error. Retry the failed jobs once with `gh run rerun "$run" --failed` if available.

If the download still prevents a comparison, report `blocked`, even if the other job passed. Include the run link, the download error and what ran on each side in `details`. Don't list a temporary download failure in `problems` unless the PR caused it.

**For every change**, inspect the test names and results in both job logs. If `watch` lacks permission, check `gh run view "$run" --json status,conclusion,url` until completed. For a refresh change, for example, look for tests of pagination, limits and error handling. Report exactly which cases ran and what remains untested. The board fixtures never sign in or fetch live data, so they cannot prove a live refresh worked.

**For UI changes**, get before-and-after screenshots of **both the macOS app and the web app**:

```sh
out=$(mktemp -d)
gh run download "$run" -n "base-$base" -D "$out/before"
gh run download "$run" -n "head-$head" -D "$out/after"
```

Compare matching PNGs side by side. Classic keeps the original filenames. Interaction Based adds an `interaction-based-` prefix. Check `board-*.png` for the native macOS board at narrow and wide widths in light and dark mode, and `web-390.png` and `web-1180.png` for phone and desktop browser layouts. Check both even if one should stay unchanged. The web screenshots use the real board HTML and assets in WebKit, not a live server. They don't exercise pairing or actions.

**For sheets and menus**, check the Mac job logs for interaction tests. The board screenshots don't show the New Issue sheet. Look for both cases in `gh run view "$run" --log`:

- `newIssueSheetAllowsEditingSuggestedRepository` types `#1` into the board search and waits for two rows to drop to one. It checks prefix completion, picks the hidden repository, then types an unlisted one. Clearing the board should empty the dropdown without changing the text or selection.
- `newIssueSheetSuggestsRepositoryInCollapsedGroup` checks that only the parent row is visible, then picks the repository used only by its hidden child. Search is off because searching expands groups.

Both tests host the sheet separately with the same board state. To check the full flow manually, search for a number that hides one of the top ten repositories, click **+**, and type the start of that repository's `owner/repo`. Check that macOS completes it. Open the dropdown and check that the full list is still there. Press `Esc` to dismiss just the list. Reopen it, use the arrow keys and `Return` to pick a repository, then edit it. The sheet should stay open without submitting.

Check for `passed` next to each test name. A `started` line alone doesn't confirm the result, even if the job is green. If a test only exists on the head, say so rather than treating its absence on the base as a failure.

**When building a PR**, add focused tests for interactions the board fixtures don't exercise. If the hosted suite can't exercise the interaction, give exact manual verification steps rather than claiming it's covered.

**When testing a PR**, report both SHAs, the run URL, what you verified, and what you couldn't verify. If you verified part of the change and the PR can add the missing coverage, report `passed` with a `problems` entry naming the exact missing scenarios. Pull List treats that as a finding for Autofix, not a clean pass. If the PR or these docs already acknowledge the gap, note it in `details` and still report `passed`. If you can't make a meaningful comparison after trying the documented alternatives, report `blocked` and explain what prevented it. Use `failed` for an observed defect, not for missing coverage.

Only attach relevant screenshot pairs when authorized. Older revisions without the screenshot test still run Swift tests on dispatch but have no images.

On a Mac with Xcode:

```sh
PULL_LIST_SCREENSHOTS="$PWD/build/screenshots" swift test --filter boardScreenshots
```

Add scenarios to [BoardScreenshotTests.swift](../Tests/PullListCoreTests/BoardScreenshotTests.swift) using only public-safe fixtures. Artifacts are retained for 14 days.

To check live disk refresh, use an idle running Codespace and a stopped one. This test uses isolated groups, compares the toolbar reading with `df -Pk /workspaces` over SSH, and checks that the stopped Codespace stays stopped.

```sh
env -u GH_TOKEN -u GITHUB_TOKEN PULL_LIST_RUNNING_CODESPACE=running-name \
  PULL_LIST_STOPPED_CODESPACE=stopped-name swift test --filter liveAgentDiskRefresh
```

### macOS releases

Download `Pull-List-arm64.zip` and `Pull-List-arm64.zip.sha256` from the same [GitHub release](https://github.com/brittanyemlaw/pull-list/releases). In the download directory, run `shasum -a 256 -c Pull-List-arm64.zip.sha256`. If it passes, quit Pull List, unzip the download and move the app to Applications. To upgrade, replace your existing copy. Leave Application Support and Keychain alone.

Check the release notes before installing. macOS may block ad hoc builds on first launch. To switch from manual to automatic updates, install a notarized release with the updater.

Notarized releases check for and download updates in the background, even when you're signed out. Sparkle installs the update when you quit normally. Use **Pull List › Check for Updates…** to check now or turn off **Automatically Update Pull List** in the same menu. If the feed is unavailable, keep working and try again later. Local, plugin and ad-hoc builds stay manual.

#### Publishing releases

[Release Pull List](../.github/workflows/release.yml) tests and publishes the Apple silicon app without local plugins on every push to `main`, including merges. Build `1` was published manually. The release tag and `CFBundleVersion` continue at `2` using the workflow run number plus one. Reruns keep their number. Failed releases leave gaps. macOS gets the corresponding three-part `CFBundleShortVersionString`, for example `3.0.0`.

**No Apple credentials are required to publish.** Until all five secrets below are configured, the workflow signs ad hoc and labels the release as not notarized.

If you're publishing notarized builds from a fork, set your own feed URL and Sparkle public key in [enable-updates.sh](../.github/scripts/enable-updates.sh). The defaults point to the original project.

For Developer ID signing and notarization, add these **environment secrets** under **Settings › Environments › release**. Restrict the environment to the `main` branch. Never put credentials in the repository or a PR.

| Secret | Value |
| --- | --- |
| `DEVELOPER_ID_P12_BASE64` | Base64-encoded, password-protected `.p12` containing the Developer ID Application certificate and private key. |
| `DEVELOPER_ID_PASSWORD` | Password for the `.p12`. |
| `APPLE_ID` | Apple account used for notarization. |
| `APPLE_TEAM_ID` | Apple Developer team that issued the certificate. |
| `APPLE_APP_PASSWORD` | App-specific password for notarization, not the account password. |

Once configured, the workflow signs with the hardened runtime, notarizes, staples the ticket and checks Gatekeeper. A failure in that process stops the release rather than silently downgrading the signature.

Sparkle uses a separate Ed25519 key for both the final ZIP and `appcast.xml`. The app requires both signatures. This doesn't replace notarization or bypass Gatekeeper. A manual-only release carries forward the previous feed so `releases/latest/download/appcast.xml` still points to the last eligible ZIP.

The `release` environment needs `SPARKLE_PRIVATE_KEY` for notarized releases. The backup is in the signing Mac's login Keychain under account `com.emlawsoftware.pulllist.release`. After `swift package resolve`, use `.build/artifacts/sparkle/Sparkle/bin/generate_keys --account com.emlawsoftware.pulllist.release -p` to check the public key against `.github/scripts/enable-updates.sh`. To restore the secret, export with `-x` to a private temporary file, pipe its contents to `gh secret set SPARKLE_PRIVATE_KEY --env release`, then remove the file. Only generate a new pair for a new distribution: losing the original key requires another manual upgrade.

To test locally, run `./make-app.sh` then `bash .github/scripts/test-updates.sh`. It signs a copy with a temporary key and simulates publishing without contacting GitHub.

### Plugins

Plugins are Swift packages compiled into the app. From the repository root, copy [plugins.example.txt](../plugins.example.txt) to `plugins.txt`, add one `<module> <location>` per line, and rebuild with `./make-app.sh`. A location can be a local package path or a Git URL whose `main` branch will be used. Toggle installed plugins with the puzzle piece in the header.

Each package depends on `PullListCore` and exports `@MainActor public func pullListPlugins() -> [any PullListPlugin]`. See [PullListPlugin](../Sources/PullListCore/Plugins.swift) for hooks to add lanes, mark work in progress, flag rows for attention, or add controls to the board.

Emoji search uses English CLDR annotations © Unicode, Inc., under the [Unicode License v3](https://www.unicode.org/license.txt). The app also uses [Octicons](https://github.com/primer/octicons) under the MIT license.
