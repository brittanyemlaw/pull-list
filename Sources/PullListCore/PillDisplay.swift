import Foundation

struct PillDisplay: Sendable, Equatable {
    enum Tint: String, Sendable {
        case red, orange, yellow, green, mint, cyan, teal, blue, indigo, purple, gray
    }

    static let progress = "progress"

    /// SF Symbol name, or `progress` for a spinner.
    let symbol: String
    let text: String
    let tint: Tint
    var dashed = false
    /// SF Symbol name.
    var trailing: String? = nil
    var perform: Step.Action? = nil
    var opensPR = false
    var opens: DetailSheet? = nil
    /// Secondary one-tap actions shown beside the pill.
    var extras: [PillDisplay] = []
    /// What kind of running work this pill shows, if any.
    var work: Work? = nil
    /// Running work shown as a second, compact pill alongside this one.
    var companion: PillDisplay? { companions.first }
    var companions: [PillDisplay] = []

    enum Work: String, Sendable { case test, agent, build, chat }

    static func blockedAgent(_ run: AgentRun) -> PillDisplay {
        PillDisplay(symbol: "pause.circle", text: "\(run.kind == .fixhelp ? "Fixhelp" : "Autofix"): blocked",
                    tint: .gray, trailing: "arrow.up.forward.app", opens: .agent)
    }

    static func rollout(batched: Bool) -> PillDisplay {
        batched
            ? PillDisplay(symbol: "shippingbox", text: "Batched for rollout", tint: .blue, perform: .unbatchForRollout)
            : PillDisplay(symbol: "arrow.triangle.merge", text: "merged", tint: .purple, dashed: true, perform: .batchForRollout)
    }

    static func copilot(_ pr: WorkItem, step: Step) -> PillDisplay {
        switch pr.copilot {
        case .absent:
            return PillDisplay(symbol: pr.copilot.symbol, text: pr.copilot.label, tint: .blue, dashed: true, perform: step.action)
        case .running:
            return PillDisplay(symbol: "sparkles", text: "copilot review pending", tint: .indigo)
        case .finished(let verdict):
            let tint = copilotTint(verdict)
            let text = pr.copilotStale ? "\(pr.copilot.label) · stale" : pr.copilot.label
            if step.action == .requestCopilot { return PillDisplay(symbol: "arrow.clockwise", text: text, tint: tint, dashed: true, perform: .requestCopilot) }
            if step.action == .autofix { return PillDisplay(symbol: verdict.symbol, text: text, tint: tint, dashed: true, trailing: "play.fill", perform: .autofix) }
            return PillDisplay(symbol: verdict.symbol, text: text, tint: tint)
        }
    }

    private static func copilotTint(_ verdict: CopilotVerdict) -> Tint {
        switch verdict {
        case .approved: return .green
        case .complete: return .cyan
        case .notes: return .yellow
        case .flagged: return .orange
        case .commented: return .gray
        case .resolved: return .mint
        }
    }
}

extension AppState {
    func pill(for item: WorkItem) -> PillDisplay? {
        guard var main = mainPill(for: item) else { return nil }
        let note = annotation(for: item)
        guard !note.workingElsewhere, note.priority != .blocked else { return main }
        if let extra = workingPills(for: item).first(where: { $0.work != main.work }) {
            main.companions = [extra]
        }
        return main
    }

    /// Compact pills for work running on an item right now, most worth knowing first.
    func workingPills(for pr: WorkItem) -> [PillDisplay] {
        var pills: [PillDisplay] = []
        if let test = codespaceTests[pr.key], test.status == .running || test.status == .queued {
            let text = test.status == .queued ? "test queued" : test.sessionAge.map { "testing · \($0)" } ?? "testing"
            pills.append(PillDisplay(symbol: test.status == .queued ? "hourglass" : PillDisplay.progress, text: text, tint: .teal, opens: .test, work: .test))
        }
        if let run = agentRuns[pr.key], run.isActive {
            let text = run.progress == AppState.preparingCodespace ? "initializing" : run.kind == .plan ? "planning" : (run.kind ?? .autofix).label
            pills.append(PillDisplay(symbol: PillDisplay.progress, text: text, tint: .indigo, opens: .agent, work: .agent))
        }
        if let run = agentRuns[pr.key], run.buildStartedAt != nil, run.buildError == nil, run.buildTaskURL?.contains("/pull/") != true {
            pills.append(PillDisplay(symbol: run.path.runningSymbol, text: run.path.running, tint: .indigo, work: .build))
        }
        if chats[pr.key]?.isRunning == true {
            pills.append(PillDisplay(symbol: PillDisplay.progress, text: "answering", tint: .teal, opens: .chat, work: .chat))
        }
        return pills
    }

