import Foundation

enum Relation: String, Codable, CaseIterable {
    case authored
    case assigned
    case subIssue

    var label: String {
        switch self {
        case .authored: return "mine"
        case .assigned: return "assigned"
        case .subIssue: return "sub-issue"
        }
    }
}

enum CheckState: String, Codable, Hashable, CaseIterable {
    case success = "SUCCESS"
    case failure = "FAILURE"
    case error = "ERROR"
    case pending = "PENDING"
    case expected = "EXPECTED"
    case none = "NONE"
    case unknown = "UNKNOWN"

    var symbol: String {
        switch self {
        case .success: return "checkmark.circle.fill"
        case .failure, .error: return "xmark.octagon.fill"
        case .pending, .expected: return "clock.fill"
        case .none: return "minus.circle"
        case .unknown: return "questionmark.circle"
        }
    }

    var label: String {
        switch self {
        case .success: return "passing"
        case .failure: return "failing"
        case .error: return "errored"
        case .pending, .expected: return "running"
        case .none: return "no checks"
        case .unknown: return "checks unknown"
        }
    }
}

enum ReviewState: String, Codable, Hashable, CaseIterable {
    case approved = "APPROVED"
    case changesRequested = "CHANGES_REQUESTED"
    case reviewRequired = "REVIEW_REQUIRED"
    case none = "NONE"
    case unknown = "UNKNOWN"

    var label: String {
        switch self {
        case .approved: return "approved"
        case .changesRequested: return "changes requested"
        case .reviewRequired: return "review required"
        case .none: return "no review"
        case .unknown: return "review unknown"
        }
    }

    var symbol: String {
        switch self {
        case .approved: return "hand.thumbsup.fill"
        case .changesRequested: return "exclamationmark.bubble.fill"
        case .reviewRequired: return "eye.fill"
        case .none: return "minus.circle"
        case .unknown: return "questionmark.circle"
        }
    }
}

enum ReviewDisplay: Equatable {
    case draft
    case requested
    case state(ReviewState)

    var label: String {
        switch self {
        case .draft: return "draft"
        case .requested: return "review requested"
        case .state(let value): return value.label
        }
    }

    var symbol: String {
        switch self {
        case .draft: return "pencil.line"
        case .requested: return "paperplane.fill"
        case .state(let value): return value.symbol
        }
    }
}

struct RerunTarget: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable {
        case workflowRun
        case checkRun
    }

    let kind: Kind
    let id: Int
}

struct CheckContext: Codable, Hashable {
    let name: String
    let status: String?
    let conclusion: String?
    let url: String?
    var runID: String? = nil
    var runs: Int? = nil
    var rerun: RerunTarget? = nil

    var outcome: CheckState {
        if let status, status != "COMPLETED" { return .pending }
        switch (conclusion ?? "").uppercased() {
        case "SUCCESS": return .success
        case "PENDING", "EXPECTED", "QUEUED", "IN_PROGRESS", "WAITING": return .pending
        case "", "CANCELLED", "STALE", "SKIPPED", "NEUTRAL": return .none
        default: return .failure
        }
    }
}

enum ChecksSummary {
    static func rollup(
        _ contexts: [CheckContext],
        required: Set<String>,
        githubState: String? = nil,
        truncated: Bool = false,
        confirmedEmpty: Bool = false,
        excluding lanes: [LaneSpec] = []
    ) -> (state: CheckState, deferred: Bool) {
        let required = required.filter { name in !lanes.contains { $0.matches(name) } }
        let candidates = contexts.filter { context in !lanes.contains { $0.matches(context.name) } }
        let scoped = required.isEmpty ? candidates : candidates.filter { required.contains($0.name) }
        let computed = verdict(scoped.map(\.outcome))

        if computed == .none, required.isEmpty {
            guard confirmedEmpty, !truncated, contexts.isEmpty,
                  githubState == nil || githubState == "SUCCESS" else { return (.unknown, true) }
            return (.none, false)
        }

        if !required.isEmpty {
            let missing = required.subtracting(candidates.map(\.name))
            guard !missing.isEmpty else { return computed == .none ? (.unknown, true) : (computed, false) }
            if computed == .failure || computed == .error { return (.failure, false) }
            return (.pending, true)
        }

        guard truncated, computed == .success else { return (computed, false) }
        switch (githubState ?? "").uppercased() {
        case "FAILURE", "ERROR": return (.failure, true)
        case "PENDING", "EXPECTED": return (.pending, true)
        default: return (.unknown, true)
        }
    }

