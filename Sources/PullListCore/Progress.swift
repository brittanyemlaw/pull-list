import Foundation

struct Step: Equatable {
    enum Pill: Equatable {
        case checks
        case review
        case copilot
        case conflicts
        case agent
        case elsewhere
        case chat
    }

    enum Action: String, Equatable, Sendable {
        case rerunChecks
        case autofix
        case requestCopilot
        case openPR
        case markReviewRequested
        case batchForRollout
        case unbatchForRollout
        case approveWorkflows
        case testCodespace
        case fixTest
        case skipTest
        case plan
        case build
    }

    let id: String
    let reason: String
    let pill: Pill?
    var action: Action?
    var engage: Bool
    var auto: Bool
    var feedback: Set<String> = []

    var commentLabel: String? {
        guard action == .autofix, !feedback.isEmpty else { return nil }
        return "\(feedback.count) comment\(feedback.count == 1 ? "" : "s")"
    }

    func autoStamp(for pr: WorkItem) -> String {
        if pill == .checks, let revision = pr.ciRevision {
            let checks = revision.checks.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }
            return "\(id)@\(revision.baseRef):\(revision.base):\(revision.head):\(checks.joined(separator: ","))"
        }
        let marker = pr.isDraft || feedback.isEmpty ? pr.progressMarker : feedback.sorted().joined(separator: ",")
        return "\(id)@\(marker)"
    }

    static func you(_ id: String, _ reason: String, pill: Pill? = nil, action: Action? = nil) -> Step {
        Step(id: id, reason: reason, pill: pill, action: action, engage: true, auto: false)
    }

    static func click(_ id: String, _ reason: String, pill: Pill?, action: Action) -> Step {
        Step(id: id, reason: reason, pill: pill, action: action, engage: false, auto: true)
    }

    static func button(_ id: String, _ reason: String, pill: Pill?, action: Action) -> Step {
        Step(id: id, reason: reason, pill: pill, action: action, engage: false, auto: false)
    }

    static func waiting(_ id: String, _ reason: String, pill: Pill? = nil) -> Step {
        Step(id: id, reason: reason, pill: pill, action: nil, engage: false, auto: false)
    }
}

struct ProgressInput {
    let pr: WorkItem
    let review: ReviewDisplay
    var workflow = WorkflowPreferences()
    var run: AgentRun?
    var agentsAllowed = true
    var buildDisabled = false
    var autofixCapped = false
    var working = false
    var elsewhere = false
    var blocked = false
    var batchedForRollout = false
    var test: CodespaceTest?
    var chat: ChatThread?
    var testable = false
    var unseenFeedback = false
    var pendingFeedback: Set<String> = []
    var extra: String?
    var planApproved: Bool { run?.planApproved == true }
}

enum Progression {
    static let autofixCap = 3

    static func current(_ input: ProgressInput) -> Step? {
        steps(input).first
    }

    static func step(for pill: Step.Pill, _ input: ProgressInput) -> Step? {
        steps(input).first { $0.pill == pill }
    }

    static func steps(_ input: ProgressInput) -> [Step] {
        let elsewhere: [Step] = input.blocked
            ? [.waiting("blocked", "marked blocked", pill: .elsewhere)]
            : input.elsewhere ? [.waiting("working-elsewhere", "you're working on this elsewhere", pill: .elsewhere)] : []
        var talk: [Step] = []
        if let chat = input.chat {
            if chat.isRunning {
                talk.append(.waiting("answering", "copilot is answering your question", pill: .chat))
            } else if chat.awaitingDone {
                talk.append(.you("answered", "copilot answered your question", pill: .chat))
            }
        }
        let raw = talk + elsewhere + (input.pr.isIssue ? issueSteps(input) : pullSteps(input))
        return raw.map { settle($0, input) }
    }

