import Foundation
import Testing
@testable import PullListCore

struct AgentPromptTests {
    private func pullRequest(_ repo: String, base: String, head: String, draft: Bool = true,
                             checks: CheckState = .none, sha: String? = nil) -> WorkItem {
        WorkItem(
            id: repo, kind: .pullRequest, number: 7, title: "Example", repo: repo,
            url: "https://github.com/\(repo)/pull/7", isDraft: draft, updatedAt: .distantPast,
            checks: checks, review: .none, copilot: .absent, lastFeedbackAt: nil, mergeable: nil,
            lanes: [:], queueState: nil, queuePosition: nil, headOid: sha, checksDeferred: false,
            headCommittedAt: nil, copilotReviewedAt: nil, relations: [], baseRef: base, headRef: head
        )
    }

    @Test @MainActor func webTextFollowsTheNextRoundRatherThanTheLastRun() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("codespace", forKey: AgentDispatch.environmentKey(.autofix))
        defaults.set("cli", forKey: AgentDispatch.environmentKey(.fixhelp))
        var pr = pullRequest("team/tool", base: "main", head: "feature")
        pr.isCrossRepository = false
        let state = AppState(previewItems: [pr], previewDefaults: defaults)
        var draft = PoolDraft()
        draft.scope = "team"
        draft.source = "team/dev"
        draft.agents = true
        draft.neverFallBack = true
        state.codespaces.save([try draft.pool()])
        state.agentRuns[pr.key] = AgentRun(phase: .done, kind: .autofix, repo: pr.repo, headRef: "feature",
            baseRef: "main", prompt: "", startedAt: .now, updatedAt: .now,
            issues: [AgentIssue(id: 1, title: "Fixed", description: "", status: .complete)])
        let item = try #require(state.webItem(key: pr.key))
        #expect(WebPages.detail(item).contains("name=\"t_1\""))
        #expect(!item.notesEditable)
        var ready = pullRequest(pr.repo, base: "main", head: "feature", draft: false)
        ready.isCrossRepository = false
        state.pullRequests = [ready]
        let changed = try #require(state.webItem(key: pr.key))
        #expect(changed.askAutofix)
        #expect(!WebPages.detail(changed).contains("name=\"t_1\""))
        #expect(state.panelFromWeb(key: pr.key, fields: ["cmd": "nextRound", "t_1": "Revise"]) == "/?refused=text")
        #expect(state.panelFromWeb(key: pr.key, fields: ["cmd": "approve:1"]) != nil)
        #expect(state.agentRuns[pr.key]?.approvedIssues == [1])
        state.agentRuns[pr.key] = blockedRun(ready, kind: .fixhelp)
        state.pullRequests = [pr]
        #expect(state.panelFromWeb(key: pr.key, fields: ["cmd": "nextRound", "notes": "Revise"]) == "/?refused=text")
    }

    @Test func failingChecksReachFixRoundsEvenWithCustomPromptsAndPartialLogs() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var pr = pullRequest("team/tool", base: "main", head: "feature", checks: .failure, sha: "abc123")
        pr.baseOid = "base456"
        pr.failingChecks = ["Check mocks and gofmt", "lint"]
        let logs = ["Check mocks and gofmt": " M cli/{head}.go\n##[error]unformatted Go files", "old": "obsolete output"]
        for kind in [AgentKind.autofix, .fixhelp] {
            defaults.set("Inspect {head}", forKey: AgentPrompt.key(kind))
            for round in [nil, "Prior findings"] {
                let prompt = AgentPrompt.render(for: pr, kind: kind, lastRound: round, failureLogs: logs,
                                                relatedCI: ["lint: incident-42"], defaults: defaults)
                #expect(prompt.contains("Inspect feature"))
                #expect(prompt.contains("abc123"))
                #expect(prompt.contains("base456"))
                #expect(prompt.contains("incident-42") && prompt.contains("independently verifying"))
                #expect(prompt.contains("Report unrelated CI only in \"ci\""))
                #expect(prompt.contains("Only fix or propose CI changes for regressions"))
                #expect(prompt.contains(#"Check "Check mocks and gofmt": " M cli/{head}.go\n##[error]unformatted Go files""#))
                #expect(prompt.contains(#"Check "lint": Log unavailable."#))
                #expect(!prompt.contains("obsolete output"))
                #expect(prompt.hasSuffix(AgentPrompt.contract))
            }
        }
        #expect(!AgentPrompt.render(for: pr, kind: .plan, failureLogs: logs, defaults: defaults).contains("unformatted Go files"))
        let green = pullRequest("team/tool", base: "main", head: "feature", checks: .success)
        #expect(!AgentPrompt.render(for: green, kind: .autofix, failureLogs: logs, defaults: defaults).contains("CI failures from Pull List"))
    }

    @Test func jobExcerptKeepsTheFailureRatherThanPostJobCleanup() async throws {
        let run = try JSONDecoder().decode(GitHubClient.CheckRunPage.Run.self, from: Data("""
        {"id":42,"name":"format","app":{"slug":"github-actions"},"status":"completed","conclusion":"failure",
         "html_url":"https://github.com/team/tool/actions/runs/1/job/42"}
        """.utf8))
        let detail = await GitHubClient.failureDetail(run) { id in
            #expect(id == 42)
            let log = String(repeating: "build noise\n", count: 500)
                + "2026-01-02T00:00:00.000Z  M cli/alerts.go\n\u{1B}[31m##[error]unformatted files\u{1B}[0m\n"
                + String(repeating: "Post job cleanup.\n", count: 500)
            return Data(log.utf8)
        }
        #expect(detail.contains("/job/42"))
        #expect(detail.contains(" M cli/alerts.go\n##[error]unformatted files"))
        #expect(!detail.contains("cleanup") && !detail.contains("2026-01-02") && !detail.contains("\u{1B}"))
        #expect(detail.utf8.count < 4_500)
    }

    @Test func inaccessibleLogsKeepCheckOutputAndPassingRetriesSkipLogs() async throws {
        let page = try JSONDecoder().decode(GitHubClient.CheckRunPage.self, from: Data("""
        {"check_runs":[
          {"id":1,"name":"build","app":{"slug":"github-actions"},"status":"completed","conclusion":"failure",
           "output":{"summary":"Compile failed"}},
          {"id":2,"name":"build","app":{"slug":"github-actions"},"status":"completed","conclusion":"success"}
        ]}
        """.utf8))
        let failed = await GitHubClient.failureDetail(page.check_runs[0]) { _ in throw URLError(.noPermissionsToReadFile) }
        #expect(failed.contains("Job log unavailable") && failed.contains("Compile failed"))
        let passed = await GitHubClient.failureDetail(page.check_runs[1]) { _ in
            Issue.record("Shouldn't fetch stale failure logs")
            return Data()
        }
        #expect(passed.contains("success"))
    }

    @Test func generalInstructionsCanBeReplacedClearedAndRestoredIndependently() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pr = pullRequest("team/tool", base: "release/2", head: "fix/output")
        defaults.set("Build {repo} from {plan}", forKey: AgentPrompt.buildKey)
        func render() -> String {
            AgentPrompt.render(for: pr, kind: .build, plan: "the agreed steps", defaults: defaults)
        }

        let build = "Build team/tool from the agreed steps\n\n" + AgentPrompt.buildContract
        let original = render()
        #expect(original == AgentPrompt.defaultGeneralPrompt + "\n\n" + build)
        #expect(defaults.object(forKey: AgentPrompt.generalKey) == nil)

        defaults.set("Target {base}", forKey: AgentPrompt.generalKey)
        #expect(render() == "Target release/2\n\n" + build)
        defaults.set("", forKey: AgentPrompt.generalKey)
        #expect(render() == build)
        defaults.removeObject(forKey: AgentPrompt.generalKey)
        #expect(render() == original)
        #expect(!AgentPrompt.render(for: pr, kind: .adr, defaults: defaults).contains("featureFlags"))
        for kind in [AgentKind.fixhelp, .autofix] {
            defaults.set("Inspect {url}", forKey: AgentPrompt.key(kind))
            let fix = AgentPrompt.render(for: pr, kind: kind, flags: ["current_gate"], defaults: defaults)
            #expect(fix.contains("current_gate"))
            #expect(fix.contains("featureFlags"))
            #expect(fix.contains("Inspect \(pr.url)"))
            #expect(!fix.contains("GitHub's stack metadata"))
        }
    }

    @Test func defaultsUseRepositoryContextAndActualBase() throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let pr = pullRequest("team/tool", base: "release/2", head: "fix/output")
        for kind in AgentKind.allCases where kind != .focus {
            let prompt = AgentPrompt.render(for: pr, kind: kind, defaults: defaults)
            #expect(prompt.hasPrefix(AgentPrompt.defaultGeneralPrompt + "\n\n"))
            #expect(prompt.contains(pr.url))
            #expect(!prompt.contains("github/"))
        }

        let plan = AgentPrompt.render(for: pr, kind: .plan, defaults: defaults)
        #expect(plan.contains("configured checkouts"))
        #expect(plan.hasSuffix(AgentPrompt.planContract))

        let test = AgentPrompt.renderTest(for: pr, codespace: "test-box", stack: [], defaults: defaults)
        #expect(test.contains("base (release/2)"))
        #expect(test.contains("head (fix/output)"))
        #expect(test.contains("assigned Codespace test-box"))
        #expect(!test.contains("gh workflow run"))
        #expect(test.contains("leave the PR description untouched"))
        #expect(test.contains("isolated worktrees"))
        #expect(test.contains("never stop a previously running Codespace"))
        #expect(test.hasSuffix(AgentPrompt.testContract))
    }

    @Test func pullListTestsUseHostedMacsEvenWithSavedPromptsAndMixedStacks() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let board = pullRequest("BrittanyEmlaw/Pull-List", base: "main", head: "refresh")
        let other = pullRequest("brittanyemlaw/tool", base: "main", head: "fix")
        let single = AgentPrompt.renderTest(for: board, codespace: "test-box", stack: [], defaults: defaults)
        #expect(single.contains("gh workflow run test.yml -R brittanyemlaw/pull-list --ref main"))
        #expect(single.contains("baseRefOid,headRefOid"))
        #expect(single.contains("macOS and web app screenshots"))
        #expect(single.hasSuffix(AgentPrompt.testContract))

        defaults.set("Check refresh in {codespace}", forKey: AgentPrompt.testKey)
        let mixed = AgentPrompt.renderTest(for: other, codespace: "test-box", stack: [other, board], defaults: defaults)
        #expect(mixed.contains("Check refresh in test-box"))
        #expect(mixed.contains("For brittanyemlaw/pull-list only"))
        #expect(mixed.contains("gh run view RUN_ID"))
        #expect(mixed.hasSuffix(AgentPrompt.stackTestContract))
    }

    @Test func planReviewShowsSummaryAndQuestionsBeforeDetails() throws {
        let row = WebRow(key: "team/tool#7", repo: "team/tool", number: 7, title: "Example", url: "https://github.com/team/tool/issues/7",
                         emoji: "", isIssue: true, priority: "", pill: nil, needsYou: false, lanes: [])
        func review(_ response: String) throws -> String {
            let plan = try #require(AgentPrompt.parsePlan(response))
            let run = AgentRun(phase: .done, kind: .plan, repo: row.repo, headRef: "", baseRef: "main",
                               prompt: "", startedAt: .now, updatedAt: .now, planStatus: plan.status, planState: plan.state)
            return WebPages.detail(WebItem(row: row, menu: [], notes: "", run: run, test: nil, chat: nil,
                                           canRunAgent: true, buildDisabled: false, pane: .agent, canChat: false))
        }

        func expectOrder(_ html: String, _ parts: [String]) throws {
            var remaining = html[...]
            for part in parts {
                let match = try #require(remaining.range(of: part), "Expected \(part) next")
                remaining = remaining[match.upperBound...]
            }
        }

        let html = try review(#"""
        {"planStatus":"complete with questions","path":"build","pathReason":"Small change.",
         "summary":"Reuse the cache & refresh it.","goal":"Reduce requests.","assessment":"Too many misses.",
         "plan":["Cache results."],"sources":["Cache.swift"],
         "questions":[{"id":"ttl","question":"How long?"},{"id":"scope","question":"Which cache?","answer":"Local."}]}
        """#)
        try expectOrder(html, [
            "Path: Build", "<h3>Summary</h3>", "Reuse the cache &amp; refresh it.",
            "<h3>Questions (1 open)</h3>", "How long?", "Explain Simpler", "name=\"a_ttl\"",
            "Which cache?", "Local.", "name=\"a_scope\"", "<h3>Why Build</h3>", "Small change.",
            "<h3>Goal</h3>", "<h3>Assessment</h3>", "<h3>Plan</h3>", "<h3>Sources</h3>"
        ])
        #expect(!html.contains("name=\"x_scope\""))

        let legacy = try review(#"{"planStatus":"needs work","questions":["How long?"],"goal":"Reduce requests."}"#)
        #expect(!legacy.contains("<h3>Summary</h3>"))
        try expectOrder(legacy, ["How long?", "<h3>Goal</h3>", "Reduce requests."])
        let settled = try review(#"{"planStatus":"complete","summary":"Cache results.","questions":[],"goal":"Reduce requests."}"#)
        #expect(!settled.contains("<h3>Questions"))
        try expectOrder(settled, ["Cache results.", "<h3>Goal</h3>"])
        let blank = try review(#"{"planStatus":"needs work","summary":"  \n"}"#)
        #expect(!blank.contains("<h3>Summary</h3>"))
    }

    @Test func stackKeepsCustomInstructionsAndAddsPerPRContextAndSafeguards() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("Context: {repo}", forKey: AgentPrompt.generalKey)
        defaults.set("Run {head} against {base} in {codespace}", forKey: AgentPrompt.testKey)
        let pr = pullRequest("team/tool", base: "release/2", head: "fix/output")
        let other = pullRequest("team/lib", base: "stable", head: "format")
        let prompt = AgentPrompt.renderTest(for: pr, codespace: "test-box", stack: [pr, other], alreadyRunning: true, defaults: defaults)

        #expect(prompt.contains("Context: team/tool\n\nRun fix/output against release/2 in test-box"))
        #expect(prompt.contains("\(pr.key) \(pr.url) (base release/2, branch fix/output"))
        #expect(prompt.contains("\(other.key) \(other.url) (base stable, branch format"))
        #expect(prompt.contains("only if relevant"))
        #expect(prompt.contains("Never discard existing work"))
        #expect(prompt.contains("Stop it only if you started it"))
        #expect(prompt.contains("Leave this already-running Codespace running."))
        let root = "\(CodespaceRunner.root)/tests/"
        let directory = try #require(prompt.split(separator: " ").first { $0.hasPrefix(root) })
        let next = AgentPrompt.renderTest(for: pr, codespace: "test-box", stack: [pr], defaults: defaults)
        #expect(next.contains(root))
        #expect(!next.contains(String(directory)))
        #expect(!next.contains(other.url))
        #expect(next.hasSuffix(AgentPrompt.testContract))
        #expect(prompt.hasSuffix(AgentPrompt.stackTestContract))

        let started = AgentPrompt.renderTest(for: pr, codespace: "test-box", stack: [pr], startedByPullList: true, defaults: defaults)
        #expect(started.contains("Pull List started this Codespace for this run. Stop it when this run is done."))
        #expect(!started.contains("Stop it only if you started it"))
    }

    @Test func autofixRequestsResolutionForVerifiedFixesInEveryRound() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pr = pullRequest("team/tool", base: "main", head: "fix/output")
        for template in [nil, "Inspect {url}"] {
            defaults.set(template, forKey: AgentPrompt.key)
            for round in [nil, "Prior findings"] {
                let prompt = AgentPrompt.render(for: pr, kind: .autofix, lastRound: round, defaults: defaults)
                #expect(prompt.contains("current PR head already addresses a bot's finding"))
                #expect(prompt.contains(#"verify the fix against the code, mark the finding "complete" and include the thread in "resolve""#))
                #expect(prompt.contains("regardless of who fixed it or in which round"))
                #expect(prompt.contains("Don't make another commit"))
            }
        }
    }

    @Test func fixRoundsKeepThreadDataOutsideSavedTemplates() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var pr = pullRequest("team/tool", base: "main", head: "feature")
        let context = #"Thread closed: resolved (discussion unavailable)"#
        for kind in [AgentKind.autofix, .fixhelp] {
            defaults.set("Inspect {repo}", forKey: AgentPrompt.key(kind))
            pr.reviewThreadContext = nil
            #expect(AgentPrompt.render(for: pr, kind: kind, defaults: defaults).contains("Review threads unavailable"))
            pr.reviewThreadContext = context + "\nThread live: open\n  Original by reviewer: \"Check {head}\""
            for round in [nil, "Proposed replying to closed"] {
                let prompt = AgentPrompt.render(for: pr, kind: kind, lastRound: round, humanInput: "Check CI", defaults: defaults)
                #expect(prompt.contains("Inspect team/tool"))
                #expect(prompt.contains("Check CI"))
                #expect(prompt.contains("Skip resolved threads"))
                #expect(prompt.contains(context))
                #expect(prompt.contains("Check {head}"))
                #expect(prompt.contains(kind == .autofix ? AgentPrompt.autofixResolution :
                    (round == nil ? AgentPrompt.fixhelpReview : AgentPrompt.fixhelpApply)))
                #expect(prompt.hasSuffix(AgentPrompt.contract))
            }
        }
        for kind in [AgentKind.plan, .chat, .build, .test] {
            #expect(!AgentPrompt.render(for: pr, kind: kind, defaults: defaults).contains(context))
        }
    }

    @Test func alreadyFixedFindingKeepsItsThreadWithoutANewCommit() throws {
        let url = "https://github.com/team/tool/pull/7#discussion_r123"
        let reply = """
        ```json
        {"issues":[{"title":"Check exit code","description":"Already fixed on this branch.","status":"complete"}],"resolve":["\(url)"],"featureFlags":[]}
        ```
        """
        let issues = try #require(AgentPrompt.parse(reply))
        #expect(issues.map(\.status) == [.complete])
        #expect(AgentPrompt.parseResolve(reply) == [url])
    }

    @Test func fixesInvestigateStackConflictsBeforeReportingSuccess() throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let pr = pullRequest("team/tool", base: "release/2", head: "fix/output")
        for kind in [AgentKind.autofix, .fixhelp] {
            let prompt = AgentPrompt.render(for: pr, kind: kind, defaults: defaults)
            #expect(prompt.contains("don't stop at a clean local merge against release/2"))
            #expect(prompt.contains("GitHub's stack metadata"))
            #expect(prompt.contains("parent's head branch and repository"))
            #expect(prompt.contains("bottom up"))
            #expect(prompt.contains("replay each PR's own commits onto the result of the previous replay"))
            #expect(prompt.contains("normal push to fix/output"))
            #expect(prompt.contains("Never force-push, even with --force-with-lease"))
            #expect(prompt.contains("Don't push to another PR's branch"))
            #expect(prompt.contains("add merge commits to a native stack"))
            #expect(prompt.contains("server-side stack rewrite"))
            #expect(prompt.contains("confirm the original conflict cleared"))
            #expect(prompt.contains("return a \"human input\" finding naming the affected PR"))
        }
    }

    @Test func fixesIncludeAllTriggersAndRespectApprovalRounds() throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let pr = pullRequest("team/tool", base: "release/2", head: "fix/output")
        for kind in [AgentKind.autofix, .fixhelp] {
            let prompt = AgentPrompt.render(for: pr, kind: kind, humanInput: "Check the exit code", notes: "Keep compatibility", defaults: defaults)
            for item in ["people", "Copilot", "required CI", "merge conflicts", "release/2", "test findings", "Check the exit code", "Keep compatibility"] {
                #expect(prompt.contains(item))
            }
            #expect(prompt.contains(AgentPrompt.fixhelpReview) == (kind == .fixhelp))
            #expect(prompt.contains(AgentPrompt.autofixResolution) == (kind == .autofix))
            #expect(prompt.hasSuffix(AgentPrompt.contract))
        }
        let followUp = AgentPrompt.render(for: pr, kind: .fixhelp, lastRound: "Prior proposals", humanInput: "Accept the first", defaults: defaults)
        #expect(followUp.contains("Prior proposals"))
        #expect(followUp.contains("Accept the first"))
        #expect(followUp.contains(AgentPrompt.fixhelpApply))
        #expect(!followUp.contains(AgentPrompt.autofixResolution))
        #expect(!followUp.contains(AgentPrompt.fixhelpReview))
        #expect(followUp.hasSuffix(AgentPrompt.contract))
    }
}