    private func mainPill(for item: WorkItem) -> PillDisplay? {
        let pr = withPendingCopilot(item)
        let input = progressInput(for: pr)
        let steps = Progression.steps(input)
        let note = annotation(for: pr)
        if pr.isIssue { return issuePill(pr, steps: steps, note: note) }
        guard let step = steps.first(where: { $0.pill != nil }) else { return reviewPill(pr, step: nil) }
        switch step.pill {
        case .chat?: return chatPill(pr)
        case .elsewhere?: return parkedPill(note)
        case .agent?: return agentPill(pr)
        case .conflicts?:
            return step.action == .autofix
                ? PillDisplay(symbol: "wand.and.stars", text: "fix conflicts", tint: .red, dashed: true, trailing: "play.fill", perform: .autofix)
                : PillDisplay(symbol: ShipState.conflicts.symbol, text: ShipState.conflicts.label, tint: .red)
        case .checks?: return checksPill(pr, step: step)
        case .copilot?: return agentPill(pr) ?? .copilot(pr, step: step)
        case .review?, nil: return reviewPill(pr, step: step)
        }
    }

    private func chatPill(_ pr: WorkItem) -> PillDisplay {
        chats[pr.key]?.isRunning == true
            ? PillDisplay(symbol: PillDisplay.progress, text: "answering question", tint: .teal, opens: .chat, work: .chat)
            : PillDisplay(symbol: "bubble.left.and.text.bubble.right", text: "question answered", tint: .purple, dashed: true, trailing: "arrow.up.forward.app", opensPR: true, opens: .chat)
    }

    private func parkedPill(_ note: Annotation) -> PillDisplay {
        note.priority == .blocked ? PillDisplay(symbol: "nosign", text: "blocked", tint: .gray) : PillDisplay(symbol: "arrow.triangle.branch", text: "working elsewhere", tint: .gray)
    }

    private func agentPill(_ pr: WorkItem) -> PillDisplay? {
        guard let run = agentRuns[pr.key] else { return nil }
        let name = run.kind == .plan ? "plan" : (run.kind ?? .autofix).label
        switch run.phase {
        case .starting, .running:
            let text = run.progress == AppState.preparingCodespace ? AppState.preparingCodespace : run.kind == .plan ? "planning" : "\(name) running"
            return PillDisplay(symbol: PillDisplay.progress, text: text, tint: .indigo, opens: .agent, work: .agent)
        case .failed:
            return PillDisplay(symbol: "exclamationmark.octagon.fill", text: "\(name) failed", tint: .red, dashed: true, opens: .agent)
        case .done where run.kind != .plan && run.needsYou:
            return PillDisplay(symbol: "person.crop.circle.badge.exclamationmark", text: "\(name): \(run.openIssues.count) for you", tint: .purple, trailing: "arrow.up.forward.app", opens: .agent)
        case .done where run.blocked(on: pr):
            return .blockedAgent(run)
        case .done:
            return nil
        }
    }

    private func checksPill(_ pr: WorkItem, step: Step) -> PillDisplay {
        switch step.action {
        case .approveWorkflows?:
            return PillDisplay(symbol: "hand.raised", text: "approve workflows", tint: .purple, dashed: true, trailing: "arrow.up.forward", opensPR: true)
        case .rerunChecks? where queuedReruns[pr.key] != nil:
            return PillDisplay(symbol: "clock.arrow.circlepath", text: "rerun queued", tint: .yellow)
        case .rerunChecks?:
            return PillDisplay(symbol: "arrow.triangle.2.circlepath", text: pr.checks.label, tint: checkTint(pr.checks), dashed: true, perform: .rerunChecks)
        case .autofix?:
            return PillDisplay(symbol: pr.checks.symbol, text: checksText(pr), tint: checkTint(pr.checks), dashed: true, trailing: "play.fill", perform: .autofix)
        default:
            return PillDisplay(symbol: pr.checks.symbol, text: checksText(pr), tint: checkTint(pr.checks))
        }
    }

    private func checksText(_ pr: WorkItem) -> String {
        pr.checks == .success && pr.optionalChecksFailing == true ? "passing all required" : pr.checks.label
    }

    private func checkTint(_ state: CheckState) -> PillDisplay.Tint {
        switch state {
        case .success: return .green
        case .failure, .error: return .red
        case .pending, .expected: return .yellow
        case .none, .unknown: return .gray
        }
    }