    static func lane(_ spec: LaneSpec, _ contexts: [CheckContext]) -> LaneResult? {
        let scoped = contexts.filter { spec.matches($0.name) }
        guard !scoped.isEmpty else { return nil }
        let url = scoped.first(where: { $0.url != nil })?.url

        switch verdict(scoped.map(\.outcome)) {
        case .failure, .error: return LaneResult(state: .failing, url: url)
        case .success: return LaneResult(state: .passing, url: url)
        default: return LaneResult(state: .pending, url: url)
        }
    }

    static func requiredFailures(
        _ contexts: [CheckContext],
        required: Set<String>,
        excluding lanes: [LaneSpec] = []
    ) -> [CheckContext] {
        contexts.filter { context in
            required.contains(context.name)
                && !lanes.contains { $0.matches(context.name) }
                && (context.outcome == .failure || context.outcome == .error)
        }
    }

    static func rerunPlan(_ failures: [CheckContext]) -> (targets: [RerunTarget], retried: Bool) {
        guard !failures.isEmpty else { return ([], false) }
        let retried = failures.contains { ($0.runs ?? 0) > 1 }
        let unknown = failures.contains { $0.runs == nil || $0.rerun == nil }
        guard !retried, !unknown else { return ([], retried) }
        var seen = Set<RerunTarget>()
        let targets = failures.compactMap(\.rerun).filter { seen.insert($0).inserted }
        return (targets, false)
    }

    static func optionalFailing(
        _ contexts: [CheckContext],
        required: Set<String>,
        githubState: String?,
        excluding lanes: [LaneSpec] = []
    ) -> Bool {
        guard !required.isEmpty else { return false }
        let outside = contexts.filter { context in !lanes.contains { $0.matches(context.name) } }
        if outside.contains(where: { !required.contains($0.name) && ($0.outcome == .failure || $0.outcome == .error) }) {
            return true
        }
        let laneFailing = contexts.contains { context in
            lanes.contains { $0.matches(context.name) } && (context.outcome == .failure || context.outcome == .error)
        }
        let rollup = (githubState ?? "").uppercased()
        return !laneFailing && (rollup == "FAILURE" || rollup == "ERROR")
    }

    private static func verdict(_ outcomes: [CheckState]) -> CheckState {
        let counted = outcomes.filter { $0 != .none }
        guard !counted.isEmpty else { return .none }
        if counted.contains(.failure) || counted.contains(.error) { return .failure }
        if counted.contains(.pending) || counted.contains(.expected) { return .pending }
        return .success
    }
}

enum CopilotVerdict: String, Codable, Hashable, CaseIterable {
    case approved
    case complete
    case notes
    case flagged
    case commented
    case resolved

    static func openFindings(in body: String?) -> Int {
        guard let body else { return 0 }
        let patterns = [
            #"(?:\*\*|<strong>)\s*(\d+)\s+open\s+(?:finding|issue|result)"#,
            #"(?:\*\*|<strong>)\s*open\s*\(\s*(\d+)\s*\)"#
        ]
        for pattern in patterns {
            guard let range = body.range(of: pattern, options: [.regularExpression, .caseInsensitive])
            else { continue }
            let digits = body[range].filter(\.isNumber)
            if let count = Int(digits) { return count }
        }
        return 0
    }

    static func parse(state: String?, body: String?) -> CopilotVerdict {
        let text = (body ?? "").lowercased()
        let findings = openFindings(in: body)
        if text.contains("approval recommended") { return .approved }
        if text.contains("needs a closer look") { return findings > 0 ? .notes : .complete }
        if text.contains("changes recommended") || text.contains("not ready to approve") { return .flagged }
        if (state ?? "").uppercased() == "APPROVED" { return .approved }
        return findings > 0 ? .notes : .commented
    }

