import Foundation

struct CIRevision: Codable, Hashable, Sendable {
    let baseRef: String
    let base: String
    let head: String
    let checks: [String: String]

    func matches(_ other: Self, check: String) -> Bool {
        baseRef == other.baseRef && base == other.base && head == other.head
            && checks[check] != nil && checks[check] == other.checks[check]
    }
}

struct CIFinding: Codable, Hashable, Sendable {
    enum Cause: String, Codable, Sendable {
        case regression, inherited, base, external, unknown
    }

    let cause: Cause
    let evidence: String
    let signature: String?

    var unrelated: Bool { cause == .base || cause == .inherited || cause == .external }
}

extension WorkItem {
    var ciRevision: CIRevision? {
        guard checks == .failure || checks == .error, let baseRef, let baseOid, !baseOid.isEmpty,
              let headOid, !headOid.isEmpty, let checkIDs, !checkIDs.isEmpty else { return nil }
        return CIRevision(baseRef: baseRef, base: baseOid, head: headOid, checks: checkIDs)
    }

    var checksToInvestigate: Set<String> {
        (failingChecks ?? []).filter { ciFindings?[$0]?.unrelated != true }
    }

    var onlyUnrelatedFailures: Bool {
        failingChecks?.isEmpty == false && checksToInvestigate.isEmpty && !checksDeferred
    }

    var needsCIInvestigation: Bool {
        let remaining = checksToInvestigate
        return !remaining.isEmpty && remaining.allSatisfy { ciFindings?[$0]?.cause == .unknown }
    }

    var ciNotice: String? {
        guard let ciFindings else { return nil }
        let unrelated = ciFindings.filter { $0.value.unrelated }
        guard !unrelated.isEmpty else { return nil }
        let label = unrelated.values.allSatisfy { $0.cause == .base } ? "Base CI" : "Unrelated CI"
        guard let requiredChecks else { return "\(label) · requirements unknown" }
        return unrelated.keys.contains(where: requiredChecks.contains)
            ? "\(label) · required" : "\(label) · advisory"
    }

    var ciDetails: [String] {
        (ciFindings ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key) (\($0.value.cause.rawValue)): \($0.value.evidence)" }
    }

    var ciLabel: String {
        if onlyUnrelatedFailures { return requiredChecks == nil ? "verify CI rules" : "waiting on CI" }
        if needsCIInvestigation { return "investigate CI" }
        return checks.label
    }

    mutating func applyCI(_ findings: [String: CIFinding]?, from revision: CIRevision?) {
        guard let findings, let revision, let current = ciRevision else { return }
        for (name, finding) in findings where revision.matches(current, check: name) && failingChecks?.contains(name) == true {
            if ciFindings == nil { ciFindings = [:] }
            ciFindings?[name] = finding
        }
    }
}

extension AgentPrompt {
    static func parseCI(_ message: String) -> [String: CIFinding] {
        guard let object = jsonObjects(in: message).reversed().compactMap({ $0 }).first(where: { $0["issues"] is [[String: Any]] }),
              let entries = object["ci"] as? [[String: Any]] else { return [:] }
        var results: [String: CIFinding] = [:]
        var seen = Set<String>()
        for entry in entries {
            guard let name = entry["check"] as? String else { continue }
            guard seen.insert(name).inserted else {
                results[name] = nil
                continue
            }
            guard let raw = entry["cause"] as? String, let cause = CIFinding.Cause(rawValue: raw),
                  let evidence = (entry["evidence"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !evidence.isEmpty else { continue }
            let signature = (entry["signature"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            results[name] = CIFinding(cause: cause, evidence: evidence, signature: signature?.isEmpty == false ? signature : nil)
        }
        return results
    }
}

extension AppState {
    func investigatingSameCI(as pr: WorkItem) -> Bool {
        guard let revision = pr.ciRevision, revision.checks.count == pr.failingChecks?.count else { return false }
        return agentRuns.contains { key, run in
            key != pr.key && run.isActive && run.repo == pr.repo && run.workAtStart?.ciRevision == revision
        }
    }

    // Only a shared execution can carry a verdict to another PR. Separate jobs need their own evidence.
    func retainingCI(on items: [WorkItem]) -> [WorkItem] {
        let sources = pullRequests.filter { $0.ciFindings?.isEmpty == false }
        guard !sources.isEmpty else { return items }
        return items.map { item in
            guard item.ciRevision != nil else { return item }
            var updated = item
            for source in sources where source.repo == item.repo && source.key != item.key {
                updated.applyCI(source.ciFindings, from: source.ciRevision)
            }
            if let original = sources.first(where: { $0.key == item.key }) {
                updated.applyCI(original.ciFindings, from: original.ciRevision)
            }
            return updated
        }
    }

    func relatedCI(for pr: WorkItem) -> [String] {
        let names = pr.checksToInvestigate
        guard let base = pr.baseRef, !names.isEmpty else { return [] }
        var hints = Set<String>()
        for other in pullRequests where other.repo == pr.repo && other.baseRef == base && other.key != pr.key {
            for (name, finding) in other.ciFindings ?? [:] where finding.unrelated && names.contains(name) {
                guard let signature = finding.signature else { continue }
                hints.insert("\(name.debugDescription): \(finding.cause.rawValue) \(signature.debugDescription)")
            }
        }
        return Array(hints.sorted().prefix(8))
    }

    func ciSummary(for pr: WorkItem) -> String? {
        guard let notice = pr.ciNotice, let findings = pr.ciFindings else { return nil }
        let peers = pullRequests.filter { other in
            guard other.repo == pr.repo, other.baseRef == pr.baseRef, other.number != pr.number else { return false }
            return findings.contains { name, finding in
                guard finding.unrelated, let signature = finding.signature, let peer = other.ciFindings?[name] else { return false }
                return peer.cause == finding.cause && peer.signature == signature
            }
        }
        guard let first = peers.map(\.number).min() else { return notice }
        return first < pr.number ? "\(notice) · also #\(first)" : "\(notice) · \(peers.count + 1) PRs"
    }
}
