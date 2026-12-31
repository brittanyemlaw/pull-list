import Foundation

struct BatchPulls: Sendable {
    let account: String
    let batch: UUID
    let issues: [String]
    let pulls: [RolloutPull]
    let progress: RolloutProgress?

    var shipped: [RolloutPull] { pulls.filter(\.shipped) }
}

struct RolloutPull: Identifiable, Sendable {
    let id: String
    let issues: [String]
    let mentions: [String]
    let direct: Bool
    let merge: VerifiedMerge?
    let flags: [String]?
    let status: String?

    var included: Bool { direct || !issues.isEmpty }
    var shipped: Bool { included && merge != nil }
    var url: URL? {
        if let merge { return URL(string: merge.url) }
        return RolloutLink(id: id, pull: true).url
    }
}

extension Dictionary where Key == String, Value == Annotation {
    func rolloutPulls(account: String, batch: UUID, issues: [String], statuses: [String: String]) -> [RolloutPull] {
        let issueKeys = [String: String](issues.map { ($0.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        return compactMap { key, annotation -> RolloutPull? in
            guard let note = annotation.rollouts[account] else { return nil }
            let links = note.links
            let linked = links.compactMap { $1.needsConfirmation ? nil : issueKeys[$0] }.sorted()
            let mentions = links.compactMap { $1.needsConfirmation ? issueKeys[$0] : nil }.sorted()
            let direct = note.directBatches?.contains(batch) == true
            guard direct || !linked.isEmpty || !mentions.isEmpty else { return nil }
            return RolloutPull(id: key, issues: linked, mentions: mentions, direct: direct,
                               merge: note.merge, flags: note.effectiveFlags, status: statuses[key.lowercased()])
        }.sorted { $0.id < $1.id }
    }
}

enum RolloutPullAction: String {
    case addPull, confirmPull, removePull, retryPull, saveFlags
}

struct PullMembership: Hashable {
    let batch: UUID
    let issues: [UUID]
    let direct: Bool
}

extension AppState {
    typealias MergeLookup = @MainActor (String) async throws -> VerifiedMerge?

    var batchPulls: [BatchPulls] {
        guard signedIn, workflow.rolloutBatching, let account = rolloutAccount else { return [] }
        return activeBatches.map { pulls(in: $0, account: account) }
    }

    func pulls(in batch: RolloutBatch, account: String) -> BatchPulls {
        let issues = Array(batch.members.keys)
        return BatchPulls(account: account, batch: batch.id, issues: issues,
                          pulls: annotations.rolloutPulls(account: account, batch: batch.id,
                                                          issues: issues, statuses: mergeStatuses),
                          progress: batch.progress)
    }

    var pendingPulls: [String: Set<PullMembership>] {
        var result: [String: Set<PullMembership>] = [:]
        guard let account = rolloutAccount else { return result }
        for batch in activeBatches {
            let group = pulls(in: batch, account: account)
            for pull in group.pulls where pull.included && !pull.shipped {
                let ids = pull.issues.compactMap { batch.members[$0]?.id }
                let membership = PullMembership(batch: group.batch, issues: ids, direct: pull.direct)
                result[pull.id.lowercased(), default: []].insert(membership)
            }
        }
        return result
    }

    @discardableResult
    func changePull(_ action: RolloutPullAction, account: String, batch: UUID, key: String = "",
                    issue: String = "", value: String? = nil) -> Bool {
        guard signedIn, workflow.rolloutBatching, rolloutAccount == account,
              let group = batchPulls.first(where: { $0.batch == batch }) else { return false }
        if action == .addPull {
            guard let value, let pull = BuildPull(["url": value.trimmingCharacters(in: .whitespacesAndNewlines)]) else { return false }
            let id = annotations.pullKey(pull.key)
            var note = annotations[id]?.rollouts[account] ?? RolloutNote()
            note.directBatches = (note.directBatches ?? []).union([batch])
            annotations[id, default: Annotation(order: Int.max / 2)].rollouts[account] = note
        } else {
            guard let pull = group.pulls.first(where: { $0.id == key }),
                  var note = annotations[key]?.rollouts[account] else { return false }
            switch action {
            case .confirmPull:
                guard pull.mentions.contains(issue) else { return false }
                note.link(issue, via: .confirmed)
            case .removePull:
                guard pull.direct else { return false }
                note.directBatches?.remove(batch)
            case .retryPull:
                guard pull.included, !pull.shipped else { return false }
                cancelMergeCheck()
            case .saveFlags:
                guard pull.shipped, let value else { return false }
                let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
                let names = text.isEmpty ? [] : text.components(separatedBy: ",")
                guard let flags = AgentPrompt.flags(in: ["featureFlags": names]) else { return false }
                note.manualFlags = flags
            case .addPull: return false
            }
            annotations[key]?.rollouts[account] = note
        }
        reconcileRollout(account: account)
        save()
        if action != .saveFlags { refreshMerges(lookup: mergeLookup) }
        return true
    }

    func cancelMergeCheck() {
        mergeCheck?.task.cancel()
        mergeCheck = nil
        mergeStatuses = [:]
    }

    @discardableResult
    func refreshMerges(lookup: @escaping MergeLookup = GitHubClient.rolloutPull) -> Task<Void, Never>? {
        guard signedIn, workflow.rolloutBatching, let account = rolloutAccount else { return nil }
        let pending = pendingPulls
        if let check = mergeCheck, check.account == account, check.pending == pending { return check.task }
        cancelMergeCheck()
        guard !pending.isEmpty else { return nil }
        let task = Task {
            let keys = pending.keys.sorted()
            for start in stride(from: 0, to: keys.count, by: 4) {
                guard !Task.isCancelled else { return }
                await withTaskGroup(of: Void.self) { group in
                    for key in keys[start..<min(start + 4, keys.count)] {
                        group.addTask {
                            await self.verifyPull(key, account: account, lookup: lookup)
                        }
                    }
                }
            }
            if !Task.isCancelled { mergeCheck = nil }
        }
        mergeCheck = (account, pending, task)
        return task
    }

    private func verifyPull(_ key: String, account: String, lookup: MergeLookup) async {
        func current() -> Bool {
            !Task.isCancelled && signedIn && rolloutAccount == account && workflow.rolloutBatching
                && mergeCheck?.pending[key] != nil && mergeCheck?.pending[key] == pendingPulls[key]
        }
        guard current() else { return }
        do {
            let merge = try await lookup(key)
            guard current() else { return }
            if let merge {
                annotations[annotations.pullKey(key)]?.rollouts[account]?.merge = merge
                reconcileRollout(account: account)
                save()
            } else {
                mergeStatuses[key] = "Not merged"
            }
        } catch is SignedOut {
            if current() { signOut() }
        } catch {
            if current() { mergeStatuses[key] = "Couldn't verify merge" }
        }
    }
}
