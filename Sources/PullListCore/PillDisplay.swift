import Foundation

enum BoardColorScheme: String, Codable, Sendable {
    case interactionBased, classic

    static let key = "boardColorScheme"

    static func load(from defaults: UserDefaults) -> Self {
        defaults.string(forKey: key).flatMap(Self.init(rawValue:)) ?? .interactionBased
    }

    typealias Tint = PillDisplay.Tint

    var decision: Tint { self == .classic ? .purple : .quick }
    var startPlan: Tint { self == .classic ? .indigo : .optional }
    var startFix: Tint { self == .classic ? .purple : .optional }
    var running: Tint { self == .classic ? .indigo : .active }
    var runningSession: Tint { self == .classic ? .teal : .active }
    var answered: Tint { self == .classic ? .purple : .optional }
    var queuedTest: Tint { self == .classic ? .teal : .waiting }
    var startTest: Tint { self == .classic ? .teal : .optional }
    var blockedTest: Tint { self == .classic ? .purple : .problem }
    var pending: Tint { self == .classic ? .yellow : .waiting }
    var ready: Tint { self == .classic ? .green : .positive }
    var failed: Tint { self == .classic ? .red : .failure }
    var unavailable: Tint { self == .classic ? .gray : .inactive }

    func queuedLabel(_ run: AgentRun) -> String? {
        self == .interactionBased && run.taskState == "queued" ? run.queuedLabel : nil
    }

    func agent(_ run: AgentRun) -> Tint {
        queuedLabel(run) != nil ? .waiting : running
    }

    func plan(_ run: AgentRun) -> Tint {
        switch run.planStatus ?? .needsWork {
        case .complete:
            if self == .classic { return ready }
            if run.planApproved != true && run.buildStartedAt == nil { return .quick }
            return run.descriptionAccurate == false ? .sustained : ready
        case .completeWithQuestions: return decision
        case .needsWork: return self == .classic ? .purple : .sustained
        case .canBeClosed: return self == .classic ? .blue : .quick
        }
    }

    func review(_ display: ReviewDisplay) -> Tint {
        switch display {
        case .draft: return self == .classic ? .purple : .sustained
        case .requested: return self == .classic ? .blue : .waiting
        case .state(.approved): return ready
        case .state(.changesRequested): return self == .classic ? .orange : .sustained
        case .state(.reviewRequired): return self == .classic ? .blue : .optional
        case .state(.none), .state(.unknown): return unavailable
        }
    }

    func checks(_ state: CheckState) -> Tint {
        switch state {
        case .success: return ready
        case .failure, .error: return failed
        case .pending, .expected: return pending
        case .none, .unknown: return unavailable
        }
    }
}

struct PillDisplay: Sendable, Equatable {
    enum Tint: String, Sendable, CaseIterable {
        case red, orange, yellow, green, mint, cyan, teal, blue, indigo, purple, gray
        case quick, sustained, active, waiting, positive, problem, routine, optional, inactive, failure

        static let fillPercent = 20
        static let companionFillPercent = 15

        // Keep labels readable independently of the fill and outline.
        var rgb: (light: Int, dark: Int, accent: Int)? {
            switch self {
            case .quick: return (0x705300, 0xffdf00, 0xffd000)
            case .sustained: return (0x900094, 0xff79ff, 0xf000ff)
            case .active: return (0x5d11ba, 0xc09aff, 0x8c36ff)
            case .waiting: return (0x0052af, 0x62baff, 0x008aff)
            case .positive: return (0x006426, 0x39e566, 0x00c83c)
            case .problem: return (0x9c3400, 0xffa340, 0xff7000)
            case .routine: return (0xa0004a, 0xff7eaf, 0xff0060)
            case .optional: return (0x006260, 0x20e4e0, 0x00cfce)
            case .inactive: return (0x474f59, 0xc0c7cf, 0x858c96)
            case .failure: return (0xa70012, 0xff8982, 0xff1818)
            default: return nil
            }
        }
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
    var isRequested = false
    var opens: DetailSheet? = nil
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

    func webAction(_ value: String) -> Step.Action? {
        perform?.rawValue == value ? perform : nil
    }

