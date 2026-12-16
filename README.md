# Pull List

A small macOS app that lists the open pull requests you wrote or are assigned, plus your assigned issues, with the state that matters at a glance: required CI, review, copilot review, and merge queue. You add your own emoji, priority and ordering on top.

Sign in to GitHub.com in the app. The board shows work across owners and organizations without requiring Copilot, Codespaces or a local checkout. Pull List keeps your sign-in in the Mac's Keychain.

## Requirements

- macOS 14 or later
- swift 6 (xcode or the command line tools)
- For CLI-based tasks, install and sign in to [`gh`](https://cli.github.com) and Copilot CLI. Codespaces also requires `gh` access to the selected codespaces.

## Build

```
./make-app.sh --install
```

That builds `Pull List.app` and copies it to `~/Applications`. It's signed with a certificate named `Pull List Local Signing` if your keychain has one (or whatever `PULL_LIST_SIGN_IDENTITY` names), otherwise ad hoc. Ad hoc builds look like a new app to the keychain each time, so macOS asks again for access to your sign-in after every rebuild; a stable certificate, even self-signed, avoids that. Without `--install` it lands in `build/`. For a dev run, `swift run PullList`.

The app icon is drawn in code: `swift Icon/draw-icon.swift Icon/icon-1024.png` redraws it, and `make-app.sh` builds the `.icns` from that png.

## Set up your workflow

**Settings › Workflow** controls whether Pull List suggests requesting Copilot reviews, tracks rollout batches, groups Codespace tests by emoji or hides specific issue types. These are off or empty on a new installation. Existing installations keep their previous workflow on upgrade. You can still see existing Copilot reviews without requesting new ones.

**Settings › Codespaces** starts empty on new installations. Choose **Add Pool…**, enter the work it applies to (`owner/repo`, `owner` or `*`), and pick a source repository or specific Codespace names. Choose agents, tests or both. Each role uses the most specific enabled pool: repository, then owner, then `*`. **Verify** checks the CLI, lists matching Codespaces and checks SSH and tools on running ones without starting them. Running Codespaces can incur charges.

On upgrade, Pull List matches previous test assignments or an agent reservation to your Codespaces. If they identify one source repository, it creates an editable pool for all repositories and preserves the Codespace named `agents` when present. If the source is unclear, configure the pool manually. Existing pools aren't overwritten and removing the migrated pool keeps it removed.

**Settings › Agents** lets you customize prompts and choose where each agent runs. For Plan, Build and Draft ADR outside the cloud, set extra repos globally or override the list for an owner or a single repository. An empty override means no extra repos. For example, set related work repos on your organization rather than globally so they don't get included when you plan a personal project.

## What it shows

Each pull request shows its number, title, repository and whether you opened it or were assigned to it. The main pill shows the current step, such as `fix conflicts` or `review requested`. A smaller pill can show work running in parallel, like a Codespace test. [Check lanes](#check-lanes) appear separately when there’s room.

- **ci** counts only the checks your base branch requires, read from branch protection, the ref update rule, then repository rulesets. If none resolve, every check counts. Cancelled, skipped, stale and neutral runs are ignored. Required checks a big pr has too many of to fetch in one request are looked up by name. A required check that has never run on the commit is ignored once github's own rollup is green, since that's usually a renamed job. When every required check passes but an optional one failed, it reads `passing all required`.

  A failed required check that's on its first run gets a dashed `failing` chip with a ↻; clicking it re-runs the failed jobs (github actions) or re-requests the check (other apps). If GitHub won't rerun yet because the rest of the workflow is still going, the chip reads `rerun queued` and Pull List retries on each refresh for up to 30 minutes. Once it has run more than once in the same workflow run, or the run is older than github's 30-day re-run window, the chip gets a ▶ instead, and clicking it starts an autofix run with your autofix prompt.
- **review** shows github's review decision. Drafts show `draft` instead of `review required`; clicking one opens the pr so you can review it and mark it ready yourself. Pull List never marks a pr ready.
- **copilot** reads copilot code review's verdict and open-finding count: `approved`, `complete` (nothing open), `notes`, `flagged`, or `commented`. Copilot never updates an old review, so once every one of its threads is resolved a `notes` or `flagged` review reads `resolved` instead. It goes dashed with `· stale` once you've pushed since the review, and clicking re-requests one. Merging the base branch in (`Merge branch …` or `Merge remote-tracking branch …`) doesn't count as a push.
- **ship state** next to the number: `ready to ship` when the review and CI requirements are met, Copilot isn't reviewing or asking for changes, and there are no conflicts. For repos without reviews or CI, Pull List looks for a clean merge state from GitHub rather than assuming missing data means success. In the merge queue, it shows `queued`, `shipping` or `queue blocked`. For conflicts on branches Pull List can work on, click `fix conflicts` to start autofix.

### Agents

When people (you included) have open review threads where a person commented last, the review pill becomes `N comments ▶`, which starts autofix too; once the agent replies (or a later reply starts with a `(copilot` tag), a thread stops counting.
A `copilot flagged` or `copilot notes` pill is a button: clicking it starts a copilot cloud agent task on the pr's branch with the prompt from Settings (`⌘,`), plus fixed instructions to end with a json list of findings, each `complete`, `proposal`, `human input` or `rejected`.
While it runs, the pill shows the agent's latest step.
When it finishes, the pill reads `agent: N for you` when there are proposals or questions for you, and opens a sheet listing each finding.
Otherwise the slot goes back to the Copilot review pill; right-click it for the last results.
Autofix runs in rounds too: in the sheet, accept or reject each proposal (rejecting asks what should happen instead), reply to findings that need input, add feedback on anything else, and Next Round starts a new task on the same branch with the previous findings and your responses.
Explain Simpler, on proposals, input requests and open plan questions, asks the agent to restate that item in plainer language before you decide.
Start Over discards the findings and runs fresh.
Once a pr is out of draft, the agent runs as fixhelp instead (its own prompt in Settings): the first round only reviews and reports every change, reply, thread resolve and description edit as a proposal without touching anything, and Next Round makes only what you accepted.
Ask Autofix… stays autofix, since your request is the approval.
For autofix runs that finished on a pr that's out of draft (for example one marked ready mid-run), every finding the agent completed or declined also needs your Approve (or Push Back, which goes with the next round), so you know what's shipping; Approve All does them at once.
Until everything is approved, the row stays highlighted and the thread resolves and description update below are held back.
Right-click › Autofix Notes… keeps standing guidance for one pr (marked `notes` under its title) that's added to every autofix run on it, including follow-up rounds and codespace test fixes.
Right-click a pr and choose Ask Autofix… to request a specific change: it starts an autofix run with your request added, or the next round if there's already one.
The cloud agent can't resolve review threads itself, so its reply also lists the bot-started threads it finished (fixed, or replied to with pushback), and Pull List resolves those with your token when the run ends.
Threads started by people are never resolved this way.
The agent can't edit the pr description either, so when its changes make the description out of date it returns a new one with a short summary of what changed, and Pull List applies it as you.
The sheet shows the summary, the changed lines, and Undo to put the old one back.
Settings › General adds instructions ahead of each agent's prompt, including custom prompts. Clear saves a blank General prompt; Restore Default brings back the built-in guidance. Updating Pull List doesn't replace saved custom instructions.
It goes in the task's message; for standing instructions loaded into the cloud agent's system prompt, the way the desktop app loads yours, use a dotfiles repo with `.copilot/copilot-instructions.md` and enable it under Copilot › Cloud in your GitHub settings.
Issue rows get a `plan` pill that does the same with a planning prompt (its own page in Settings › Agents), started from the repo's default branch.
Planning runs in rounds.
Pull List always adds the reply format to the plan prompt (the whole plan back as json with `goal`, `planStatus`, `descriptionAccurate`, `assessment`, `plan`, `questions` and `sources`, plus what each status means and the question rules), so your prompt only needs the approach.
It can place `{url}`, `{lastRound}` and `{humanInput}`; either of the last two left out is appended at the end.
In the review sheet each question has its own answer box; answers go to the next round along with Explain Simpler requests and your general input, and Approve Plan waits until they're sent or cleared.
The pill then reads `planned`, `planned, questions`, `plan needs work` or `can be closed`, with a document badge if the issue description is out of date.
Clicking it opens a review sheet with the plan, its questions and answers, and a box for your input.
Next Round starts a new task with the saved json and your input, Retry reruns the current round with the same inputs, and Revert goes back to the previous round.

### Where agents run

In Settings › Agents, unavailable environments are greyed out with the reason, and each choice says what access the agent gets there.
Plan and build can run in the Copilot app: each round opens a new Copilot app project (through a `ghapp://project/new` link you approve) with the issue's repo plus any extra repos you list, so the agent can read all of them with your own access.
The prompt lives in a file under `plan-rounds/` in Pull List's data folder, starting with instructions that the session is unattended (no questions mid-run, no asking for access), and the session writes its JSON next to it, where Pull List picks it up.
Every agent except the codespace test can also run in Codespace (Copilot CLI).
Every enabled agent pool reserves a Codespace, even if it has only one. **Automatic** picks one and remembers it. **Dedicated** uses only the name you specify. Previously shared pools now reserve automatically. Tests cannot use any pool's reserved Codespace, so you need a second Codespace to run both. A chat pinned to a different Codespace won't resume until you reserve it again.
New agent checkouts live under `/workspaces/.pull-list`, separate from the codespace's original checkout. Existing runs and resumed chats keep their original paths. Pull List starts Copilot CLI with the codespace's own GitHub access and copies new output back over SSH every 10 seconds. Stop and Clear work remotely.
A run keeps going if Pull List quits or relaunches, and picks up where it is on the next sync; one caught while its checkouts were still being prepared is marked failed so you can retry.
If the codespace reserved for agents is stopped, Pull List starts it first and waits up to 5 minutes for it.
While the checkouts are being prepared the pill reads `initializing codespace` (the first run clones each repo, so it can take a while); it switches to `planning` once the agent starts.
If the codespace can read but not push to the primary repo, an autofix, fixhelp follow-up, build or ADR can run on this Mac instead. The row indicates the fallback. Extra repos the codespace can only read stay read-only.
Ask Copilot conversations stay where they started so they can resume.
Chats and builds get their own worktrees (on the Mac too, a pull request's chat no longer shares autofix's).
Every agent except test and Ask Copilot can run in the cloud, and all of them can run on This Mac (Copilot CLI), which runs the `copilot` cli in the background instead: `copilot -p` with `--no-ask-user`, the model from Pull List's picker (`--model`, so an org default like Copilot Fusion doesn't apply), and output written to `cli-runs/` in the data folder, so a run survives Pull List restarting and Clear really stops it.
Autofix runs in a reused detached worktree of the pr's branch per pr and pushes with `git push origin HEAD:<branch>`; since it's signed in as you, its comments are prefixed `(copilot):` (which also keeps its own replies from counting as people's review threads), and Pull List still does thread resolving and description updates.
Plan rounds (and Ask Copilot on an issue) each get their own folder of worktrees per issue, so concurrent runs never share a checkout.
They run in detached worktrees of your local clones, refreshed to the default branch each round, with pushing, commenting and `gh api` denied. New clones go under `~/workspace/<owner>/<repo>` by default. Pull List reuses matching flat clones at `~/workspace/<repo>`. If the owner directory is itself a clone, new clones use `<owner>+<repo>` instead.
Builds get fresh worktrees on a new `pull-list/` branch in each repo; the pill reads `building`, then `PR opened` linking to the pull request.
Runs keep going if Pull List quits or relaunches.
If one can't continue (Pull List quit while it was still setting up worktrees, or the process died, for example when the Mac restarted), it's marked failed with that reason so you can retry it.
Worktrees live under `worktrees/` in the data folder; a repo with no clone in the clones folder is cloned there first (blobless), and branches are fetched explicitly so single-branch clones work.

Each plan picks `build`, `adr` or `neither` with a reason. Older plans without a path default to Build. Neither keeps the plan for review without offering a new PR, for example when the issue is tracking a rollout.

The ADR path is for issues that need a written decision agreed first: after approval the pill reads `draft ADR` instead of `build`, and clicking it runs the Draft ADR agent (its own page in Settings › Agents, running anywhere Build can), which writes an ADR from the plan following the repo's existing ADR folder and template (or docs/adr/NNNN-title.md) and opens a draft pull request, then reads `drafting ADR` and `ADR opened`. From there it's an ordinary pull request with autofix and the rest.

Right-click (or use the web ⋯ menu) to switch a completed plan to Build or Draft ADR before launch. Approve Plan unlocks the selected action once there's no unsent input. **Disable Build** forces Neither for this issue until you choose **Enable Build**. It prevents new builds and ADRs, including retries, without clearing your plan, revoking approval or cancelling a run in progress.

A new round, Retry or Revert clears the approval.
Clicking `build` starts a cloud agent task from the default branch with the build prompt (its own tab in Settings, with the plan json in `{plan}`) that opens a pull request.
With "Run plans and builds in" set to Copilot app, builds open a Copilot app project with the same extra repos, so a plan that spans repos gets a draft pull request in each.
Pull List doesn't read anything back; the pill turns into `building` and the row stops being highlighted.
Right-click it to review the plan, or Cancel Build…, which opens the task or the Copilot app so you can stop it there (the agent tasks api has no cancel) and clears it from Pull List.
The default model is in Settings › General; any agent can pick its own in Settings › Agents (the Copilot app chooses its own model).
Right-click a row to Clear its autofix or plan run, Clear Build (keeps the plan), or Disable the agent for just that pr or issue, which hides its agent buttons until you Enable it again.
Right-click › Ask Copilot… opens a chat about that pr or issue.
Each message runs one turn of Copilot CLI on this Mac or in the configured codespace, with the Ask prompt from Settings ahead of your first message. For fork PRs, chat uses a read-only workflow against the PR head. Autofix and Codespace tests that edit the PR are unavailable on forks.
Conversations are kept in `chats.json` until you start a new one.
Runs are kept in `agent-runs.json`.
The agent tasks api can start tasks and report their state but can't return replies, so the final message is read from the session transcript through github's remote mcp server (`api.githubcopilot.com/mcp`).
Starting tasks needs copilot business or enterprise.

### Refresh and rate limits

Pull List refreshes every minute. Each refresh is three GitHub searches (up to 30 authored prs, 15 assigned prs and 30 assigned issues) plus a few smaller lookups, about 80 GraphQL points. It watches GitHub's rate limit headers: below 1,000 points left in the hour it refreshes every 5 minutes, and below 200 it waits for the limit to reset.

### Web view (local network only)

Settings › Web turns on a small HTTPS server (Hummingbird, port 8443 by default) that shows the list to paired devices, with each row's main pill in the same text and colors as the Mac (dashed for clickable steps).
The page is built for phones first: on narrow screens (including a side-by-side half of a folding phone) the pill sits under the title, from about 560px wide it moves to the right, very wide windows get two columns, and a phone spanning two screen segments splits the list around the hinge.
The header (logo, title and Auto) is left-aligned below the status bar.
It also works as a Home Screen app, with a simplified version of the app icon as its icon, favicon and header logo.
Pills that do something with one click are buttons (the Mac re-checks that the action still applies before running it, and says so if the page was out of date), and ↗ pills open the pr on GitHub.
Each pill carries the closest [Octicon](https://primer.style/octicons) to its Mac symbol, since SF Symbols can't be served to a browser.
Taps post in the background and update the list in place, so the page stays where it was.
The header's ⚡ Auto button switches Auto mode the same as the Mac's toggle, and pulling down from the top of the list reloads the page (the Mac still refreshes from GitHub every minute).
There's no sign-out button; revoke a device from Settings › Web instead.
The web page can't send free text to agents that run on this Mac or could fall back to it (including Codespace autofix, fixhelp, builds and ADRs). For those agents there are no Ask Copilot messages, Ask Autofix, question answers, push-back or feedback, plan input or Next Round notes, and Autofix Notes are read-only.
Taps still work, including Accept, Reject, Explain Simpler, approvals, Next Round without text, retries and test buttons.
It also can't turn Auto on while any agent could run on the Mac (turning it off is fine).
The Mac's web server enforces this on every request, whatever the page shows, and decides where an agent runs from its own settings; the page hides those controls and says why.
Agents in the cloud, or plans and chats in the codespace, keep full interaction.
Pills that open a sheet on the Mac (running agents, results waiting for you, plans, codespace tests, Ask Copilot) open that thing's own pane, which works like the sheet; autofix or plan results, the codespace test and the Ask Copilot conversation are separate panes, also reachable from the ⋯ page, which has Ask Copilot and Ask Autofix text boxes right on it.
In the panes: accept, reject or explain proposals, reply to questions, approve or push back on finished items, Approve All and Next Round for autofix; explain questions, add input, approve, retry, revert and Next Round for plans; fix, retest, skip or clear a codespace test; and chat with Ask Copilot.
Small actions update the page in place, ones that start a run go back to the list, and every button is re-checked on the Mac first.
While something is running the page refreshes every few seconds, unless you're typing.
Each row has a ⋯ button that opens a page with the same menu as right-clicking the row on the Mac (both come from one list), plus priority buttons, Autofix Notes and Ask Autofix forms, and links to the results page.
Swiping in from the left edge goes back.
The results and menu pages slide in as layers over the list rather than loading as new pages, so there's no browser history for iOS's own back swipe to act on, and the list shows behind a layer as you swipe it away.
Layers keep the same safe-area margins as the list, and on a phone spanning two screens they take the right-hand screen so the list stays visible on the left.
The list reloads itself in place every minute.
It only answers this Mac and private home-network addresses (10/8, 172.16/12, 192.168/16, link-local, and IPv6 unique-local except Tailscale's range); Tailscale and every other address gets a 403, so for remote use put a tunnel you control in front of it.
The certificate is self-signed, made once with `/usr/bin/openssl` and kept in `web/` in the data folder; Settings shows its SHA-256 fingerprint so you can check it when the browser warns.
Each device pairs once: click Pair a Device for a 6-digit code (5 minutes, 5 tries) and enter it on the device's pairing page, which sets a year-long `Secure; HttpOnly; SameSite=Strict` cookie.
Actions also check the request's Origin matches the page.
Only a SHA-256 of each device token is stored (`web-devices.json`), and devices can be revoked one by one. `web/server.log` records starts and failures.

### Next steps, highlighting and Auto

Every pr and issue resolves to one current step, from a single ordered list in `Progress.swift`. Each step says which pill shows it, what its click does (if anything), and two separate flags: whether it needs real engagement from you, and whether it's a plain one-click step Auto may take. Today those two never overlap, but they're separate so a step can later be both clickable and highlighted.

| step | you engage (highlighted) | one click (Auto) | waiting |
|---|---|---|---|
| autofix, plan or build running | | | ✓ |
| autofix questions or proposals, unapproved autofix decisions on a ready pr, autofix/plan/build failed | ✓ | | |
| merge queue blocked | ✓ | | |
| priority Blocked, flagged Working Elsewhere (right-click), in the merge queue, or you've marked it as yours | | | ✓ |
| workflow runs waiting for approval → approve | ✓ (one click, never Auto) | | |
| merge conflicts → autofix | | ✓ | |
| required ci failing, first time → re-run | | ✓ | |
| required ci failing after a re-run → autofix | | ✓ | |
| open review threads from people (they commented last) → autofix | | ✓ | |
| changes requested | ✓ | | |
| copilot review stale or missing → request one | | ✓ | |
| copilot flagged or notes → autofix | | ✓ | |
| copilot review running | | | ✓ |
| new comments | ✓ | | |
| draft not yet tested in a codespace → test (copilot cli on this Mac) | | ✓ | |
| codespace test running | | | ✓ |
| codespace test failed → autofix with its findings, then test again | | ✓ | |
| codespace test couldn't run (blocked or interrupted) → test again | ✓ | | |
| draft → open it to review and mark ready yourself | ✓ | | |
| nobody asked to review → mark requested | ✓ | | |
| review requested, ci running | | | ✓ |
| ready to merge | ✓ | | |
| issue with a merged PR → mark batched for rollout | ✓ | | |
| batched for rollout | | | ✓ |
| plan has questions, needs work, can be closed, or description is wrong | ✓ | | |
| complete plan not approved, or approved and waiting for Build or Draft ADR | ✓ | | |
| issue not planned yet → plan | button only | | |

Workflow runs on the pr's commit that are waiting for approval (`action_required`, what the merge box calls "Some checks are waiting for approval", for example workflows a Copilot review triggered) turn the ci pill into `approve workflows`.
Clicking it tries the api, which GitHub only allows for fork pull requests, and otherwise opens the pr so you can use Approve and run workflows in its merge box.
Auto never clicks it.
Right-click › Working Elsewhere quiets a row until you turn it off, across new commits: no highlight, no Auto, dimmed, and its copilot (or plan) pill reads `working elsewhere`.

### Codespace tests

For draft PRs with a matching test pool and Copilot CLI installed, testing comes before the draft step.
The header shows how many of your codespaces are busy with tests out of the pool, and how many tests are waiting for one (orange when they're all busy); the pool is re-listed every few minutes.
Pull List checks the commits in its own test worktrees in running Codespaces. It prefers a free Codespace that already has the branch, tested that PR last or has other open PRs checked out. If a better match is busy, it waits up to 15 minutes.
When grouping is enabled in Workflow, open pull requests that share an emoji, owner and pool can be tested as a stack. Starting a test on one queues the group into a single run on one codespace. The agent reports a result per pull request, with each problem sent to the pull request it belongs to (if the reply doesn't split them out, problems go to the one you started from).
Clearing or retesting any of them redoes the whole run.
A pull request with no emoji, or one nobody else shares, is tested on its own.
A running test's pill shows how long its codespace session has been going, in steps so long runs stand out: nothing for the first 30 minutes, then 30m, 45m and 1h (time spent queued for a codespace doesn't count).
Copilot CLI on this Mac coordinates the test in the assigned codespace. The default prompt compares the PR's actual base and head in isolated checkouts. It asks for evidence appropriate to the change, such as command output, API responses or before-and-after screenshots for visual changes. It reports passed, failed or blocked. A pass with problems goes to autofix the same way a failure does.
A blocked or interrupted test also offers autofix (it fixes the cause only if it comes from the branch, otherwise it reports back) and skip, on the web page and in the test sheet; Auto never sends a blocked test to autofix.
A pass is kept until you test again from the right-click menu, which can also Skip Codespace Test for a pr (treated like a pass until you unskip it).
Disable Codespace Tests in `<repo>` turns the step off for every pr in that repo until you enable it again.

### Board behavior

Ask Copilot shows `answering question` while it takes its turn and a highlighted `question answered` once it replies; click Done in the conversation to let the row move on.
Blocked-priority rows are dimmed with a gray `blocked` pill instead of a red title, sort last, and aren't highlighted or touched by Auto.
Rows get an accent bar when their current step needs you.
When work is running on an item that isn't what its main pill shows (a codespace test, an agent run, a build, or Ask Copilot answering), a second, compact pill shows it beside the main one, for example `requested 2h` with `testing · 45m`, or `2 comments ▶` with `testing`.
There's never more than one, and blocked or working-elsewhere rows don't get it.
On the Mac the second pills line up in their own column, which only appears when some row has one; the web shows the same pair.
A one-click step whose action isn't available (autofix disabled for that pr) needs you instead.

The Auto toggle in the header (off by default) clicks the current step whenever it's a one-click step, once per step per commit. It stops starting autofix on a pr after 3 automatic runs in a row and highlights it instead; any autofix action of yours on that pr resets the count.

The search field in the header (`⌘F`, `esc` to clear) filters the list by title, number (`18065` or `#18065`) or full reference (`owner/repo#18065`); drag-to-reorder is off while it's filtering. Each row shows one pill for its current step, in the order of the table above (merge conflicts show as `fix conflicts`), with check lanes beside it when there's room. Check lanes keep their own pills.

Open assigned issues stay on the board. Issue types hidden in Workflow don't get rows; their eligible children still do. Untyped issues are unchanged. Open direct sub-issues (unassigned or assigned to you) and linked PRs already on your board appear under their issue. A PR linked to several issues appears once, under the deepest match.

Each row keeps its own actions, priority and emoji. Use the chevron to collapse a group; the count is its direct children. Groups start expanded and remember their state separately on the Mac and in each browser. Collapsing only changes the view, not Auto. Sorting and dragging order siblings without changing GitHub relationships. Mac search reveals matching rows with their parents, even inside collapsed groups.

Two or more direct children marked `blocked` appear under a heading like `5 blocked items`. Its chevron collapses just those rows, independently of the parent issue. Expand it to change an item's priority. Single blocked children, top-level items and blocked test results aren't grouped this way.

With rollout batching enabled, an open issue with at least one merged PR linked or cross-referenced on its timeline shows `merged`, even if other PRs are still open. A PR closed without merging doesn't count. Click `merged` to mark the issue `Batched for rollout`, or use **Batch for Rollout** in the right-click or web ⋯ menu even before a PR merges. Click the pill again to restore the previous step. This is a local marker shared by the Mac and web, not a rollout or a change to GitHub. The issue leaves the board when it closes on GitHub.

## What you add

- **emoji**: a searchable picker with every emoji, including zwj sequences and flags. Search uses the English keywords from the Unicode CLDR emoji annotations (© Unicode, Inc., under the [Unicode License v3](https://www.unicode.org/license.txt)), plus a few of our own.
- **priority**: `blocked`, `high`, `normal`, `low`
- **order**: drag rows to arrange them. dragging switches the sort to Manual
- **review requested**: click a `review required` chip once you've asked someone. it clears when a review or comment lands
- **working**: the hammer quiets a row until your next push

The sort menu in the header, or View › Sort By, switches between Manual, Priority, Repository and Date Updated.

Developer › Redact for Screenshots (`⌘⇧H`) hides repo, number and title. `⌘R` refreshes; it also refreshes every minute.

## Your data

Tags live in `~/Library/Application Support/PullList/annotations.json`. It's the one file that can't be rebuilt from github, so loading is forgiving: a bad field falls back to its default, keys it doesn't recognize are kept, and an unreadable file is copied to `annotations.recovered.json` before anything is written. The last fetch is cached next to it so the list shows up immediately on launch.

## Plugins

Plugins are swift packages built into the app. List them in `plugins.txt` (see `plugins.example.txt`), one per line as `<module> <location>`, where location is a git url or a local path, then run `./make-app.sh` again. The puzzle piece in the header turns installed plugins on and off.

A plugin package depends on `PullListCore` and exports:

```swift
@MainActor
public func pullListPlugins() -> [any PullListPlugin]
```

Every `PullListPlugin` hook has a default, so implement only what you need:

- `id`, `name`, `summary`: shown in the plugins popover
- `lanes`: check lanes to pull out of ci into their own chip
- `redactionTerms`: extra words Redact for Screenshots hides
- `refreshed(_:details:)`: runs after every sync, and once at launch with cached rows
- `seed(_:)`: defaults for a row's tags the first time it's seen
- `isWorking(on:)`, `attention(for:)`: quiet a row, or add a reason it needs you (a highlighted step, after the built-in ones)
- `accessory(for:)`: replaces the hammer button
- `issueDetail(for:)`: fills the issue column
- `toolbar()`: a header button

Plugins keep per-row state in the annotation with `date(_:)` and `setDate(_:for:)`, and their own files under `Storage.directory`.

## Check lanes

To share lanes without building a plugin, send a JSON file like the one below. In **Settings › Workflow › Import Check Lanes…**, choose the file and review the matching rules, hidden lanes, fallback links and replacements. Cancel leaves your settings unchanged. Import saves the lanes locally and refreshes the board. Importing the same `id` again updates that lane without removing others.

Only import rules you trust. They apply across repositories and can change when Pull List reports a PR as ready. They don't change GitHub's merge rules.

A lane matches checks by a case-insensitive substring of their name, takes them out of the ci rollup, and shows them as their own chip. Plugins can declare lanes, or you can add your own in `~/Library/Application Support/PullList/lanes.json`. A lane there with the same `id` as a plugin's replaces it.

```json
[
  {
    "id": "deploy",
    "label": "deploy",
    "match": "deploy-approval",
    "link": "https://example.com/{owner}/{repo}/approvals/{number}",
    "passingTint": "teal",
    "actionHint": "approve the deploy",
    "openHint": "open the approval",
    "redact": ["deploy"]
  }
]
```

Only `id`, `label` and `match` are required. Use a unique ID for each lane in the file. `link` is an HTTP or HTTPS fallback used when the check doesn't carry its own URL. `passingSymbol`, `pendingSymbol` and `failingSymbol` take SF Symbol names. Set `"hidden": true` to take matching checks out of CI without showing a chip.