    var label: String {
        switch self {
        case .approved: return "copilot approved"
        case .complete: return "copilot complete"
        case .notes: return "copilot notes"
        case .flagged: return "copilot flagged"
        case .commented: return "copilot commented"
        case .resolved: return "copilot resolved"
        }
    }

    var symbol: String {
        switch self {
        case .approved: return "sparkles"
        case .complete: return "sparkles"
        case .notes: return "text.bubble"
        case .flagged: return "sparkle.magnifyingglass"
        case .commented: return "sparkle.magnifyingglass"
        case .resolved: return "checkmark.bubble"
        }
    }

    var shortLabel: String {
        switch self {
        case .approved: return "approved"
        case .complete: return "complete"
        case .notes: return "notes"
        case .flagged: return "flagged"
        case .commented: return "commented"
        case .resolved: return "resolved"
        }
    }

    var wantsAction: Bool { self == .flagged || self == .notes }
}

enum CopilotReview: Codable, Hashable {
    case absent
    case running
    case finished(CopilotVerdict)

    static let logins: Set<String> = [
        "copilot-pull-request-reviewer",
        "copilot-pull-request-reviewer[bot]",
        "copilot",
    ]

    static func isCopilot(_ login: String?) -> Bool {
        guard let login else { return false }
        return logins.contains(login.lowercased())
    }

    static func classify(submittedReviews: [(login: String?, state: String?, body: String?)],
                         pendingReviewers: [String?],
                         threads: [(login: String?, resolved: Bool)] = []) -> CopilotReview {
        if pendingReviewers.contains(where: isCopilot) {
            return .running
        }
        guard let review = submittedReviews.first(where: { isCopilot($0.login) }) else { return .absent }
        let verdict = CopilotVerdict.parse(state: review.state, body: review.body)
        let own = threads.filter { isCopilot($0.login) }
        if verdict.wantsAction, !own.isEmpty, own.allSatisfy(\.resolved) {
            return .finished(.resolved)
        }
        return .finished(verdict)
    }

    var label: String {
        switch self {
        case .absent: return "request copilot"
        case .running: return "copilot reviewing"
        case .finished(let verdict): return verdict.label
        }
    }

    var symbol: String {
        switch self {
        case .absent: return "sparkles.rectangle.stack"
        case .running: return "sparkles"
        case .finished(let verdict): return verdict.symbol
        }
    }

    var verdict: CopilotVerdict? {
        if case .finished(let value) = self { return value }
        return nil
    }

    var isApproval: Bool { verdict == .approved }
}

enum ShipState: Equatable {
    case none
    case ready
    case queued(Int?)
    case shipping
    case stuck
    case conflicts

    var label: String {
        switch self {
        case .none: return ""
        case .ready: return "ready to ship"
        case .queued(let position):
            guard let position else { return "queued" }
            return "queued #\(position)"
        case .shipping: return "shipping"
        case .stuck: return "queue blocked"
        case .conflicts: return "merge conflicts"
        }
    }

    var symbol: String {
        switch self {
        case .none: return ""
        case .ready: return "shippingbox.fill"
        case .queued: return "line.3.horizontal.decrease.circle.fill"
        case .shipping: return "paperplane.circle.fill"
        case .stuck: return "exclamationmark.triangle.fill"
        case .conflicts: return "arrow.triangle.merge"
        }
    }
}

enum Attention {
    static func isWorking(on pr: WorkItem, annotation: Annotation, externalWork: Bool = false) -> Bool {
        if externalWork { return true }
        guard let marker = annotation.workingMarker else { return false }
        return marker == pr.progressMarker
    }
}

public enum Redactor {
    static let block = "********"
    static let wide = "****************"

    static func text(_ value: String, _ on: Bool) -> String { on ? block : value }
    public static func title(_ value: String, _ on: Bool) -> String { on ? wide : value }
    static func number(_ value: Int, _ on: Bool) -> String { on ? "#****" : "#\(value)" }

    static func scrub(_ value: String, _ on: Bool, terms: [String]) -> String {
        guard on else { return value }
        return terms.filter { !$0.isEmpty }.reduce(value) { text, term in
            text.replacingOccurrences(
                of: term,
                with: "******",
                options: [.caseInsensitive, .diacriticInsensitive]
            )
        }
    }
}

