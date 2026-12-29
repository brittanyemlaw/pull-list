import Foundation

@MainActor
final class CodespaceRotation {
    static let limit = 5

    struct Full: LocalizedError {
        var errorDescription: String? {
            "All five Codespace slots are occupied, and no idle Codespace in an enabled group can be stopped."
        }
    }

    private var startup: Task<Bool, Error>?

    func prepare(_ name: String, forTests: Bool = false,
                 groups: @escaping @MainActor () -> [CodespacePool],
                 busy: @escaping @MainActor () -> Set<String>,
                 isCurrent: @escaping @MainActor () -> Bool,
                 inventory: @escaping @MainActor () async throws -> [CLIRunner.Codespace] = accountInventory,
                 stop: @escaping @MainActor (String) async throws -> Void = stopCodespace,
                 start: @escaping @MainActor (CLIRunner.Codespace, Bool) async throws -> Bool = startCodespace,
                 pollInterval: Duration = .seconds(10), timeout: Duration = .seconds(300)) async throws -> Bool {
        while let previous = startup {
            _ = await previous.result
            try Task.checkCancellation()
        }
        try Task.checkCancellation()
        let task = Task {
            defer { startup = nil }
            let deadline = ContinuousClock.now + timeout
            var stopping: String?
            while true {
                try Task.checkCancellation()
                guard isCurrent() else { throw CancellationError() }
                let items = try await inventory()
                try Task.checkCancellation()
                guard isCurrent() else { throw CancellationError() }
                let enabled = groups().filter(\.enabled)
                guard let target = items.first(where: { $0.name == name }),
                      enabled.contains(where: { $0.contains(target) }) else {
                    throw CLIRunner.Failure(message: "\(name) is no longer in an enabled Codespace group. Refresh and retry.")
                }
                if target.available || target.state == "Starting" {
                    return try await start(target, forTests)
                }
                guard target.state == "Shutdown" || target.shuttingDown else {
                    throw CLIRunner.Failure(message: "\(name) can't start while its state is \(target.state). Check its status on GitHub.")
                }
                let active = items.filter(\.occupiesSlot)
                if let pending = stopping, !active.contains(where: { $0.name == pending }) { stopping = nil }
                if !target.shuttingDown && Set(active.map(\.name)).count < Self.limit {
                    return try await start(target, forTests)
                }
                guard ContinuousClock.now < deadline else {
                    throw CLIRunner.Failure(message: "Timed out waiting for a free Codespace slot for \(name). Check Codespace status on GitHub.")
                }
                if !target.shuttingDown && stopping == nil && !active.contains(where: \.shuttingDown) {
                    let inUse = busy()
                    guard let victim = active.filter({ item in
                        item.available && !inUse.contains(item.name) && enabled.contains { $0.contains(item) }
                    }).min(by: {
                        ($0.lastUsedAt ?? .distantPast, $0.name) < ($1.lastUsedAt ?? .distantPast, $1.name)
                    }) else { throw Full() }
                    try await stop(victim.name)
                    stopping = victim.name
                }
                try await Task.sleep(for: pollInterval)
            }
        }
        startup = task
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    static func accountInventory() async throws -> [CLIRunner.Codespace] {
        try await Task.detached { try CLIRunner.codespaceInventory() }.value
    }

    private static func stopCodespace(_ name: String) async throws {
        let stopped = await Task.detached { CLIRunner.shell("gh api -X POST user/codespaces/\(name)/stop", timeout: 60) }.value
        guard stopped != nil else {
            throw CLIRunner.Failure(message: "Couldn't stop \(name) to free a Codespace slot. Check its status on GitHub.")
        }
    }

    private static func startCodespace(_ item: CLIRunner.Codespace, forTests: Bool) async throws -> Bool {
        try await Task.detached { try await CodespaceRunner.ensureStarted(item, forTests: forTests) }.value
    }
}

private extension CLIRunner.Codespace {
    var occupiesSlot: Bool {
        !["Shutdown", "Archived", "Deleted", "Moved"].contains(state)
    }
}