    static func rollout(batched: Bool, scheme: BoardColorScheme) -> PillDisplay {
        batched
            ? PillDisplay(symbol: "shippingbox", text: "Batched for rollout", tint: scheme == .classic ? .blue : .waiting, perform: .unbatchForRollout)
            : PillDisplay(symbol: "arrow.triangle.merge", text: "merged", tint: scheme == .classic ? .purple : .positive, dashed: true, perform: .batchForRollout)
    }

    static func copilot(_ pr: WorkItem, step: Step, scheme: BoardColorScheme) -> PillDisplay {
        switch pr.copilot {
        case .absent:
            return PillDisplay(symbol: pr.copilot.symbol, text: pr.copilot.label, tint: scheme == .classic ? .blue : .optional, dashed: true, perform: step.action)
        case .running:
            return PillDisplay(symbol: "sparkles", text: "copilot review pending", tint: scheme == .classic ? .indigo : .waiting)
        case .finished(let verdict):
            let tint = copilotTint(verdict, action: step.action, scheme: scheme)
            let text = pr.copilotStale ? "\(pr.copilot.label) · stale" : pr.copilot.label
            if step.action == .requestCopilot { return PillDisplay(symbol: "arrow.clockwise", text: text, tint: tint, dashed: true, perform: .requestCopilot) }
            if step.action == .autofix { return PillDisplay(symbol: verdict.symbol, text: text, tint: tint, dashed: true, trailing: "play.fill", perform: .autofix) }
            return PillDisplay(symbol: verdict.symbol, text: text, tint: tint)
        }
    }

    private static func copilotTint(_ verdict: CopilotVerdict, action: Step.Action?, scheme: BoardColorScheme) -> Tint {
        if scheme == .interactionBased {
            if action == .requestCopilot { return .routine }
            switch verdict {
            case .approved: return .positive
            case .complete, .resolved: return .routine
            case .notes, .flagged, .commented: return .problem
            }
        }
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
    func buildInProgress(_ run: AgentRun) -> PillDisplay {
        if boardColorScheme == .interactionBased, let id = run.buildTaskID,
           let state = pendingBuildReports[id]?.state ?? run.buildTaskState,
           state == "queued" || (run.path == .build && AgentClient.terminal.contains(state)) {
            let queued = run.path == .adr ? "ADR queued" : "build queued"
            return PillDisplay(symbol: run.path.runningSymbol, text: state == "queued" ? queued : "fetching report",
                               tint: .waiting, work: .build)
        }
        return PillDisplay(symbol: run.path.runningSymbol, text: run.path.running, tint: boardColorScheme.running, work: .build)
    }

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
            pills.append(PillDisplay(symbol: test.status == .queued ? "hourglass" : PillDisplay.progress, text: text, tint: test.status == .queued ? boardColorScheme.queuedTest : boardColorScheme.runningSession, opens: .test, work: .test))
        }
        if let run = agentRuns[pr.key], run.isActive {
            let text = run.progress == AppState.preparingCodespace ? "initializing" : run.kind == .plan ? "planning" : (run.kind ?? .autofix).label
            pills.append(PillDisplay(symbol: PillDisplay.progress, text: boardColorScheme.queuedLabel(run) ?? text, tint: boardColorScheme.agent(run), opens: .agent, work: .agent))
        }
        if let run = agentRuns[pr.key], run.buildStartedAt != nil, run.buildError == nil, run.buildTaskURL?.contains("/pull/") != true {
            pills.append(buildInProgress(run))
        }
        if chats[pr.key]?.isRunning == true {
            pills.append(PillDisplay(symbol: PillDisplay.progress, text: "answering", tint: boardColorScheme.runningSession, opens: .chat, work: .chat))
        }
        return pills
    }

