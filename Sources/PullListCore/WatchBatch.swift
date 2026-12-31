import Foundation

struct WatchPull: Codable, Equatable, Sendable {
    let key: String
    let flags: [String]?
    var issue: String?

    var repo: String { String(key.prefix { $0 != "#" }) }

    func isMerged(get: @Sendable (String) async throws -> Data) async throws -> Bool {
        guard let parts = key.wholeMatch(of: /([\w.-]+\/[\w.-]+)#([1-9][0-9]*)/),
              RepositoryScope(repository: repo) != nil else {
            throw GitHubError(message: "Invalid pull request key: \(key)")
        }
        let data = try await get("repos/\(repo)/pulls/\(parts.2)")
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let url = json["html_url"] as? String,
              url.lowercased() == "https://github.com/\(repo.lowercased())/pull/\(parts.2)",
              let state = json["state"] as? String, state == "closed" || state == "open" else {
            throw GitHubError(message: "Couldn't verify pull request \(key)")
        }
        if json["merged_at"] is NSNull { return false }
        guard state == "closed", let date = json["merged_at"] as? String,
              ISO8601DateFormatter().date(from: date) != nil else {
            throw GitHubError(message: "Couldn't verify merge status for \(key)")
        }
        return true
    }
}

struct WatchBatch: Codable, Equatable, Sendable {
    let account: String
    let id: String
    let issues: [String]
    let pulls: [WatchPull]
    let percentages: [String: Decimal]
    let confirmedAt: Date?

    func verified() async throws -> WatchBatch {
        try await verified { try await API.rest("GET", $0) }
    }

    func verified(get: @Sendable (String) async throws -> Data) async throws -> WatchBatch {
        var merged: [WatchPull] = []
        for pull in pulls {
            try Task.checkCancellation()
            if try await pull.isMerged(get: get) { merged.append(pull) }
        }
        guard !merged.isEmpty else { throw GitHubError(message: "No verified merged pull requests") }
        let covered = Set(merged.compactMap { $0.issue?.lowercased() })
        let uncovered = issues.filter { !covered.contains($0.lowercased()) }
        guard uncovered.isEmpty else {
            throw GitHubError(message: "No verified merged pull request for \(uncovered.joined(separator: ", "))")
        }
        return WatchBatch(account: account, id: id, issues: issues, pulls: merged,
                          percentages: percentages, confirmedAt: confirmedAt)
    }
}

extension AppState {
    var watchBatches: [WatchBatch] {
        guard let rows = rolloutRows, let account = rolloutAccount else { return [] }
        var candidates: [String: [WatchPull]] = [:]
        for (key, annotation) in annotations {
            guard let note = annotation.rollouts[account], let issue = note.issue else { continue }
            candidates[issue.lowercased(), default: []].append(
                WatchPull(key: key, flags: note.flags?.sorted(), issue: issue)
            )
        }
        return Dictionary(grouping: rows, by: \.batchID).map { id, members in
            let issues = members.map(\.id).sorted()
            let pulls = issues.flatMap { candidates[$0.lowercased()] ?? [] }.sorted { $0.key < $1.key }
            return WatchBatch(account: account, id: id, issues: issues, pulls: pulls,
                              percentages: [:], confirmedAt: nil)
        }.sorted { $0.id < $1.id }
    }
}
