import Foundation

struct RolloutNote: Codable, Equatable, Sendable {
    var batchTitle: String?
    var issue: String?
    var fromBuild: Bool?
    var flags: [String]?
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

struct RolloutRow: Identifiable, Sendable {
    let id: String
    let title: String
    let verified: Bool
    let reports: [Report]

    struct Report: Identifiable, Sendable {
        let id: String
        let issue: String
        let flags: [String]?
    }

    var exceptions: [Report] { reports.filter { $0.flags?.isEmpty != false } }
}

struct RolloutSection: Identifiable, Sendable {
    let id: UUID
    let name: String
    let rows: [RolloutRow]
    var flags: [Flag]

    struct Flag: Identifiable, Sendable {
        let id: String
        let reports: [RolloutRow.Report]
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
        let reports = Dictionary(grouping: annotations.compactMap { key, annotation -> RolloutRow.Report? in
            guard let note = annotation.rollouts[account], let issue = note.issue else { return nil }
            return .init(id: key, issue: issue, flags: note.flags)
        }, by: { $0.issue.lowercased() })
        var sections = activeBatches.map { batch in
            let rows = batch.members.sorted { $0.key < $1.key }.map { key, member in
                RolloutRow(id: key, title: member.title, verified: verifiedBatch.contains(key),
                           reports: (reports[key.lowercased()] ?? []).sorted { $0.id < $1.id })
            }
            var grouped: [String: [RolloutRow.Report]] = [:]
            for report in rows.flatMap(\.reports) {
                for flag in Set(report.flags ?? []) { grouped[flag, default: []].append(report) }
            }
            let flags = grouped.sorted { $0.key < $1.key }.map { RolloutSection.Flag(id: $0.key, reports: $0.value) }
            return RolloutSection(id: batch.id, name: batch.name, rows: rows, flags: flags)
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
            note.issue = issue
            note.fromBuild = true
            if let flags = pull.flags { note.flags = flags }
            self[key, default: Annotation(order: Int.max / 2)].rollouts[account] = note
        }
    }

    mutating func claimRollouts(from pending: String, for account: String) {
        for key in keys where self[key]?.rollouts[pending] != nil {
            guard let report = self[key]?.rollouts.removeValue(forKey: pending) else { continue }
            var note = self[key]?.rollouts[account] ?? RolloutNote()
            if report.fromBuild == true {
                note.issue = report.issue
                note.fromBuild = true
            }
            if let flags = report.flags { note.flags = flags }
            self[key]?.rollouts[account] = note
        }
    }

    mutating func linkPulls(_ items: [WorkItem], account: String) {
        let issues = [String: String](uniqueKeysWithValues: items.filter(\.isIssue).map { ($0.id, $0.key) })
        for pr in items where !pr.isIssue {
            guard let parent = pr.parentID, let issue = issues[parent] else { continue }
            let key = pullKey(pr.key)
            var note = self[key]?.rollouts[account] ?? RolloutNote()
            guard note.fromBuild != true, note.issue != issue else { continue }
            note.issue = issue
            self[key, default: Annotation()].rollouts[account] = note
        }
    }
}
