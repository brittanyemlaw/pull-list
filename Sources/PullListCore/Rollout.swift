import Foundation

struct RolloutNote: Codable, Equatable, Sendable {
    var batchTitle: String?
    var issue: String?
    var fromBuild: Bool?
    var flags: [String]?
    var manualFlags: [String]?
    var merge: VerifiedMerge?
    var associations: [String: PullSource]?
    var directBatches: Set<UUID>?

    var effectiveFlags: [String]? { manualFlags ?? flags }

    var links: [String: PullSource] {
        var result = associations ?? [:]
        if let issue, result[issue.lowercased()] == nil {
            result[issue.lowercased()] = fromBuild == true ? .build : .unknown
        }
        return result
    }

    mutating func link(_ key: String, via source: PullSource) {
        var all = links
        let id = key.lowercased()
        if let old = all[id], old.rawValue >= source.rawValue { return }
        all[id] = source
        associations = all
        if issue == nil || source == .build {
            issue = key
            fromBuild = source == .build
        }
    }
}

enum PullSource: Int, Codable, Sendable {
    case unknown, mention, confirmed, connected, build

    var needsConfirmation: Bool { self == .unknown || self == .mention }
}

struct VerifiedMerge: Codable, Equatable, Sendable {
    let url: String
    let mergedAt: Date
}

struct IssuePull: Codable, Hashable, Sendable {
    let key: String
    let source: PullSource
}

struct RolloutTargets: Codable, Equatable, Sendable {
    struct Report: Codable, Equatable, Sendable {
        let shipped: Bool
        let flags: Set<String>?
    }

    let issues: Set<String>
    let reports: [String: Report]

    init(_ group: BatchPulls) {
        issues = Set(group.issues.map { $0.lowercased() })
        var targets: [String: Report] = [:]
        for pull in group.pulls where pull.included {
            targets[pull.id.lowercased()] = Report(shipped: pull.shipped, flags: pull.shipped ? pull.flags.map(Set.init) : nil)
        }
        reports = targets
    }

    var flags: Set<String> { Set(reports.values.flatMap { $0.flags ?? [] }) }
}

struct RolloutProgress: Codable, Equatable, Sendable {
    let id: UUID
    private(set) var revision = UUID()
    private(set) var targets: RolloutTargets
    private(set) var percentages: [String: Decimal] = [:]
    private(set) var confirmedAt: Date?

    init(id: UUID, targets: RolloutTargets) {
        self.id = id
        self.targets = targets
    }

    mutating func reconcile(_ updated: RolloutTargets) {
        guard targets != updated else { return }
        targets = updated
        let flags = updated.flags
        percentages = percentages.filter { flags.contains($0.key) }
        confirmedAt = nil
        revision = UUID()
    }

    static func percentage(_ text: String) -> Decimal? {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard input.wholeMatch(of: /(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)/) != nil,
              let value = Decimal(string: input, locale: Locale(identifier: "en_US_POSIX")),
              (0...100).contains(value) else { return nil }
        return value
    }

    mutating func record(_ text: String, for flag: String) -> Bool {
        guard targets.flags.contains(flag), let value = Self.percentage(text) else { return false }
        if percentages[flag] != value {
            percentages[flag] = value
            confirmedAt = nil
            revision = UUID()
        }
        return true
    }

    mutating func confirm() {
        guard confirmedAt == nil else { return }
        confirmedAt = .now
        revision = UUID()
    }
}

struct AnnotationStore: Codable {
    var annotations: [String: Annotation]
    var batches: [String: [RolloutBatch]]

    static func decode(_ data: Data) throws -> Self {
        let decoder = JSONDecoder()
        if (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["batches"] != nil {
            return try decoder.decode(Self.self, from: data)
        }
        return Self(annotations: try decoder.decode([String: Annotation].self, from: data), batches: [:])
    }
}

struct RolloutBatch: Codable, Identifiable, Sendable {
    struct Member: Codable, Sendable {
        var id = UUID()
        var title: String
    }

    var id = UUID()
    var name: String
    var members: [String: Member] = [:]
    var closed = false
    var progress: RolloutProgress?
}

struct BatchEditor: Identifiable {
    let id = UUID()
    let revision: UUID
    var issue: WorkItem?
    var rename: UUID?
    var name = ""
}

struct RolloutLink: Identifiable, Sendable {
    let id: String
    var pull = false

    var url: URL? {
        guard let parts = id.wholeMatch(of: /([\w.-]+\/[\w.-]+)#([1-9][0-9]*)/),
              RepositoryScope(repository: String(parts.1)) != nil else { return nil }
        return URL(string: "https://github.com/\(parts.1)/\(pull ? "pull" : "issues")/\(parts.2)")
    }
}

extension AppState {
    func reconcileRollout(account: String) {
        for group in rolloutGroups(account: account) {
            let targets = RolloutTargets(group)
            var progress = group.progress
            if targets.issues.isEmpty && targets.reports.isEmpty {
                progress = nil
            } else if progress == nil {
                progress = RolloutProgress(id: group.batch, targets: targets)
            } else {
                progress?.reconcile(targets)
            }
            if progress != group.progress, let index = batches[account]?.firstIndex(where: { $0.id == group.batch }) {
                batches[account]?[index].progress = progress
            }
        }
        updateWatches()
    }