enum Priority: String, Codable, CaseIterable, Identifiable {
    case blocked
    case high
    case normal
    case low

    var id: String { rawValue }

    var label: String {
        switch self {
        case .blocked: return "blocked"
        case .high: return "high"
        case .normal: return "normal"
        case .low: return "low"
        }
    }

    var rank: Int {
        switch self {
        case .high: return 0
        case .normal: return 1
        case .low: return 2
        case .blocked: return 3
        }
    }
}

enum ItemKind: String, Codable, Hashable {
    case pullRequest
    case issue
}

struct FixWork: Codable, Hashable, Sendable {
    let ciRevision: CIRevision?
    let failures: Set<String>
    let failing: Bool
    let feedback: Set<String>
    let lastFeedbackAt: Date?
    let copilotFindings: Bool

    init(_ pr: WorkItem) {
        ciRevision = pr.ciRevision
        failures = pr.failingChecks ?? []
        failing = pr.checks == .failure || pr.checks == .error
        feedback = pr.reviewFeedback ?? []
        lastFeedbackAt = pr.lastFeedbackAt
        copilotFindings = pr.copilot.verdict?.wantsAction == true
    }

    func matches(_ pr: WorkItem) -> Bool {
        let current = FixWork(pr)
        guard current.feedback.isSubset(of: feedback),
              (current.lastFeedbackAt ?? .distantPast) <= (lastFeedbackAt ?? .distantPast),
              !current.copilotFindings || copilotFindings else { return false }
        if current.failing {
            return failing && current.failures == failures
                && (ciRevision == nil || ciRevision?.head != pr.headOid || ciRevision == current.ciRevision)
        }
        return !failing || pr.checksDeferred || pr.checks == .pending || pr.checks == .expected || pr.checks == .unknown
    }
}

public struct WorkItem: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    let kind: ItemKind
    public let number: Int
    public let title: String
    public let repo: String
    public let url: String
    public let isDraft: Bool
    public let updatedAt: Date
    let checks: CheckState
    let review: ReviewState
    var copilot: CopilotReview
    let lastFeedbackAt: Date?
    let mergeable: String?
    let lanes: [String: LaneResult]
    let queueState: String?
    let queuePosition: Int?
    let headOid: String?
    let checksDeferred: Bool
    let headCommittedAt: Date?
    let copilotReviewedAt: Date?
    var relations: Set<Relation>
    var parentID: String?
    var hasMergedPullRequest: Bool?
    var hasOpenPullRequest: Bool?
    var rerunTargets: [RerunTarget]? = nil
    var checksRetried: Bool? = nil
    var optionalChecksFailing: Bool? = nil
    var baseRef: String? = nil
    var headRef: String? = nil
    var isCrossRepository: Bool? = nil
    var mergeStateStatus: String? = nil
    var mergeOptions: [MergeAction]? = nil
    var pendingWorkflowRuns: [Int]? = nil
    var humanFeedback: Set<String>? = nil
    var reviewFeedback: Set<String>? = nil
    var reviewThreadContext: String? = nil
    var failingChecks: Set<String>? = nil
    var baseOid: String?
    var checkIDs: [String: String]?
    var requiredChecks: Set<String>?
    var ciFindings: [String: CIFinding]?

    func pendingFeedback(in note: Annotation) -> Set<String> {
        let feedback = humanFeedback ?? []
        return isDraft ? feedback : feedback.subtracting(note.reviewedFeedback)
    }

    public var isIssue: Bool { kind == .issue }

    /// Only a confirmed same-repository head can be used as a branch on origin.
    var originHead: String? {
        guard !isIssue, isCrossRepository == false, let headRef, !headRef.isEmpty, headRef != baseRef else { return nil }
        return headRef
    }

    var readOnlyChat: Bool { !isIssue && originHead == nil }

    var canRerunChecks: Bool {
        (checks == .failure || checks == .error) && !(rerunTargets ?? []).isEmpty
            && ciFindings?.values.contains(where: { $0.unrelated || $0.cause == .unknown }) != true
    }

    var copilotStale: Bool {
        guard !isIssue, copilot.verdict != nil,
              let reviewed = copilotReviewedAt, let pushed = headCommittedAt
        else { return false }
        return reviewed < pushed
    }

    var canRequestCopilot: Bool {
        !isIssue && (copilot == .absent || copilotStale)
    }

    var progressMarker: String {
        if let headOid, !headOid.isEmpty { return headOid }
        return "updated-\(Int(updatedAt.timeIntervalSince1970))"
    }

    func visibleLaneResult(_ spec: LaneSpec) -> LaneResult? {
        guard !isIssue, spec.hidden != true, !isDraft || spec.hideOnDraft != true else { return nil }
        return lanes[spec.id]
    }

    func laneLink(_ spec: LaneSpec) -> String? {
        guard !isIssue, let result = lanes[spec.id] else { return nil }
        if let url = result.url, !url.isEmpty { return url }
        return spec.expandLink(repo: repo, number: number)
    }

    public var key: String { "\(repo)#\(number)" }

    var readyToShip: Bool {
        guard !isIssue, !isDraft, mergeable == "MERGEABLE", !checksDeferred,
              (pendingWorkflowRuns ?? []).isEmpty else { return false }
        let clean = mergeStateStatus == "CLEAN"
        guard review == .approved || (review == .none && clean),
              checks == .success || (checks == .none && clean) else { return false }
        if copilot == .running { return false }
        return copilot.verdict?.wantsAction != true
    }

    var shipState: ShipState {
        switch (queueState ?? "").uppercased() {
        case "LOCKED": return .shipping
        case "UNMERGEABLE": return .stuck
        case "QUEUED", "AWAITING_CHECKS", "MERGEABLE": return .queued(queuePosition)
        default:
            if mergeable == "CONFLICTING" { return .conflicts }
            return readyToShip ? .ready : .none
        }
    }

    var inMergeQueue: Bool { queueState?.isEmpty == false }

    var mergeOffer: MergeOffer? {
        guard readyToShip, !inMergeQueue, !id.isEmpty, !repo.isEmpty,
              ["CLEAN", "HAS_HOOKS", "UNSTABLE"].contains(mergeStateStatus ?? ""),
              let headOid, !headOid.isEmpty, let baseRef, !baseRef.isEmpty,
              let mergeOptions, !mergeOptions.isEmpty else { return nil }
        return MergeOffer(id: id, key: key, head: headOid, base: baseRef, actions: mergeOptions)
    }
}

