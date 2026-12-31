import Foundation
import Testing
@testable import PullListCore

@MainActor struct WatchScheduleTests {
    private func preview(defaults: UserDefaults? = nil) throws -> AppState {
        let issues = [1, 2].map { item($0, "Example", .none, .none, issue: true) }
        let state = AppState(previewItems: issues, previewDefaults: defaults)
        state.workflow.rolloutBatching = true
        for issue in issues {
            _ = try #require(state.createBatch(issue.title, adding: issue))
            state.annotations["team/api#\(issue.number)", default: Annotation()].rollouts["preview"] =
                RolloutNote(issue: issue.key, fromBuild: true, flags: ["gate"],
                            merge: VerifiedMerge(url: "https://github.com/team/api/pull/\(issue.number)", mergedAt: .now))
        }
        return state
    }

    @Test func missedChecksAreNotReplayedOrCountedTwice() {
        let start = Date.now
        var watch = WatchWindow(start: start)
        let wake = watch.due(at: start.addingTimeInterval(1500))
        #expect(!wake)
        #expect(watch.missed == 3)
        let next = watch.due(at: start.addingTimeInterval(1802))
        let expired = watch.due(at: start.addingTimeInterval(7200))
        let later = watch.due(at: start.addingTimeInterval(8000))
        #expect(next && !expired && !later)
        #expect(watch.missed == 12)
    }

    @Test func restoredWindowsTrackGapsWhileWaitingForSync() throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let state = try preview(defaults: defaults)
        let batch = try #require(state.watchBatches.first)
        let now = Date.now
        #expect(state.watches.control(.start, batch: batch, at: now))
        try state.watches.save()
        try state.watches.restore()

        for (offset, missed) in [(0.0, 0), (1500, 3), (1500, 3), (7200, 12)] {
            state.watches.tick(state: state, synced: false, now: now.addingTimeInterval(offset)) { _ in
                Issue.record("Ran before sync")
                return WatchReport(findings: [])
            }
            #expect(state.watches.tasks.isEmpty)
            let saved = WatchSchedule(defaults: defaults)
            try saved.restore()
            let window = try #require(saved.windows[batch.account]?[batch.id])
            #expect(window.missed == missed)
            #expect(window.expired == (offset == 7200))
        }
    }

    @Test func changedWorkKeepsMissesFromThePreviousSchedule() async throws {
        let state = try preview()
        let batch = try #require(state.watchBatches.first)
        let key = try #require(batch.pulls.first?.key)
        let start = Date.now
        #expect(state.watches.control(.start, batch: batch, at: start))
        state.watches.tick(state: state, now: start) { _ in WatchReport(findings: []) }
        let first = try #require(state.watches.tasks[batch.id])
        await first.value

        state.annotations[key]?.rollouts["preview"]?.flags = ["different"]
        let refresh = start.addingTimeInterval(1500)
        state.watches.tick(state: state, now: refresh) { _ in WatchReport(findings: []) }
        let changed = try #require(state.watches.tasks[batch.id])
        await changed.value
        let window = try #require(state.watches.windows[batch.account]?[batch.id])
        #expect(window.missed == 2)
        #expect(window.lastCheckStarted == refresh)
        #expect(window.next == refresh.addingTimeInterval(600))
    }

    @Test func relaunchResumesOnlyUnexpiredWindows() async throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let state = try preview(defaults: defaults)
        let now = Date.now
        let first = try #require(state.watchBatches.first)
        let second = try #require(state.watchBatches.last)
        #expect(state.watches.control(.start, batch: first, at: now.addingTimeInterval(-8000)))
        #expect(state.watches.control(.start, batch: second, at: now))
        state.watches.tick(state: state, now: now) { _ in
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
        state.watches.tick(state: state, now: now.addingTimeInterval(600)) { request in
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

    @Test func stoppingDuringACheckRecordsTheInterruption() async throws {
        let state = try preview()
        let batch = try #require(state.watchBatches.first)
        let now = Date.now
        #expect(state.watches.control(.start, batch: batch, at: now))
        state.watches.tick(state: state, now: now) { _ in
            #expect(state.watches.control(.stop, batch: batch, at: now))
            return WatchReport(findings: [])
        }
        let task = try #require(state.watches.tasks[batch.id])
        await task.value
        let window = try #require(state.watches.windows[batch.account]?[batch.id])
        #expect(window.stopped)
        #expect(window.started == nil)
        #expect(window.missed == 1)
        #expect(window.failure == "Check interrupted.")
        #expect(window.report == nil)
    }

    @Test func capacityAndRestartNeverOverlapOrPublishCancelledAnswers() async throws {
        let state = try preview()
        let now = Date.now
        for batch in state.watchBatches {
            #expect(state.watches.control(.start, batch: batch, at: now))
        }
        var calls = 0
        let run: @MainActor (WatchRequest) async throws -> WatchReport = { _ in
            calls += 1
            try? await Task.sleep(for: .seconds(30))
            return WatchReport(findings: [])
        }
        state.watches.tick(state: state, now: now, run: run)
        for _ in 0..<100 where calls == 0 { await Task.yield() }
        state.watches.tick(state: state, now: now, run: run)
        #expect(calls == 1)
        let pending = Array(state.watches.tasks.values)
        #expect(pending.count == 2)
        for batch in state.watchBatches {
            #expect(state.watches.control(.restart, batch: batch, at: .now))
        }

        for task in pending { await task.value }
        #expect(state.watches.windows["preview"]?.values.allSatisfy { $0.report == nil && $0.started == nil } == true)
    }

    @Test func closingOneBatchLeavesTheOtherRunning() throws {
        let state = try preview()
        let first = try #require(state.activeBatches.first?.id)
        let second = try #require(state.activeBatches.last?.id)
        for batch in state.watchBatches {
            #expect(state.controlWatch(.start, account: batch.account, batchID: batch.id))
        }
        try #require(state.closeBatch(first))
        #expect(state.watches.windows["preview"]?[first.uuidString] == nil)
        #expect(state.watches.windows["preview"]?[second.uuidString]?.active == true)
        #expect(!state.controlWatch(.restart, account: "preview", batchID: first.uuidString))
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