    private static func settle(_ step: Step, _ input: ProgressInput) -> Step {
        let agentic = step.action == .autofix || step.action == .fixTest
        guard agentic || step.action == .plan else { return step }
        if !input.agentsAllowed {
            return step.action == .plan ? step : .you(step.id, step.reason, pill: step.pill)
        }
        if agentic, step.auto, input.autofixCapped {
            var capped = Step.you(step.id, "\(step.reason). auto stopped after \(autofixCap) autofix runs in a row", pill: step.pill, action: step.action)
            capped.feedback = step.feedback
            return capped
        }
        return step
    }

    private static func pullSteps(_ input: ProgressInput) -> [Step] {
        let pr = input.pr
        var steps: [Step] = []

        if let run = input.run, run.kind != .plan {
            if run.isActive { steps.append(.waiting("autofix-running", "autofix is running", pill: .agent)) }
        }

        switch pr.shipState {
        case .shipping, .queued: steps.append(.waiting("merge-queue", "in the merge queue"))
        case .stuck: steps.append(.you("queue-blocked", "merge queue is blocked"))
        default: break
        }

        if input.working { steps.append(.waiting("working", "you're working on it")) }

        if let run = input.run, run.kind != .plan, !run.isActive {
            if run.phase == .failed { steps.append(.you("autofix-failed", "autofix run failed", pill: .agent)) }
            if run.needsYou {
                steps.append(.you("autofix-needs-you", "autofix needs you", pill: .agent))
            } else if run.blocked(on: pr) {
                steps.append(.waiting("agent-blocked", "waiting on an external dependency", pill: .agent))
            }
        }

        if pr.mergeable == "CONFLICTING" {
            steps.append(.click("conflicts", "conflicts to resolve", pill: .conflicts, action: .autofix))
        }

        if !(pr.pendingWorkflowRuns ?? []).isEmpty {
            steps.append(.you("workflows-awaiting-approval", "workflows are waiting for your approval to run", pill: .checks, action: .approveWorkflows))
        }

        if (pr.checks == .failure || pr.checks == .error) && !pr.onlyUnrelatedFailures && !pr.needsCIInvestigation {
            if pr.canRerunChecks {
                steps.append(.click("ci-failing", "ci failing", pill: .checks, action: .rerunChecks))
            } else {
                steps.append(.click("ci-failing-again", "ci still failing", pill: .checks, action: .autofix))
            }
        }

        let count = input.pendingFeedback.count
        if count > 0 {
            var step = Step.click("human-threads", "\(count) open review thread\(count == 1 ? "" : "s") from people", pill: .review, action: .autofix)
            step.feedback = input.pendingFeedback
            steps.append(step)
        }

        if input.review == .state(.changesRequested) {
            steps.append(.you("changes-requested", "changes requested", pill: .review))
        }

        if input.workflow.requestsCopilot && pr.canRequestCopilot {
            if pr.copilotStale {
                steps.append(.click("copilot-stale", "copilot review is stale", pill: .copilot, action: .requestCopilot))
            } else {
                steps.append(.click("copilot-absent", "no copilot review yet", pill: .copilot, action: .requestCopilot))
            }
        } else if pr.copilot == .running {
            steps.append(.waiting("copilot-running", "copilot review in progress", pill: .copilot))
        } else if pr.copilot.verdict?.wantsAction == true {
            steps.append(.click("copilot-findings", "copilot left open findings", pill: .copilot, action: .autofix))
        }

        if input.unseenFeedback { steps.append(.you("new-comments", "new comments")) }

        if input.testable, input.review == .draft || input.test != nil {
            let test = input.test
            let detail = test?.summary.map { ": \($0)" } ?? ""
            switch test?.status {
            case nil:
                steps.append(.click("test-codespace", "not tested in a codespace yet", pill: .review, action: .testCodespace))
            case .queued:
                steps.append(.waiting("test-queued", "waiting for a free codespace", pill: .review))
            case .running:
                steps.append(.waiting("testing", "testing in a codespace", pill: .review))
            case .failed:
                steps.append(.click("test-failed", "codespace test failed" + detail, pill: .review, action: .fixTest))
            case .passed where !(test?.problems ?? []).isEmpty:
                let count = test?.problems?.count ?? 0
                steps.append(.click("test-failed", "codespace test found \(count) problem\(count == 1 ? "" : "s")", pill: .review, action: .fixTest))
            case .blocked:
                steps.append(.you("test-blocked", "codespace test couldn't run" + detail, pill: .review, action: .testCodespace))
            case .interrupted:
                steps.append(.you("test-interrupted", "codespace test stopped before finishing", pill: .review, action: .testCodespace))
            case .passed, .skipped:
                break
            }
        }

        if pr.needsCIInvestigation {
            steps.append(.you("ci-unknown", "ci failure needs investigation", pill: .checks, action: .autofix))
        } else if pr.onlyUnrelatedFailures, pr.requiredChecks?.isEmpty != true {
            steps.append(.waiting("ci-external", pr.ciNotice ?? "waiting on CI", pill: .checks))
        }

        switch input.review {
        case .draft:
            steps.append(.you("draft", "draft: review it and mark it ready on github", pill: .review, action: .openPR))
        case .state(.reviewRequired):
            steps.append(.you("needs-reviewer", "nobody's been asked to review", pill: .review, action: .markReviewRequested))
        case .requested:
            steps.append(.waiting("review-requested", "waiting on reviewers", pill: .review))
        default:
            break
        }

        if pr.checks == .pending || pr.checks == .expected {
            steps.append(.waiting("ci-running", "ci running", pill: .checks))
        }

        if pr.shipState == .ready { steps.append(.you("ready", "ready to merge", pill: .review)) }
        if let extra = input.extra { steps.append(.you("plugin", extra)) }
        return steps
    }