enum MergeAction: String, Codable, Sendable {
    case queue = "QUEUE", merge = "MERGE", squash = "SQUASH", rebase = "REBASE"

    var label: String {
        switch self {
        case .queue: "Add to merge queue"
        case .merge: "Merge now (merge commit)"
        case .squash: "Merge now (squash)"
        case .rebase: "Merge now (rebase)"
        }
    }
}

struct MergeOffer: Equatable, Sendable {
    let id: String
    let key: String
    let head: String
    let base: String
    let actions: [MergeAction]

    var prompt: String { "Merge \(key) into \(base)?" }
}
public struct Annotation: Codable, Sendable {
    enum CodingKeys: String, CodingKey, CaseIterable {
        case emoji, priority, order, reviewRequestedAt, batchedForRollout, rollouts, lastSeenFeedbackAt, workingMarker, workingSince, workingElsewhere, autofixNotes
        case reviewedFeedback
    }

    private struct AnyKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    private static let known = Set(CodingKeys.allCases.map(\.stringValue))

    public var emoji: String = ""
    var priority: Priority = .normal
    var order: Int = 0
    var reviewRequestedAt: Date?
    var batchedForRollout = false
    var rollouts: [String: RolloutNote] = [:]
    var lastSeenFeedbackAt: Date?
    var reviewedFeedback: Set<String> = []
    var workingMarker: String?
    var workingSince: Date?
    var workingElsewhere = false
    var autofixNotes = ""
    var extras: [String: JSONValue] = [:]

