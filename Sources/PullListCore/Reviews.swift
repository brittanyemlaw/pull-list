import Foundation
import Observation

struct PullLink {
    let owner: String
    let name: String
    let number: String
    var key: String { "\(owner)/\(name)#\(number)" }

    init?(_ url: String) {
        guard let match = url.wholeMatch(of: /https:\/\/github\.com\/([\w.-]+)\/([\w.-]+)\/pull\/([1-9][0-9]*)\/?/),
              RepositoryScope(repository: "\(match.1)/\(match.2)") != nil else { return nil }
        owner = String(match.1)
        name = String(match.2)
        number = String(match.3)
    }
}

struct ReviewSnapshot: Sendable {
    let account: String
    var items: [WorkItem]
    let requested: Set<String>
    let direct: Set<String>
    let closed: Set<String>
}

struct ReviewRow: Identifiable, Sendable {
    let item: WorkItem
    let direct: Bool
    let manual: Bool
    let lanes: [LaneSpec]
    var id: String { item.id }
    var requested: Bool { direct || manual }

    func pills(scheme: BoardColorScheme) -> [PillDisplay] {
        var result: [PillDisplay] = []
        if requested {
            result.append(.init(symbol: "person.fill", text: "Requested", tint: scheme.decision))
        } else if !item.isDraft {
            result.append(.init(symbol: "eye", text: "Ready for Review", tint: scheme.startPlan))
        }
        if item.isDraft {
            result.append(.init(symbol: "pencil.line", text: "Draft", tint: scheme.unavailable))
        }
        if item.mergeable == "CONFLICTING" {
            result.append(.init(symbol: "exclamationmark.triangle", text: "Conflicts", tint: scheme.failed))
        }
        if item.checks != .none {
            result.append(.init(symbol: item.checks.symbol, text: "CI \(item.checks.label)", tint: scheme.checks(item.checks)))
        }
        if item.optionalChecksFailing == true {
            result.append(.init(symbol: CheckState.failure.symbol, text: "Optional checks failing", tint: scheme.failed))
        }
        if item.review == .changesRequested {
            result.append(.init(symbol: item.review.symbol, text: item.review.label, tint: scheme.review(.state(item.review))))
        }
        if item.reviewFeedback?.isEmpty == false || item.humanFeedback?.isEmpty == false || item.copilot.verdict?.wantsAction == true {
            result.append(.init(symbol: "bubble.left", text: "Open findings", tint: scheme.blockedTest))
        }
        for lane in lanes where lane.hidden != true {
            guard let state = item.lanes[lane.id]?.state else { continue }
            result.append(.init(symbol: lane.symbol(for: state), text: lane.text(for: state),
                                tint: state == .passing ? scheme.ready : state == .pending ? scheme.pending : scheme.failed))
        }
        return result
    }
}

@MainActor @Observable
final class ReviewInbox {
    private let defaults: UserDefaults?
    private var snapshot: ReviewSnapshot?
    private var manual: Set<String> = []
    private var lanes: [LaneSpec] = []
    private var generation = UUID()
    private(set) var account: String?
    private(set) var loading = false
    private(set) var error: String?

    init(defaults: UserDefaults?) { self.defaults = defaults }

    func chatItem(key: String) -> WorkItem? {
        guard let account, let snapshot else { return nil }
        return snapshot.items.first {
            $0.reviewAccount == account && $0.chatKey == key && (manual.contains($0.id) || snapshot.requested.contains($0.id))
        }
    }

    var rows: [ReviewRow] {
        guard let snapshot else { return [] }
        return snapshot.items.compactMap { item -> ReviewRow? in
            guard manual.contains(item.id) || snapshot.requested.contains(item.id) else { return nil }
            return ReviewRow(item: item, direct: snapshot.direct.contains(item.id), manual: manual.contains(item.id), lanes: lanes)
        }.sorted {
            if $0.requested != $1.requested { return $0.requested }
            if $0.item.updatedAt != $1.item.updatedAt { return $0.item.updatedAt > $1.item.updatedAt }
            return $0.id < $1.id
        }
    }

    var unavailable: [String] {
        guard snapshot != nil || error != nil else { return [] }
        return manual.subtracting(snapshot?.items.map(\.id) ?? []).sorted()
    }

    func bind(_ account: String?) {
        guard self.account != account || account == nil else { return }
        generation = UUID()
        self.account = account
        snapshot = nil
        loading = false
        error = nil
        manual = Set(account.flatMap { defaults?.stringArray(forKey: "manualReviews.\($0)") } ?? [])
    }

    private func save() {
        if let account { defaults?.set(manual.sorted(), forKey: "manualReviews.\(account)") }
    }

    @discardableResult
    func setManual(_ id: String, enabled: Bool) -> Bool {
        guard !loading, manual.contains(id) != enabled else { return false }
        if enabled {
            guard rows.contains(where: { $0.id == id }) else { return false }
            manual.insert(id)
        } else {
            manual.remove(id)
        }
        save()
        return true
    }

    func add(url: String, lanes: [LaneSpec]) async {
        guard let account, !loading else { return }
        let session = generation
        loading = true
        defer { if session == generation { loading = false } }
        do {
            let item = try await GitHubClient.reviewByURL(url, account: account, lanes: lanes)
            guard session == generation else { return }
            if snapshot == nil {
                snapshot = ReviewSnapshot(account: account, items: [], requested: [], direct: [], closed: [])
            }
            snapshot?.items.removeAll { $0.id == item.id }
            snapshot?.items.append(item)
            self.lanes = lanes
            manual.insert(item.id)
            save()
            error = nil
        } catch {
            if session == generation { self.error = GitHubClient.friendlyMessage(error) }
        }
    }

    func refresh(lanes: [LaneSpec], fetch: (String?, Set<String>, [LaneSpec]) async throws -> ReviewSnapshot = {
        try await GitHubClient.incomingReviews(account: $0, manual: $1, lanes: $2)
    }) async {
        guard !loading else { return }
        let session = generation
        loading = true
        defer { if session == generation { loading = false } }
        do {
            let result = try await fetch(account, manual, lanes)
            guard session == generation else { return }
            if account == nil {
                bind(result.account)
                if !manual.isEmpty {
                    await refresh(lanes: lanes, fetch: fetch)
                    return
                }
            }
            guard result.account == account else { return }
            manual.subtract(result.closed)
            save()
            self.lanes = lanes
            snapshot = result
            error = nil
        } catch {
            if session == generation { self.error = GitHubClient.friendlyMessage(error) }
        }
    }
}
