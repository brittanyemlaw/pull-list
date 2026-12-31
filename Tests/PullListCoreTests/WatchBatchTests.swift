import Foundation
import Testing
@testable import PullListCore

struct WatchBatchTests {
    @MainActor @Test func groupedMembershipSurvivesReloadAndIsAccountScoped() throws {
        let state = AppState(previewItems: [])
        state.workflow.rolloutBatching = true
        let legacy = try JSONDecoder().decode(RolloutNote.self, from: Data(#"{"batchTitle":"One"}"#.utf8))
        state.annotations["team/app#1", default: Annotation()].rollouts["preview"] = legacy
        state.annotations["team/app#2", default: Annotation()].rollouts["preview"] = RolloutNote(batchTitle: "Two")
        state.annotations["team/app#1"]?.rollouts["other"] = legacy
        state.annotations["team/api#3", default: Annotation()].rollouts["preview"] =
            RolloutNote(issue: "Team/App#1", flags: [])
        state.annotations["team/api#4", default: Annotation()].rollouts["other"] = RolloutNote(issue: "team/app#1")
        #expect(state.watchBatches.map(\.id) == ["default"])
        #expect(state.watchBatches.first?.issues == ["team/app#1", "team/app#2"])
        #expect(state.moveRollout("team/app#1", to: nil, newName: " First "))
        let row = try #require(state.rolloutRows?.first)
        #expect(row.batchName == "First")
        #expect(!row.verified)
        #expect(state.watchBatches.count == 2)
        #expect(state.moveRollout("team/app#2", to: row.batchID))
        state.annotations = try JSONDecoder().decode([String: Annotation].self, from: JSONEncoder().encode(state.annotations))
        #expect(state.watchBatches.map(\.id) == [row.batchID])
        #expect(state.watchBatches.first?.pulls.map(\.key) == ["team/api#3"])
        #expect(state.watchBatches.first?.pulls.first?.flags == [])
        state.rolloutAccount = "other"
        #expect(!state.moveRollout("team/app#1", to: row.batchID))
        #expect(state.watchBatches.first?.id == "default")
        #expect(state.watchBatches.first?.pulls.map(\.key) == ["team/api#4"])
        state.rolloutAccount = "preview"
        #expect(state.moveRollout("team/app#1", to: "default"))
        #expect(state.unbatch("team/app#2", account: "preview"))
        #expect(state.annotations["team/app#2"]?.rollouts["preview"]?.batchID == nil)
        #expect(state.watchBatches.map(\.id) == ["default"])
    }

    @Test func requiresVerifiedMergeForEveryIssue() async throws {
        let first = WatchPull(key: "team/app#3", flags: nil, issue: "team/app#1")
        let second = WatchPull(key: "team/api#4", flags: [], issue: "team/app#2")
        let batch = WatchBatch(account: "preview", id: "default", issues: ["team/app#1", "team/app#2"],
                               pulls: [second, first], percentages: [:], confirmedAt: nil)
        let merged = Data(#"{"html_url":"https://github.com/Team/API/pull/4","state":"closed","merged_at":"2026-01-01T01:00:00Z"}"#.utf8)
        let open = Data(#"{"html_url":"https://github.com/team/app/pull/3","state":"open","merged_at":null}"#.utf8)
        await #expect(throws: GitHubError.self) {
            try await batch.verified { $0 == "repos/team/api/pulls/4" ? merged : open }
        }
        await #expect(throws: GitHubError.self) {
            try await batch.verified { _ in merged }
        }
        await #expect(throws: GitHubError.self) {
            try await batch.verified { path in
                if path == "repos/team/api/pulls/4" { return merged }
                throw GitHubError(message: "Forbidden")
            }
        }
        let extra = WatchPull(key: first.key, flags: nil, issue: second.issue)
        let single = WatchBatch(account: batch.account, id: batch.id, issues: ["team/app#2"],
                                pulls: [second, extra], percentages: [:], confirmedAt: nil)
        let verified = try await single.verified { $0 == "repos/team/api/pulls/4" ? merged : open }
        #expect(verified.pulls == [second])
    }
}