    init(emoji: String = "", priority: Priority = .normal, order: Int = 0,
         reviewRequestedAt: Date? = nil, lastSeenFeedbackAt: Date? = nil,
         workingMarker: String? = nil, workingSince: Date? = nil) {
        self.emoji = emoji
        self.priority = priority
        self.order = order
        self.reviewRequestedAt = reviewRequestedAt
        self.lastSeenFeedbackAt = lastSeenFeedbackAt
        self.workingMarker = workingMarker
        self.workingSince = workingSince
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        emoji = (try? container.decodeIfPresent(String.self, forKey: .emoji)) .flatMap { $0 } ?? ""
        priority = (try? container.decodeIfPresent(Priority.self, forKey: .priority)).flatMap { $0 } ?? .normal
        order = (try? container.decodeIfPresent(Int.self, forKey: .order)).flatMap { $0 } ?? 0
        reviewRequestedAt = Annotation.lenientDate(container, .reviewRequestedAt)
        batchedForRollout = (try? container.decodeIfPresent(Bool.self, forKey: .batchedForRollout)) ?? false
        rollouts = (try? container.decodeIfPresent([String: RolloutNote].self, forKey: .rollouts)) ?? [:]
        lastSeenFeedbackAt = Annotation.lenientDate(container, .lastSeenFeedbackAt)
        reviewedFeedback = (try? container.decode(Set<String>.self, forKey: .reviewedFeedback)) ?? []
        workingMarker = (try? container.decodeIfPresent(String.self, forKey: .workingMarker)).flatMap { $0 }
        workingSince = Annotation.lenientDate(container, .workingSince)
        workingElsewhere = (try? container.decodeIfPresent(Bool.self, forKey: .workingElsewhere)).flatMap { $0 } ?? false
        autofixNotes = (try? container.decodeIfPresent(String.self, forKey: .autofixNotes)).flatMap { $0 } ?? ""

        let everything = try decoder.container(keyedBy: AnyKey.self)
        for key in everything.allKeys where !Annotation.known.contains(key.stringValue) {
            if let value = try? everything.decode(JSONValue.self, forKey: key) {
                extras[key.stringValue] = value
            }
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(emoji, forKey: .emoji)
        try container.encode(priority, forKey: .priority)
        try container.encode(order, forKey: .order)
        try container.encodeIfPresent(reviewRequestedAt, forKey: .reviewRequestedAt)
        if batchedForRollout { try container.encode(true, forKey: .batchedForRollout) }
        if !rollouts.isEmpty { try container.encode(rollouts, forKey: .rollouts) }
        try container.encodeIfPresent(lastSeenFeedbackAt, forKey: .lastSeenFeedbackAt)
        if !reviewedFeedback.isEmpty { try container.encode(reviewedFeedback.sorted(), forKey: .reviewedFeedback) }
        if workingElsewhere { try container.encode(true, forKey: .workingElsewhere) }
        if !autofixNotes.isEmpty { try container.encode(autofixNotes, forKey: .autofixNotes) }
        try container.encodeIfPresent(workingMarker, forKey: .workingMarker)
        try container.encodeIfPresent(workingSince, forKey: .workingSince)

        var others = encoder.container(keyedBy: AnyKey.self)
        for (key, value) in extras where !Annotation.known.contains(key) {
            try others.encode(value, forKey: AnyKey(stringValue: key))
        }
    }

    public func date(_ key: String) -> Date? {
        switch extras[key] {
        case .number(let seconds): return Date(timeIntervalSinceReferenceDate: seconds)
        case .string(let text): return ISO8601DateFormatter().date(from: text)
        default: return nil
        }
    }

    public mutating func setDate(_ date: Date?, for key: String) {
        extras[key] = date.map { .number($0.timeIntervalSinceReferenceDate) }
    }

    private static func lenientDate(_ container: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> Date? {
        if let value = try? container.decodeIfPresent(Date.self, forKey: key) { return value }
        if let text = (try? container.decodeIfPresent(String.self, forKey: key)).flatMap({ $0 }) {
            return ISO8601DateFormatter().date(from: text)
        }
        if let seconds = (try? container.decodeIfPresent(Double.self, forKey: key)).flatMap({ $0 }) {
            return Date(timeIntervalSinceReferenceDate: seconds)
        }
        return nil
    }
}

enum SortMode: String, CaseIterable, Identifiable, Codable {
    case custom
    case priority
    case repository
    case updated

    var id: String { rawValue }

    var label: String {
        switch self {
        case .custom: return "Manual"
        case .priority: return "Priority"
        case .repository: return "Repository"
        case .updated: return "Date Updated"
        }
    }
}