    func mainPill(for item: WorkItem) -> PillDisplay? {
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
                ? PillDisplay(symbol: "wand.and.stars", text: "fix conflicts", tint: boardColorScheme.failed, dashed: true, trailing: "play.fill", perform: .autofix)
                : PillDisplay(symbol: ShipState.conflicts.symbol, text: ShipState.conflicts.label, tint: boardColorScheme.failed)
        case .checks?: return checksPill(pr, step: step)
        case .copilot?: return agentPill(pr) ?? .copilot(pr, step: step, scheme: boardColorScheme)
        case .review?, nil: return reviewPill(pr, step: step)
        }
    }

    private func chatPill(_ pr: WorkItem) -> PillDisplay {
        chats[pr.key]?.isRunning == true
            ? PillDisplay(symbol: PillDisplay.progress, text: "answering question", tint: boardColorScheme.runningSession, opens: .chat, work: .chat)
            : PillDisplay(symbol: "bubble.left.and.text.bubble.right", text: "question answered", tint: boardColorScheme.answered, dashed: true, trailing: "arrow.up.forward.app", opensPR: true, opens: .chat)
    }

    private func parkedPill(_ note: Annotation) -> PillDisplay {
        note.priority == .blocked ? PillDisplay(symbol: "nosign", text: "blocked", tint: boardColorScheme.unavailable) : PillDisplay(symbol: "arrow.triangle.branch", text: "working elsewhere", tint: boardColorScheme.unavailable)
    }

    private func agentPill(_ pr: WorkItem) -> PillDisplay? {
        guard let run = agentRuns[pr.key] else { return nil }
        let name = run.kind == .plan ? "plan" : (run.kind ?? .autofix).label
        switch run.phase {
        case .starting, .running:
            let text = run.progress == AppState.preparingCodespace ? AppState.preparingCodespace : run.kind == .plan ? "planning" : "\(name) running"
            return PillDisplay(symbol: PillDisplay.progress, text: boardColorScheme.queuedLabel(run) ?? text, tint: boardColorScheme.agent(run), opens: .agent, work: .agent)
        case .failed:
            return PillDisplay(symbol: "exclamationmark.octagon.fill", text: "\(name) failed", tint: boardColorScheme.failed, dashed: true, opens: .agent)
        case .done where run.kind != .plan && run.needsYou:
            return PillDisplay(symbol: "person.crop.circle.badge.exclamationmark", text: "\(name): \(run.openIssues.count) for you", tint: boardColorScheme.decision, trailing: "arrow.up.forward.app", opens: .agent)
        case .done where run.blocked(on: pr):
            return .blockedAgent(run)
        case .done:
            return nil
        }
    }

    private func checksPill(_ pr: WorkItem, step: Step) -> PillDisplay {
        switch step.action {
        case .approveWorkflows?:
            return PillDisplay(symbol: "hand.raised", text: "approve workflows", tint: boardColorScheme.decision, dashed: true, trailing: "arrow.up.forward", opensPR: true)
        case .rerunChecks? where queuedReruns[pr.key] != nil:
            return PillDisplay(symbol: "clock.arrow.circlepath", text: "rerun queued", tint: boardColorScheme.pending)
        case .rerunChecks?:
            return PillDisplay(symbol: "arrow.triangle.2.circlepath", text: pr.checks.label, tint: boardColorScheme.checks(pr.checks), dashed: true, perform: .rerunChecks)
        case .autofix?:
            return PillDisplay(symbol: pr.checks.symbol, text: checksText(pr), tint: boardColorScheme.checks(pr.checks), dashed: true, trailing: "play.fill", perform: .autofix)
        default:
            return PillDisplay(symbol: pr.checks.symbol, text: checksText(pr), tint: boardColorScheme.checks(pr.checks))
        }
    }

    private func checksText(_ pr: WorkItem) -> String {
        pr.checks == .success && pr.optionalChecksFailing == true ? "passing all required" : pr.checks.label
    }

    func reviewPill(_ pr: WorkItem, step: Step?) -> PillDisplay {
        switch step?.id {
        case "test-codespace"?: return PillDisplay(symbol: "shippingbox", text: "test in codespace", tint: boardColorScheme.startTest, dashed: true, trailing: "play.fill", perform: .testCodespace)
        case "test-queued"?: return PillDisplay(symbol: "hourglass", text: "test queued", tint: boardColorScheme.queuedTest, opens: .test, work: .test)
        case "testing"?:
            let age = codespaceTests[pr.key]?.sessionAge
            return PillDisplay(symbol: PillDisplay.progress, text: age.map { "testing · \($0)" } ?? "testing", tint: boardColorScheme.runningSession, opens: .test, work: .test)
        case "test-failed"?:
            let test = codespaceTests[pr.key]
            let text = test?.status == .failed ? "test failed" : "test: \(test?.problems?.count ?? 0) problems"
            return PillDisplay(symbol: "xmark.octagon", text: text, tint: boardColorScheme.failed, dashed: true, trailing: step?.action == .fixTest ? "play.fill" : nil, perform: step?.action == .fixTest ? .fixTest : nil, opens: .test)
        case "test-blocked"?, "test-interrupted"?:
            return PillDisplay(symbol: "exclamationmark.triangle", text: "test blocked", tint: boardColorScheme.blockedTest, dashed: true, trailing: "arrow.clockwise", opens: .test)
        default: break
        }
        if let label = step?.commentLabel {
            return PillDisplay(symbol: "text.bubble", text: label, tint: boardColorScheme.startFix, dashed: true, trailing: "play.fill", perform: .autofix)
        }
        let display = reviewDisplay(for: pr)
        let tint = boardColorScheme.review(display)
        switch display {
        case .draft:
            return PillDisplay(symbol: display.symbol, text: "draft", tint: tint, dashed: true, trailing: "arrow.up.forward.app", opensPR: true)
        case .requested:
            let at = reviewRequested(for: pr)
            return PillDisplay(symbol: display.symbol, text: at.map { "requested \(Self.shortAge($0))" } ?? display.label,
                               tint: tint, perform: canRequestReview(pr) ? .markReviewRequested : nil, isRequested: true)
        case .state(let value):
            let requestable = value == .reviewRequired && canRequestReview(pr)
            return PillDisplay(symbol: value.symbol, text: value.label, tint: tint, dashed: requestable, perform: requestable ? .markReviewRequested : nil)
        }
    }

    private func issuePill(_ pr: WorkItem, steps: [Step], note: Annotation) -> PillDisplay? {
        if let chat = chats[pr.key], chat.isRunning || chat.awaitingDone { return chatPill(pr) }
        if note.workingElsewhere || note.priority == .blocked { return parkedPill(note) }
        if workflow.showsRollout(for: pr, batched: isBatched(pr)) { return .rollout(batched: isBatched(pr), scheme: boardColorScheme) }
        if hidesIssuePill(pr) { return nil }
        guard let run = agentRuns[pr.key] else {
            return canRunAgent(pr) ? PillDisplay(symbol: "list.bullet.clipboard", text: "plan", tint: boardColorScheme.startPlan, dashed: true, trailing: "play.fill", perform: .plan) : nil
        }
        switch run.phase {
        case .starting, .running:
            let text = run.progress == AppState.preparingCodespace ? AppState.preparingCodespace : "planning"
            return PillDisplay(symbol: PillDisplay.progress, text: boardColorScheme.queuedLabel(run) ?? text, tint: boardColorScheme.agent(run), opens: .agent, work: .agent)
        case .failed: return PillDisplay(symbol: "exclamationmark.octagon.fill", text: "plan failed", tint: boardColorScheme.failed, dashed: true, opens: .agent)
        case .done:
            let path = run.path
            if run.buildError != nil, canBuild(pr) { return PillDisplay(symbol: "exclamationmark.octagon.fill", text: path.failed, tint: boardColorScheme.failed, dashed: true, trailing: "arrow.clockwise", perform: .build) }
            if run.hidesOpenedPRPill { return nil }
            if path == .adr, run.buildTaskURL?.contains("/pull/") == true {
                return PillDisplay(symbol: "checkmark.circle.fill", text: "ADR opened", tint: boardColorScheme.ready, trailing: "arrow.up.forward.app")
            }
            if run.buildStartedAt != nil, run.buildError == nil { return buildInProgress(run) }
            if canBuild(pr) { return PillDisplay(symbol: path.symbol, text: path.start, tint: boardColorScheme.plan(run), dashed: true, trailing: "play.fill", perform: .build) }
            let status = run.planStatus ?? .needsWork
            let tint = boardColorScheme.plan(run)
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
