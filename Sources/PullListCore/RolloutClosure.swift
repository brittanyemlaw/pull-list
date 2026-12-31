import CryptoKit
import Foundation
import Observation

enum CleanupStatus: Codable, Equatable, Sendable {
    case open, closedUnmerged, failed(String), merged

    var reason: String? {
        switch self {
        case .open: "open"
        case .closedUnmerged: "closed without merging"
        case .failed(let message): "couldn't verify: \(message)"
        case .merged: nil
        }
    }
}

struct ClosurePreview: Sendable, Identifiable {
    let batch: CleanupBatch
    let issues: [RolloutIssue]
    let failures: [String: String]
    let outstanding: [String]
    let waived: Bool
    let scope: String
    let token: String
    let busy: Bool
    var id: String { batch.id }
    var needsWaiver: Bool { !waived && !outstanding.isEmpty }
    var action: String { needsWaiver ? "Waive cleanup" : "Close issues" }
    var details: [String] {
        if needsWaiver { return outstanding }
        return issues.map { issue in
            let failure = failures[issue.key.lowercased()].map { " — \($0)" } ?? ""
            return "\(issue.key) \(issue.title)\(failure)"
        }
    }
    var prompt: String {
        needsWaiver ? "Skip cleanup for \(batch.name) only? This won't remove flags or close issues."
            : "Close these issues on GitHub? The batch will stay open."
    }
}

@MainActor @Observable
final class RolloutClosure {
    private struct Progress: Codable {
        var waiver: String?
        var closed: Set<String> = []
        var failures: [String: String] = [:]
        var attempt: UUID?
    }

    private let file: URL?
    private var saved: [String: [String: Progress]] = [:]
    private var running = false
    private var loadError: String?
    private var errors: [String: String] = [:]

    func error(for account: String) -> String? { loadError ?? errors[account] }