    private static func issueSteps(_ input: ProgressInput) -> [Step] {
        var steps: [Step] = []
        let run = input.run?.kind == .plan ? input.run : nil

        if input.workflow.showsRollout(for: input.pr, batched: input.batchedForRollout) {
            if input.unseenFeedback { steps.append(.you("new-comments", "new comments")) }
            if input.batchedForRollout {
                steps.append(.button("batched", "batched for rollout", pill: .review, action: .unbatchForRollout))
            } else {
                steps.append(.you("merged", "merged, waiting to be batched for rollout", pill: .review, action: .batchForRollout))
            }
            return steps
        }

        if let run, run.isActive { steps.append(.waiting("planning", "planning", pill: .agent)) }
        if let run, run.buildStartedAt != nil, run.buildError == nil {
            let opened = run.buildTaskURL?.contains("/pull/") == true
            steps.append(.waiting(opened ? "built" : "building", opened ? "build opened a pull request" : "building", pill: .agent))
        }
        if input.working { steps.append(.waiting("working", "you're working on it")) }

        if let run, !run.isActive {
            if run.phase == .failed {
                steps.append(.you("plan-failed", "plan run failed", pill: .agent))
            } else if run.buildError != nil, !input.buildDisabled {
                steps.append(.you("build-failed", "build failed", pill: .agent))
            } else if run.phase == .done {
                let status = run.planStatus ?? .needsWork
                if status != .complete {
                    steps.append(.you("plan-needs-you", status.help, pill: .agent))
                } else if run.descriptionAccurate == false {
                    steps.append(.you("description-outdated", "issue description is out of date", pill: .agent))
                } else if !input.planApproved {
                    steps.append(.you("plan-unapproved", "review and approve the plan", pill: .agent))
                } else if run.buildStartedAt == nil, !input.buildDisabled, run.path.kind != nil {
                    steps.append(.you("plan-approved", "plan approved, ready to \(run.path.start)", pill: .agent, action: .build))
                }
            }
        }

        if input.unseenFeedback { steps.append(.you("new-comments", "new comments")) }

        if run == nil, input.agentsAllowed {
            steps.append(.button("unplanned", "not planned yet", pill: .agent, action: .plan))
        }
        return steps
    }
}
