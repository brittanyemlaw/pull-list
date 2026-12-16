import Foundation

struct CheckRunKey: Hashable, Sendable {
    let repo: String
    let sha: String
    let name: String
}

actor CheckRunCache {
    static let shared = CheckRunCache()

    private struct Entry {
        let context: CheckContext
        let fetchedAt: Date
    }

    private var entries: [CheckRunKey: Entry] = [:]
    private let failedTTL: TimeInterval = 120
    private let maxConcurrent = 8

    func lookup(_ keys: [CheckRunKey]) async -> [CheckRunKey: CheckContext] {
        var result: [CheckRunKey: CheckContext] = [:]
        var stale: [CheckRunKey] = []
        for key in Set(keys) {
            if let entry = entries[key], isFresh(entry) {
                result[key] = entry.context
            } else {
                stale.append(key)
            }
        }

        for start in stride(from: 0, to: stale.count, by: maxConcurrent) {
            let chunk = stale[start..<min(start + maxConcurrent, stale.count)]
            await withTaskGroup(of: (CheckRunKey, CheckContext?).self) { group in
                for key in chunk {
                    group.addTask {
                        (key, await GitHubClient.checkRuns(repo: key.repo, sha: key.sha, name: key.name))
                    }
                }
                for await (key, context) in group {
                    guard let context else { continue }
                    entries[key] = Entry(context: context, fetchedAt: Date())
                    result[key] = context
                }
            }
        }

        let live = Set(keys.map(\.sha))
        entries = entries.filter { live.contains($0.key.sha) }
        return result
    }

    private func isFresh(_ entry: Entry) -> Bool {
        if entry.context.runs == 0 { return Date().timeIntervalSince(entry.fetchedAt) < failedTTL }
        guard entry.context.status == "COMPLETED" else { return false }
        if entry.context.outcome == .success { return true }
        return Date().timeIntervalSince(entry.fetchedAt) < failedTTL
    }
}