    init(file: URL?) {
        self.file = file
        guard let file else { return }
        do {
            saved = try JSONDecoder().decode([String: [String: Progress]].self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile {
            return
        } catch {
            loadError = "Couldn't load issue closure history: \(error.localizedDescription)"
        }
    }

    private func save(_ progress: Progress, account: String, batch: String) throws {
        var updated = saved
        updated[account, default: [:]][batch] = progress
        if let file { try JSONEncoder().encode(updated).write(to: file, options: .atomic) }
        saved = updated
    }

    private func digest(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return Data(SHA256.hash(data: try encoder.encode(value))).base64EncodedString()
    }

    func preview(account: String, batch: CleanupBatch, rows: [CleanupPreview.Row]) throws -> ClosurePreview? {
        guard loadError == nil, batch.blocker == nil, let revision = batch.rolloutRevision,
              !batch.verifiedPulls.isEmpty else { return nil }
        let progress = saved[account]?[batch.id] ?? Progress()
        let remaining = batch.issues.filter { !progress.closed.contains($0.key.lowercased()) }.sorted { $0.key < $1.key }
        guard !remaining.isEmpty, remaining.allSatisfy({ !$0.title.isEmpty }),
              Set(remaining.map { $0.key.lowercased() }).count == remaining.count else { return nil }
        let required = rows.filter { $0.target.batches.contains(batch.id) }
        var outstanding = required.compactMap { row -> String? in
            if row.blockers.isEmpty && row.draft?.verification == .merged { return nil }
            let status = row.draft == nil && row.blockers.isEmpty ? "No cleanup PR" : row.status
            return "\(row.label): \(row.draft?.key ?? "") \(status)"
        }
        if required.isEmpty { outstanding = ["All verified PRs reported no flags."] }
        let scope = try digest([revision.uuidString, digest(batch.verifiedPulls), digest(required.map(\.target))])
        let token = try digest([account, scope, digest(batch), digest(outstanding), progress.waiver ?? "",
                                progress.attempt?.uuidString ?? "", digest(remaining)])
        return ClosurePreview(batch: batch, issues: remaining, failures: progress.failures, outstanding: outstanding,
                              waived: progress.waiver == scope, scope: scope, token: token, busy: running)
    }

    typealias Writer = (lookup: @MainActor (String) async throws -> GitHubClient.BatchIssue,
                        close: @MainActor (String) async throws -> Void)

    func submit(account: String, token: String, waive: Bool, current: @escaping @MainActor () -> CleanupPreview?,
                writer: @escaping @MainActor (String) async throws -> Writer) -> Task<Void, Never>? {
        guard !running, let offer = current()?.closures.first(where: { $0.token == token }),
              offer.needsWaiver == waive else { return nil }
        let batch = offer.batch
        var progress = saved[account]?[batch.id] ?? Progress()
        do {
            if waive { progress.waiver = offer.scope }
            progress.attempt = UUID()
            try save(progress, account: account, batch: batch.id)
            errors[account] = nil
        } catch {
            errors[account] = "Couldn't save issue closure: \(error.localizedDescription)"
            return nil
        }
        if waive { return Task {} }
        running = true
        return Task {
            defer { running = false }
            @MainActor func valid() -> Bool {
                current()?.closures.contains {
                    $0.batch == batch && $0.scope == offer.scope && !$0.needsWaiver && $0.outstanding == offer.outstanding
                } == true
            }
            do {
                guard valid() else { return }
                let client = try await writer(account)
                for issue in offer.issues {
                    guard valid(), !Task.isCancelled else { return }
                    let key = issue.key.lowercased()
                    do {
                        try await issue.closeIfOpen(lookup: client.lookup, close: client.close, stillEligible: valid)
                        progress.closed.insert(key)
                        progress.failures[key] = nil
                    } catch {
                        progress.failures[key] = error.localizedDescription
                    }
                    try save(progress, account: account, batch: batch.id)
                }
            } catch {
                errors[account] = "Couldn't close issues: \(error.localizedDescription)"
            }
        }
    }
}

extension AppState {
    @discardableResult
    func confirmClosure(_ token: String, waive: Bool) -> Task<Void, Never>? {
        guard let account = rolloutAccount else { return nil }
        return cleanup.closure.submit(account: account, token: token, waive: waive, current: {
            self.rolloutAccount == account ? self.cleanupPreview : nil
        }, writer: { account in
            let client = try await GitHubClient.IssueWriter(account: account)
            return (client.lookup, client.close)
        })
    }
}

extension GitHubClient {
    static func cleanupStatus(_ key: String) async throws -> CleanupStatus {
        let path = try rolloutPath(key, pull: true)
        return try cleanupStatusResponse(await API.rest("GET", path), key: key)
    }

    static func cleanupStatusResponse(_ data: Data, key: String) throws -> CleanupStatus {
        struct Pull: Decodable {
            let html_url: String
            let number: Int
            let merged: Bool
            let merged_at: Date?
            let state: String
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let pull = try decoder.decode(Pull.self, from: data)
        guard let match = BuildPull(["url": pull.html_url]), match.key.lowercased() == key.lowercased(),
              key.hasSuffix("#\(pull.number)"), pull.merged == (pull.merged_at != nil),
              pull.state == "closed" || (pull.state == "open" && !pull.merged) else {
            throw GitHubError(message: "Couldn't verify \(key)")
        }
        if pull.merged { return .merged }
        return pull.state == "open" ? .open : .closedUnmerged
    }

    struct IssueWriter {
        private let token: String

        init(account: String) async throws {
            guard let token = Auth.token() else { throw SignedOut() }
            struct Viewer: Decodable { let node_id: String }
            let data = try await API.rest("GET", "user", token: token)
            guard try JSONDecoder().decode(Viewer.self, from: data).node_id == account else {
                throw GitHubError(message: "GitHub account changed. Refresh the rollout.")
            }
            self.token = token
        }

        func lookup(_ key: String) async throws -> BatchIssue {
            let data = try await API.rest("GET", rolloutPath(key), token: token)
            return try batchIssueResponse(data, key: key)
        }

        func close(_ key: String) async throws {
            guard Auth.token() == token else { throw SignedOut() }
            let data = try await API.rest("PATCH", rolloutPath(key), json: ["state": "closed"], token: token)
            guard try batchIssueResponse(data, key: key) == .closed else {
                throw GitHubError(message: "GitHub still reports \(key) as open.")
            }
        }
    }
}

struct RolloutIssue: Codable, Equatable, Sendable {
    let key: String
    let title: String

    @MainActor
    func closeIfOpen(lookup: (String) async throws -> GitHubClient.BatchIssue,
                     close: (String) async throws -> Void, stillEligible: () -> Bool) async throws {
        guard case .open(let currentTitle) = try await lookup(key) else { return }
        try Task.checkCancellation()
        guard currentTitle == title, stillEligible() else {
            throw GitHubError(message: "Rollout or issue changed. Preview the issues again.")
        }
        do {
            try await close(key)
        } catch is SignedOut {
            throw SignedOut()
        } catch {
            // GitHub may have applied the write before the connection failed.
            let writeError = error
            guard try await lookup(key) == .closed else { throw writeError }
        }
    }
}
