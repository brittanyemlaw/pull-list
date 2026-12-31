import Foundation
import Observation

enum WatchAction: String { case start, stop, extend, restart }

struct WatchWindow: Codable, Equatable, Sendable {
    static let interval: TimeInterval = 600
    static let duration: TimeInterval = 7200
    let start: Date
    var end: Date
    var next: Date
    var stopped = false
    var expired = false
    var missed = 0
    var started: Date?
    var lastSuccess: Date?
    var lastCheckStarted: Date?
    var targets: WatchBatch?
    var covered: WatchBatch?
    var failure: String?
    var report: WatchReport?

    init(start: Date) {
        self.start = start
        next = start
        end = start.addingTimeInterval(Self.duration)
    }

    var active: Bool { !stopped && !expired && Date() < end }
    var needsAttention: Bool {
        failure != nil || missed > 0 || (!stopped && !active)
            || report?.findings.contains { $0.status != .healthy || !$0.gaps.isEmpty } == true
    }

    mutating func interrupt() {
        guard started != nil else { return }
        started = nil
        missed += 1
        failure = "Check interrupted."
    }

    mutating func recordMissedChecks(at now: Date) {
        guard !stopped else { return }
        // Allow for timer jitter, but never replay a backlog after sleep.
        while next < end && (now >= end || now.timeIntervalSince(next) > 30) {
            missed += 1
            next.addTimeInterval(Self.interval)
        }
    }

    mutating func due(at now: Date) -> Bool {
        recordMissedChecks(at: now)
        return !stopped && started == nil && next <= now && now < end
    }

    mutating func reconcile(_ batch: WatchBatch, at now: Date) {
        guard targets != batch else { return }
        recordMissedChecks(at: now)
        interrupt()
        targets = batch
        lastSuccess = nil
        lastCheckStarted = nil
        covered = nil
        report = nil
        failure = "Rollout changed. Waiting for a new check."
        if !stopped && now < end { next = now }
    }
}

@MainActor @Observable
final class WatchSchedule {
    private(set) var windows: [String: [String: WatchWindow]] = [:]
    private(set) var tasks: [String: Task<Void, Never>] = [:]
    private var macBusy = false
    private var shuttingDown = false
    private let defaults: UserDefaults?
    static let storageKey = "rolloutWatchWindows"

    init(defaults: UserDefaults?) {
        self.defaults = defaults
    }

    func restore() throws {
        guard let data = defaults?.data(forKey: Self.storageKey) else { return }
        windows = try JSONDecoder().decode([String: [String: WatchWindow]].self, from: data)
        for (account, groups) in windows {
            for id in groups.keys { windows[account]?[id]?.interrupt() }
        }
    }

    func save() throws {
        try defaults?.set(JSONEncoder().encode(windows), forKey: Self.storageKey)
    }

    func cancel(shuttingDown: Bool = false) {
        self.shuttingDown = shuttingDown
        for task in tasks.values { task.cancel() }
        for (account, groups) in windows {
            for id in groups.keys { windows[account]?[id]?.interrupt() }
        }
    }

    func close(account: String, id: String) {
        tasks[id]?.cancel()
        windows[account]?[id] = nil
    }

    func control(_ action: WatchAction, batch: WatchBatch, at now: Date) -> Bool {
        var window = windows[batch.account]?[batch.id]
        switch action {
        case .start, .restart:
            guard action == .restart || window == nil else { return false }
            tasks[batch.id]?.cancel()
            window = WatchWindow(start: now)
            window?.targets = batch
        case .stop, .extend:
            guard let current = window, !current.stopped, now < current.end else { return false }
            if action == .stop {
                tasks[batch.id]?.cancel()
                window?.interrupt()
                window?.stopped = true
            } else {
                window?.end.addTimeInterval(WatchWindow.duration)
            }
        }
        windows[batch.account, default: [:]][batch.id] = window
        return true
    }

    func tick(state: AppState, synced: Bool = true, now: Date = .now,
              run: @escaping @MainActor (WatchRequest) async throws -> WatchReport) {
        guard !shuttingDown, let account = state.rolloutAccount, state.signedIn, state.workflow.rolloutBatching,
              let groups = windows[account], !groups.isEmpty else { return }
        let batches = synced ? state.watchBatches : nil
        for (id, saved) in groups {
            var window = saved
            let batch = batches?.first { $0.id == id }
            if synced && batch == nil {
                close(account: account, id: id)
                continue
            }
            if let batch, window.targets != batch {
                tasks[id]?.cancel()
                window.reconcile(batch, at: now)
            }
            if !window.stopped && now >= window.end {
                window.expired = true
                tasks[id]?.cancel()
                window.interrupt()
            }
            let due = window.due(at: now)
            if let batch, due && tasks[id] == nil {
                window.started = now
                window.next.addTimeInterval(WatchWindow.interval)
                tasks[id] = Task {
                    defer { self.tasks[id] = nil }
                    var result = window
                    result.started = nil
                    do {
                        try Task.checkCancellation()
                        guard state.verifiedBatch.isSuperset(of: batch.issues) else {
                            throw CLIRunner.Failure(message: "Couldn't verify all issues in this batch.")
                        }
                        try batch.validate()
                        guard state.watchBatches.contains(batch) else { throw CancellationError() }
                        let request = WatchRequest(batch: batch, pools: state.codespaces.pools)
                        let report = try await self.check(request, before: window.next, run: run)
                        guard request == WatchRequest(batch: batch, pools: state.codespaces.pools) else {
                            throw CancellationError()
                        }
                        result.report = report
                        result.covered = batch
                        result.lastCheckStarted = now
                        if !report.findings.contains(where: { [.inaccessible, .incomplete].contains($0.status) }) {
                            result.lastSuccess = .now
                        }
                        result.failure = nil
                    } catch WatchCapacity.busy {
                        result.missed += 1
                        result.failure = "Runner busy. Waiting for the next check."
                    } catch is CancellationError {
                        result.missed += 1
                        result.failure = "Check interrupted."
                    } catch {
                        result.failure = (error as? CLIRunner.Failure)?.message ?? error.localizedDescription
                    }
                    guard !Task.isCancelled, state.rolloutAccount == account, state.watchBatches.contains(batch),
                          let current = self.windows[account]?[id], current.started == now,
                          current.active else { return }
                    result.end = current.end
                    result.next = current.next
                    result.missed += current.missed - window.missed
                    self.windows[account]?[id] = result
                    state.saveWatches()
                }
            }
            if window != saved { windows[account]?[id] = window }
        }
        if windows[account] != groups { state.saveWatches() }
    }

    private func check(_ request: WatchRequest, before deadline: Date,
                       run: @MainActor (WatchRequest) async throws -> WatchReport) async throws -> WatchReport {
        while Date() < deadline {
            try Task.checkCancellation()
            do {
                if request.pool == nil {
                    guard !macBusy else { throw WatchCapacity.busy }
                    macBusy = true
                }
                defer { if request.pool == nil { macBusy = false } }
                return try await run(request)
            } catch WatchCapacity.busy {
                try await Task.sleep(for: .seconds(10))
            }
        }
        throw WatchCapacity.busy
    }
}

extension AppState {
    func saveWatches() {
        do { try watches.save() }
        catch { errorMessage = "Couldn't save Watch coverage: \(error.localizedDescription)" }
    }

    @discardableResult
    func controlWatch(_ action: WatchAction, account: String, batchID: String) -> Bool {
        guard let batch = watchBatches.first(where: { $0.account == account && $0.id == batchID }),
              watches.control(action, batch: batch, at: .now) else { return false }
        saveWatches()
        updateWatches()
        return true
    }
}