    enum RolloutAction {
        case record(flag: String, percentage: String)
        case confirm
    }

    func updateRollout(_ action: RolloutAction, account: String, batch: UUID, revision: UUID) -> Bool {
        guard signedIn, workflow.rolloutBatching, rolloutAccount == account,
              let group = batchPulls.first(where: { $0.batch == batch }),
              var progress = group.progress, progress.revision == revision,
              progress.targets == RolloutTargets(group) else { return false }
        switch action {
        case .record(let flag, let text):
            guard progress.record(text, for: flag) else { return false }
        case .confirm:
            progress.confirm()
        }
        guard let index = batches[account]?.firstIndex(where: { $0.id == batch }) else { return false }
        batches[account]?[index].progress = progress
        guard save() else {
            batches[account]?[index].progress = group.progress
            return false
        }
        updateWatches()
        return true
    }
}

struct RolloutRow: Identifiable, Sendable {
    let id: String
    let title: String
    let verified: Bool
    let reports: [RolloutPull]

    var exceptions: [RolloutPull] { reports.filter { $0.flags?.isEmpty != false } }
}

struct RolloutSection: Identifiable, Sendable {
    let id: UUID
    let group: BatchPulls
    let name: String
    let rows: [RolloutRow]
    var flags: [Flag]
    var watch: WatchWindow?

    struct Flag: Identifiable, Sendable {
        let id: String
        let reports: [RolloutPull]
        var shared: [String] = []
    }
}

struct RolloutSnapshot: Sendable {
    let revision: UUID
    let sections: [RolloutSection]
}

extension AppState {
    var activeBatches: [RolloutBatch] {
        guard let account = rolloutAccount else { return [] }
        return batches[account]?.filter { !$0.closed } ?? []
    }

    func membership(_ key: String) -> (batch: UUID, key: String, member: RolloutBatch.Member)? {
        for batch in activeBatches {
            if let member = batch.members[key] { return (batch.id, key, member) }
            if let entry = batch.members.first(where: { $0.key.lowercased() == key.lowercased() }) {
                return (batch.id, entry.key, entry.value)
            }
        }
        return nil
    }

    func isBatched(_ pr: WorkItem) -> Bool {
        pr.isIssue && membership(pr.key) != nil
    }

