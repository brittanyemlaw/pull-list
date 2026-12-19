import Foundation

struct RolloutNote: Codable, Equatable, Sendable {
    var issue: String?
    var fromBuild: Bool?
    var flags: [String]?
}

struct RolloutFlags: Equatable {
    let names: [String]
    let incomplete: Bool

    init(_ reports: [RolloutNote]) {
        names = Set(reports.flatMap { $0.flags ?? [] }).sorted()
        incomplete = reports.isEmpty || reports.contains { $0.flags == nil }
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
