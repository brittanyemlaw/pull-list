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

struct RolloutRow: Identifiable, Sendable {
    let id: String
    let account: String
    let title: String
    let flags: RolloutFlags
    let shared: Set<String>
    let verified: Bool

    var url: URL? {
        guard let parts = id.wholeMatch(of: /([\w.-]+\/[\w.-]+)#([1-9][0-9]*)/),
              RepositoryScope(repository: String(parts.1)) != nil else { return nil }
        return URL(string: "https://github.com/\(parts.1)/issues/\(parts.2)")
    }

    var flagStatus: String? {
        if flags.incomplete { return flags.names.isEmpty ? "Flags not reported" : "Some PRs haven't reported flags" }
        return flags.names.isEmpty ? "No flags needed" : nil
    }
}

extension AppState {
    func isBatched(_ pr: WorkItem) -> Bool {
        guard let account = rolloutAccount else { return false }
        return annotations[pr.key]?.rollouts[account]?.batchTitle != nil
    }

    var rolloutRows: [RolloutRow]? {
        guard signedIn, workflow.rolloutBatching, let account = rolloutAccount else { return nil }
        let notes = annotations.compactMapValues { $0.rollouts[account] }
        var reports: [String: [RolloutNote]] = [:]
        for note in notes.values where note.merge != nil {
            for (issue, source) in note.links where !source.needsConfirmation {
                reports[issue, default: []].append(note)
            }
        }
        let batch = notes.compactMap { key, note -> (key: String, title: String, flags: RolloutFlags)? in
            guard let title = note.batchTitle else { return nil }
            return (key, title, RolloutFlags(reports[key.lowercased()] ?? []))
        }
        let counts = Dictionary(grouping: batch.flatMap(\.flags.names), by: { $0 })
        let shared = Set(counts.filter { $0.value.count > 1 }.keys)
        return batch.sorted { $0.key < $1.key }.map { item in
            RolloutRow(id: item.key, account: account, title: item.title, flags: item.flags,
                       shared: shared, verified: verifiedBatch.contains(item.key))
        }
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

struct RolloutFlags: Equatable, Sendable {
    let names: [String]
    let incomplete: Bool

    init(_ reports: [RolloutNote]) {
        names = Set(reports.flatMap { $0.effectiveFlags ?? [] }).sorted()
        incomplete = reports.isEmpty || reports.contains { $0.effectiveFlags == nil }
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
                self[key, default: Annotation(order: Int.max / 2)].rollouts[account, default: RolloutNote()].link(issue.key, via: pull.source)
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
