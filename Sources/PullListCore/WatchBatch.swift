import Foundation

struct WatchPull: Codable, Equatable, Sendable {
    let key: String
    let flags: [String]?
    var mergedAt: Date?
    var issues: [String] = []

    var repo: String { String(key.prefix { $0 != "#" }) }
}

struct WatchBatch: Codable, Equatable, Sendable {
    let account: String
    let id: String
    let issues: [String]
    let pulls: [WatchPull]
    let percentages: [String: Decimal]
    let confirmedAt: Date?
    var revision: UUID?

    func validate() throws {
        guard !pulls.isEmpty, pulls.allSatisfy({ $0.mergedAt != nil }) else {
            throw GitHubError(message: "No verified merged pull requests.")
        }
        let covered = Set(pulls.flatMap(\.issues).map { $0.lowercased() })
        let missing = issues.filter { !covered.contains($0.lowercased()) }
        guard missing.isEmpty else {
            throw GitHubError(message: "No verified merged pull request for \(missing.joined(separator: ", ")).")
        }
    }
}

extension BatchPulls {
    var watchBatch: WatchBatch {
        let work = shipped.map {
            WatchPull(key: $0.id, flags: $0.flags?.sorted(), mergedAt: $0.merge?.mergedAt, issues: $0.issues.sorted())
        }
        let current = progress?.targets == RolloutTargets(self) ? progress : nil
        return WatchBatch(account: account, id: batch.uuidString, issues: issues.sorted(),
                          pulls: work.sorted { $0.key < $1.key }, percentages: current?.percentages ?? [:],
                          confirmedAt: current?.confirmedAt, revision: current?.revision)
    }
}

extension AppState {
    var watchBatches: [WatchBatch] {
        batchPulls.filter { !$0.issues.isEmpty || $0.pulls.contains(where: \.included) }.map(\.watchBatch)
    }
}
