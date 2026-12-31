import Foundation
import Testing
@testable import PullListCore

@MainActor struct WatchScheduleTests {
    private func preview(defaults: UserDefaults? = nil) throws -> AppState {
        let issues = [1, 2].map { item($0, "Example", .none, .none, issue: true) }
        let state = AppState(previewItems: issues, previewDefaults: defaults)
        state.workflow.rolloutBatching = true
        for issue in issues {
            state.perform(.batchForRollout, on: issue)
            state.annotations["team/api#\(issue.number)", default: Annotation()].rollouts["preview"] =
                RolloutNote(issue: issue.key, fromBuild: true, flags: ["gate"],
                            merge: VerifiedMerge(url: "https://github.com/team/api/pull/\(issue.number)", mergedAt: .now))
        }
        return state
    }

    private func groups(_ state: AppState) -> [WatchBatch] {
        state.watchBatches.flatMap(\.pulls).map {
            WatchBatch(account: "preview", id: $0.key, issues: $0.issues, pulls: [$0], percentages: [:], confirmedAt: nil)
        }
    }

    @Test func missedChecksAreNotReplayedOrCountedTwice() {
        let start = Date.now
        var watch = WatchWindow(start: start)
        #expect(!watch.due(at: start.addingTimeInterval(1500)))
        #expect(watch.missed == 3)
        #expect(watch.due(at: start.addingTimeInterval(1802)))
        #expect(!watch.due(at: start.addingTimeInterval(7200)))
        #expect(!watch.due(at: start.addingTimeInterval(8000)))
        #expect(watch.missed == 12)
    }

    @Test func relaunchResumesOnlyUnexpiredWindows() async throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let state = try preview(defaults: defaults)
        let now = Date.now
        let first = try #require(groups(state).first)
        let second = try #require(groups(state).last)
        #expect(state.watches.control(.start, batch: first, at: now.addingTimeInterval(-8000)))
        #expect(state.watches.control(.start, batch: second, at: now))
        state.watches.tick(state: state, now: now, work: groups) { _ in
            Issue.record("Cancelled check ran")
            return WatchReport(findings: [])
        }
        let task = try #require(state.watches.tasks[second.id])
        try state.watches.save()
        state.watches.cancel()
        await task.value
        try state.watches.restore()
        #expect(state.watches.windows["preview"]?[first.id]?.expired == true)
        #expect(state.watches.windows["preview"]?[second.id]?.missed == 1)
        state.watches.tick(state: state, now: now.addingTimeInterval(600), work: groups) { request in
            #expect(request.batch == second)
            return WatchReport(findings: [])
        }
        #expect(state.watches.tasks.count == 1)
        let resumed = try #require(state.watches.tasks[second.id])
        await resumed.value
        let window = try #require(state.watches.windows["preview"]?[second.id])
        #expect(window.covered == second)
        #expect(window.lastCheckStarted == now.addingTimeInterval(600))
    }

    @Test func capacityAndRestartNeverOverlapOrPublishCancelledAnswers() async throws {
        let state = try preview()
        let now = Date.now
        for batch in groups(state) {
            #expect(state.watches.control(.start, batch: batch, at: now))
        }
        var calls = 0
        let run: @MainActor (WatchRequest) async throws -> WatchReport = { _ in
            calls += 1
            try? await Task.sleep(for: .seconds(30))
            return WatchReport(findings: [])
        }
        state.watches.tick(state: state, now: now, work: groups, run: run)
        for _ in 0..<100 where calls == 0 { await Task.yield() }
        state.watches.tick(state: state, now: now, work: groups, run: run)
        #expect(calls == 1)
        let pending = Array(state.watches.tasks.values)
        #expect(pending.count == 2)
        for batch in groups(state) {
            #expect(state.watches.control(.restart, batch: batch, at: .now))
        }
        for task in pending { await task.value }
        #expect(state.watches.windows["preview"]?.values.allSatisfy { $0.report == nil && $0.started == nil } == true)
    }

    @Test func staleResultsAreInvalidatedByChangedFlagsAndAccountSwitch() async throws {
        let state = try preview()
        let batch = try #require(state.watchBatches.first)
        let key = try #require(batch.pulls.first?.key)
        let now = Date.now
        #expect(state.watches.control(.start, batch: batch, at: now))
        state.watches.tick(state: state, now: now) { _ in
            state.annotations[key]?.rollouts["preview"]?.flags = ["different"]
            return WatchReport(findings: [])
        }
        let old = try #require(state.watches.tasks[batch.id])
        await old.value
        #expect(state.watches.windows["preview"]?[batch.id]?.report == nil)
        state.watches.tick(state: state, now: now) { _ in
            state.rolloutAccount = "other"
            return WatchReport(findings: [])
        }
        let changed = try #require(state.watches.tasks[batch.id])
        await changed.value
        #expect(state.rolloutAccount == "other")
        #expect(state.watches.windows["preview"]?[batch.id]?.lastSuccess == nil)
        #expect(state.watches.windows["preview"]?[batch.id]?.started == nil)
    }
}