    private func reviewPill(_ pr: WorkItem, step: Step?) -> PillDisplay {
        switch step?.id {
        case "test-codespace"?: return PillDisplay(symbol: "shippingbox", text: "test in codespace", tint: .teal, dashed: true, trailing: "play.fill", perform: .testCodespace)
        case "test-queued"?: return PillDisplay(symbol: "hourglass", text: "test queued", tint: .teal, opens: .test, work: .test)
        case "testing"?:
            let age = codespaceTests[pr.key]?.sessionAge
            return PillDisplay(symbol: PillDisplay.progress, text: age.map { "testing · \($0)" } ?? "testing", tint: .teal, opens: .test, work: .test)
        case "test-failed"?:
            let test = codespaceTests[pr.key]
            let text = test?.status == .failed ? "test failed" : "test: \(test?.problems?.count ?? 0) problems"
            return PillDisplay(symbol: "xmark.octagon", text: text, tint: .red, dashed: true, trailing: step?.action == .fixTest ? "play.fill" : nil, perform: step?.action == .fixTest ? .fixTest : nil, opens: .test)
        case "test-blocked"?, "test-interrupted"?:
            var extras = [PillDisplay(symbol: "minus.circle", text: "skip", tint: .gray, dashed: true, perform: .skipTest)]
            if agentRuns[pr.key]?.isActive != true, canRunAgent(pr) {
                extras.insert(PillDisplay(symbol: "wand.and.stars", text: "autofix", tint: .purple, dashed: true, trailing: "play.fill", perform: .fixTest), at: 0)
            }
            return PillDisplay(symbol: "exclamationmark.triangle", text: "test blocked", tint: .purple, dashed: true, trailing: "arrow.clockwise", perform: .testCodespace, opens: .test, extras: extras)
        default: break
        }
        if step?.action == .autofix {
            let count = pr.humanThreads ?? 0
            return PillDisplay(symbol: "text.bubble", text: "\(count) comment\(count == 1 ? "" : "s")", tint: .purple, dashed: true, trailing: "play.fill", perform: .autofix)
        }
        let display = reviewDisplay(for: pr)
        switch display {
        case .draft:
            return PillDisplay(symbol: display.symbol, text: "draft", tint: .purple, dashed: true, trailing: "arrow.up.forward.app", opensPR: true)
        case .requested:
            let at = reviewRequested(for: pr)
            return PillDisplay(symbol: display.symbol, text: at.map { "requested \(Self.shortAge($0))" } ?? display.label, tint: .blue, perform: canRequestReview(pr) ? .markReviewRequested : nil)
        case .state(let value):
            switch value {
            case .approved: return PillDisplay(symbol: value.symbol, text: value.label, tint: .green)
            case .changesRequested: return PillDisplay(symbol: value.symbol, text: value.label, tint: .orange)
            case .reviewRequired:
                let requestable = canRequestReview(pr)
                return PillDisplay(symbol: value.symbol, text: value.label, tint: .blue, dashed: requestable, perform: requestable ? .markReviewRequested : nil)
            case .none, .unknown: return PillDisplay(symbol: value.symbol, text: value.label, tint: .gray)
            }
        }
    }

    private func issuePill(_ pr: WorkItem, steps: [Step], note: Annotation) -> PillDisplay? {
        if let chat = chats[pr.key], chat.isRunning || chat.awaitingDone { return chatPill(pr) }
        if note.workingElsewhere || note.priority == .blocked { return parkedPill(note) }
        if workflow.showsRollout(for: pr, batched: note.batchedForRollout) { return .rollout(batched: note.batchedForRollout) }
        if hidesIssuePill(pr) { return nil }
        guard let run = agentRuns[pr.key] else {
            return canRunAgent(pr) ? PillDisplay(symbol: "list.bullet.clipboard", text: "plan", tint: .indigo, dashed: true, trailing: "play.fill", perform: .plan) : nil
        }
        switch run.phase {
        case .starting, .running:
            return PillDisplay(symbol: PillDisplay.progress, text: run.progress == AppState.preparingCodespace ? AppState.preparingCodespace : "planning", tint: .indigo, opens: .agent, work: .agent)
        case .failed: return PillDisplay(symbol: "exclamationmark.octagon.fill", text: "plan failed", tint: .red, dashed: true, opens: .agent)
        case .done:
            let path = run.path
            if run.buildError != nil, canBuild(pr) { return PillDisplay(symbol: "exclamationmark.octagon.fill", text: path.failed, tint: .red, dashed: true, trailing: "arrow.clockwise", perform: .build) }
            if run.hidesOpenedPRPill { return nil }
            if path == .adr, run.buildTaskURL?.contains("/pull/") == true {
                return PillDisplay(symbol: "checkmark.circle.fill", text: "ADR opened", tint: .green, trailing: "arrow.up.forward.app")
            }
            if run.buildStartedAt != nil, run.buildError == nil { return PillDisplay(symbol: path.runningSymbol, text: path.running, tint: .indigo, work: .build) }
            if canBuild(pr) { return PillDisplay(symbol: path.symbol, text: path.start, tint: .green, dashed: true, trailing: "play.fill", perform: .build) }
            let status = run.planStatus ?? .needsWork
            let tint: PillDisplay.Tint = status == .complete ? .green : status == .canBeClosed ? .blue : .purple
            return PillDisplay(symbol: status.symbol, text: status.label, tint: tint, dashed: run.needsYou, trailing: run.descriptionAccurate == false ? "doc.badge.ellipsis" : nil, opens: .agent)
        }
    }

    nonisolated static func shortAge(_ date: Date) -> String {
        let minutes = max(0, Int(Date().timeIntervalSince(date) / 60))
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        return hours < 24 ? "\(hours)h" : "\(hours / 24)d"
    }

    /// An issue with an open pull request is tracked on that PR's row instead.
    func hidesIssuePill(_ issue: WorkItem) -> Bool {
        issue.hasOpenPullRequest == true && agentRuns[issue.key]?.isActive != true
    }
}
