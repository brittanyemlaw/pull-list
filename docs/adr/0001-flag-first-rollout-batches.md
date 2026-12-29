# 0001. Track rollout by flag and advance by batch

## Status

Proposed for [#61](https://github.com/brittanyemlaw/pull-list/issues/61). This records the planning answers and proposes a design for review, not authorization to implement it.

## Context

[#19](https://github.com/brittanyemlaw/pull-list/pull/19) added flag reports from Build and Autofix. [#20](https://github.com/brittanyemlaw/pull-list/pull/20) added the single rollout checklist. [The follow-up to #12](https://github.com/brittanyemlaw/pull-list/issues/12#issuecomment-8197922734) left multiple batches, monitoring and cleanup to #61.

Today, [Rollout.swift](../../Sources/PullListCore/Rollout.swift) stores reports by account and PR, including across repositories and merges. `rolloutRows` groups them by issue and highlights shared flags. `RolloutFlags` distinguishes a missing report from an explicit empty list. [AppState](../../Sources/PullListCore/AppState.swift) uses the issue's saved `batchTitle` as a membership marker, not a batch identity. There's nowhere to record progress or cleanup for a flag shared by several issues.

The [board query](../../Sources/PullListCore/GitHubClient.swift) fetches open PRs you authored or were assigned and open issues assigned to you. It looks at the last 40 connection and cross-reference events per issue. That's useful for finding merged work, but can't reliably tell Watch what shipped, especially for a teammate's PR with no issue.

## Decision

**A batch is the unit of advancement. A flag is the unit of progress and cleanup.** Issues explain the work; verified merged PRs identify what to monitor. Pull List records rollout decisions. It neither changes production flags nor infers their state from deployments.

### Membership and progress

Keep named batches locally on the Mac, scoped to the GitHub account, with stable identities independent of their names. Migrate the current checklist to a default batch without losing PR reports. On Mac and paired web, users can create, rename and close batches and move issues between them. An issue belongs to at most one active batch. Closing a batch stops its watch and releases its members without closing GitHub issues.

Use Build reports and known issue links to find candidate PRs. Verify merges with GitHub and retain the merged PR references independently of board filters and refresh limits. Accept any accessible merged PR by URL, even without an issue. Users can supply or correct flag information for work outside Build.

Show each flag once per batch across repositories, alongside its PRs, issues and any other active batches using it. Keep missing reports visible even when other PRs reported flags. An explicit empty list means that PR needs no flags.

Record any percentage from 0 to 100 per flag, including decreases after a rollback. Users advance the batch manually; flags need not match or follow a target sequence. For example, one flag can be at 10% while another is at 75%. Even when all read 100%, require a person to confirm full rollout before the final health check.

### Watch

The Mac schedules each batch independently while Pull List is running and the Mac is awake. Default to two hours, checking every ten minutes. Users can stop, extend or restart one watch without affecting others. Respect runner capacity, never overlap checks for the same batch, discard superseded results and show interrupted or expired coverage.

Reuse [agent settings and Focus highlighting](../../README.md#copilot-focus), not Focus's tool-free execution. The existing [read-only CLI policy](../../Sources/PullListCore/CLIRunner.swift) covers file and PR reads, not general telemetry. Give Watch a separate, enforced read-only tool policy. Configure its environment (Mac or Codespace), model and prompt through agent settings. Keep [paired-web restrictions](../../Sources/PullListCore/WebPolicy.swift): no free-text agent instructions from a browser when execution can reach the Mac, including by fallback.

Give Watch the merged PRs, repositories, flags and current progress. Let it choose relevant deployment pipelines, metrics and logs within its allowed tools. The custom prompt can guide discovery, not grant permissions. Report what was checked, what couldn't be checked and links to evidence.

Keep healthy results quiet. Highlight the batch on Mac and web for a stalled or failed deployment, a regression or missing evidence. Distinguish a monitoring failure from a production problem. Show the affected work, last successful check and evidence links on one screen.

### Cleanup and closure

1. **Establish health.** Resolve all missing flag reports. Require a fresh, healthy check after full rollout is confirmed. A healthy check from an earlier stage doesn't count. If there are genuinely no metrics to check, require explicit human health sign-off. That exception cannot waive a failed or inaccessible check. Changes to rollout targets, flags or reported progress invalidate prior approvals and results.
2. **Check shared flags individually.** If batches A and B share a flag, both must independently meet the cleanup requirements before removing it. Show which batch is blocking removal. A can still clean up its unrelated flags. Link the shared cleanup PRs to both batches.
3. **Clean up flags.** Preview eligible flags and repositories. Only this explicit action starts a write-capable cleanup agent. Reuse Build's draft PR workflow, show the PRs on the board and track them separately from the original changes for every affected flag and repository. Reuse existing cleanup work on retry. Omit automatic issue-closing keywords.
4. **Close issues.** Verify cleanup merges directly with GitHub. Record partial completion per flag, but offer this action only after all required cleanup PRs have merged or the user has confirmed that the batch needs no cleanup. Preview the issues and retain failures for retry. A PR-only batch skips this step. Closing the batch remains a separate action.

## Considered options

| Alternative | Tradeoff |
| --- | --- |
| Keep issue rows and rediscover PRs from the board | Reuses the checklist, but duplicates shared progress and misses standalone or older merges. Retaining PRs requires verification and storage. |
| Enforce percentage milestones or advance flags separately | Fixed targets simplify comparison but don't fit arbitrary ramps and rollbacks. Separate stages per flag lose the batch-wide decision to proceed. Manual entry depends on the operator. |
| Require shared work in one batch or build a coordination workflow | One batch simplifies ownership but ties independent releases together. A separate workflow adds complexity for an edge case. A per-flag hold limits the delay to the shared removal. |
| Configure every telemetry source up front | Explicit mappings are predictable but require another configuration system. Agent discovery is more flexible, provided missing evidence stays visible and blocks cleanup. |
| Run a scheduler outside the app | Continuous coverage would survive sleep or app exit but requires an independent service. Mac scheduling accepts visible gaps instead. |
| Treat silence as healthy or always require metrics | Silence can hide lost access; mandatory metrics strand work without instrumentation. Human sign-off covers only the latter case. |

## Consequences

The same rollout can span repositories without requiring an issue per PR. Pull List must retain account-specific membership, evidence and cleanup history beyond board refreshes. Partial merges and shared flags can delay issue closure even after most cleanup has landed.

The default window costs roughly 12 scheduled checks per active batch, plus an initial check if run immediately. Codespace runs can start stopped machines, incur charges and compete with other agent work. A watch is not continuous monitoring.

## Open questions

Planning settled the product questions. Two implementation assumptions remain unverified:

- Which deployment, metric and log evidence can the configured runner actually retrieve under the read-only policy? Verify against a known deployment before relying on Watch for cleanup.
- How many batches run concurrently, how many flags do they contain and how long do rollouts last? There is no usage baseline yet for sizing runner capacity or estimating typical cost.

## Candidate sub-issues

Keep #61 as the umbrella. After agreement, split the work into independently reviewable changes:

1. Migrate the checklist and add named, account-scoped batches with flag rows on Mac and paired web.
2. Retain verified merged PRs, support standalone URLs and allow flag corrections.
3. Record percentages, rollbacks, manual stages and full-rollout confirmation.
4. Add read-only Watch, independent scheduling, coverage status and evidence summaries. This can proceed alongside progress tracking once merged PRs are available.
5. Combine progress and Watch results to gate cleanup, including human sign-off and invalidation.
6. Preview and create draft cleanup PRs, handle shared flags and make retries safe.
7. Verify cleanup merges and offer explicit, retryable issue closure.

Extend [rollout tests](../../Tests/PullListCoreTests/RolloutTests.swift) and [Mac/web fixtures](../../Tests/PullListCoreTests/BoardScreenshotTests.swift) with each change. Run the [hosted Mac workflow](../../.github/workflows/test.yml) on each PR. Exercise paired-device actions directly; screenshots alone cannot verify them.