    var rollout: RolloutSnapshot? {
        guard signedIn, workflow.rolloutBatching, let account = rolloutAccount else { return nil }
        var sections = zip(activeBatches, rolloutGroups(account: account)).map { batch, group in
            var reports: [String: [RolloutPull]] = [:]
            var grouped: [String: [RolloutPull]] = [:]
            for pull in group.shipped {
                for issue in pull.issues {
                    reports[issue, default: []].append(pull)
                }
                for flag in pull.flags ?? [] {
                    grouped[flag, default: []].append(pull)
                }
            }
            let rows = batch.members.sorted { $0.key < $1.key }.map { key, member in
                RolloutRow(id: key, title: member.title, verified: verifiedBatch.contains(key),
                           reports: reports[key] ?? [])
            }
            let flags = grouped.sorted { $0.key < $1.key }.map { RolloutSection.Flag(id: $0.key, reports: $0.value) }
            return RolloutSection(id: batch.id, group: group, name: batch.name, rows: rows, flags: flags,
                                  watch: watches.windows[account]?[batch.id.uuidString])
        }
        let owners = Dictionary(grouping: sections.flatMap { section in
            section.flags.map { (flag: $0.id, batch: section.id, name: section.name) }
        }, by: \.flag)
        for i in sections.indices {
            let id = sections[i].id
            for j in sections[i].flags.indices {
                let flag = sections[i].flags[j].id
                sections[i].flags[j].shared = owners[flag, default: []].filter { $0.batch != id }.map(\.name)
            }
        }
        return RolloutSnapshot(revision: batchRevision, sections: sections)
    }
}

extension GitHubClient {
    static func rolloutPull(_ key: String) async throws -> VerifiedMerge? {
        guard let parts = key.wholeMatch(of: /([\w.-]+\/[\w.-]+)#([1-9][0-9]*)/),
              RepositoryScope(repository: String(parts.1)) != nil else { throw GitHubError(message: "Invalid PR") }
        let data = try await API.rest("GET", "repos/\(parts.1)/pulls/\(parts.2)")
        return try rolloutPullResponse(data, key: key)
    }

    static func rolloutPullResponse(_ data: Data, key: String) throws -> VerifiedMerge? {
        struct Response: Decodable {
            let html_url: String
            let number: Int
            let merged: Bool
            let merged_at: Date?
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let response = try decoder.decode(Response.self, from: data)
        guard let pull = BuildPull(["url": response.html_url]), pull.key.lowercased() == key.lowercased(),
              key.hasSuffix("#\(response.number)"), response.merged == (response.merged_at != nil) else {
            throw GitHubError(message: "Couldn't verify \(key)")
        }
        guard let date = response.merged_at else { return nil }
        return VerifiedMerge(url: pull.url, mergedAt: date)
    }

    enum BatchIssue: Equatable {
        case open(String), closed
    }

    static func batchIssue(_ key: String) async throws -> BatchIssue {
        guard let parts = key.wholeMatch(of: /([\w.-]+\/[\w.-]+)#([1-9][0-9]*)/),
              RepositoryScope(repository: String(parts.1)) != nil else { throw GitHubError(message: "invalid issue key") }
        let data = try await API.rest("GET", "repos/\(parts.1)/issues/\(parts.2)")
        return try batchIssueResponse(data, key: key)
    }

    static func batchIssueResponse(_ data: Data, key: String) throws -> BatchIssue {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["pull_request"] == nil, let url = json["html_url"] as? String,
              let match = url.wholeMatch(of: /https:\/\/github\.com\/([\w.-]+\/[\w.-]+)\/issues\/(\d+)/),
              "\(match.1)#\(match.2)".lowercased() == key.lowercased() else {
            throw GitHubError(message: "couldn't verify \(key)")
        }
        if json["state"] as? String == "closed" { return .closed }
        guard json["state"] as? String == "open", let title = json["title"] as? String else {
            throw GitHubError(message: "missing issue details for \(key)")
        }
        return .open(title)
    }
}

struct BuildPull {
    let url: String
    let key: String
    let flags: [String]?

    init?(_ entry: [String: Any]) {
        guard let url = entry["url"] as? String,
              let match = url.wholeMatch(of: /https:\/\/github\.com\/([\w.-]+\/[\w.-]+)\/pull\/([1-9][0-9]*)\/?/),
              RepositoryScope(repository: String(match.1)) != nil else { return nil }
        self.url = url
        key = "\(match.1)#\(match.2)"
        flags = AgentPrompt.flags(in: entry)
    }
}

extension AgentPrompt {
    static func flags(in object: [String: Any]) -> [String]? {
        guard let list = object["featureFlags"] as? [String] else { return nil }
        let trimmed = list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !trimmed.contains("") else { return nil }
        return Set(trimmed).sorted()
    }

    static func fixFlags(_ message: String) -> [String]? {
        for case let object? in jsonObjects(in: message).reversed() where object["issues"] is [[String: Any]] {
            return flags(in: object)
        }
        return nil
    }

    static func buildPulls(_ message: String) -> [BuildPull] {
        for case let object? in jsonObjects(in: message).reversed() {
            if let entries = object["pullRequests"] as? [Any] {
                return entries.compactMap { ($0 as? [String: Any]).flatMap(BuildPull.init) }
            }
        }
        return []
    }
}

extension Dictionary where Key == String, Value == Annotation {
    func pullKey(_ key: String) -> String {
        self[key] != nil ? key : keys.first { $0.lowercased() == key.lowercased() } ?? key
    }

    mutating func record(_ pulls: [BuildPull], issue: String, account: String) {
        for pull in pulls {
            let key = pullKey(pull.key)
            var note = self[key]?.rollouts[account] ?? RolloutNote()
            note.link(issue, via: .build)
            if let flags = pull.flags { note.flags = flags }
            self[key, default: Annotation(order: Int.max / 2)].rollouts[account] = note
        }
    }

    mutating func claimRollouts(from pending: String, for account: String) {
        for key in keys where self[key]?.rollouts[pending] != nil {
            guard let report = self[key]?.rollouts.removeValue(forKey: pending) else { continue }
            var note = self[key]?.rollouts[account] ?? RolloutNote()
            for (issue, source) in report.links {
                note.link(issue, via: source)
            }
            if let flags = report.flags { note.flags = flags }
            self[key]?.rollouts[account] = note
        }
    }

    mutating func linkPulls(_ items: [WorkItem], account: String) {
        let issues = [String: String](uniqueKeysWithValues: items.filter(\.isIssue).map { ($0.id, $0.key) })
        for issue in items where issue.isIssue {
            for pull in issue.issuePulls ?? [] {
                let key = pullKey(pull.key)
                self[key, default: Annotation()].rollouts[account, default: RolloutNote()].link(issue.key, via: pull.source)
            }
        }
        for pr in items where !pr.isIssue {
            guard let parent = pr.parentID, let issue = issues[parent] else { continue }
            let key = pullKey(pr.key)
            var note = self[key]?.rollouts[account] ?? RolloutNote()
            note.link(issue, via: .unknown)
            self[key, default: Annotation()].rollouts[account] = note
        }
    }
}
