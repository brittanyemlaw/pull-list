import Foundation
import Testing
@testable import PullListCore

struct WatchBatchTests {
    @Test func watchesOnlyShippedWorkIncludingStandalonePulls() throws {
        let merge = VerifiedMerge(url: "https://github.com/team/app/pull/1", mergedAt: .now)
        let direct = RolloutPull(id: "team/app#1", issues: [], mentions: [], direct: true,
                                 merge: merge, flags: ["gate"], status: nil)
        let pending = RolloutPull(id: "team/api#2", issues: [], mentions: [], direct: true,
                                  merge: nil, flags: nil, status: nil)
        let id = UUID()
        let group = BatchPulls(account: "test", batch: id, issues: [], pulls: [direct, pending], progress: nil)
        try group.watchBatch.validate()
        #expect(group.watchBatch.pulls.map(\.key) == ["team/app#1"])
        var progress = RolloutProgress(id: id, targets: RolloutTargets(group))
        let recorded = progress.record("12.5", for: "gate")
        try #require(recorded)
        progress.confirm()
        let staged = BatchPulls(account: "test", batch: id, issues: [], pulls: group.pulls, progress: progress)
        #expect(staged.watchBatch.percentages["gate"] == 12.5)
        #expect(staged.watchBatch.confirmedAt == progress.confirmedAt)
        let stale = BatchPulls(account: "test", batch: id, issues: ["team/app#3"], pulls: [direct], progress: progress)
        #expect(stale.watchBatch.confirmedAt == nil)
        #expect(throws: GitHubError.self) { try stale.watchBatch.validate() }
    }
}
