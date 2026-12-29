import SwiftUI

@MainActor
public protocol PullListPlugin: AnyObject {
    var id: String { get }
    var name: String { get }
    var summary: String { get }

    var lanes: [LaneSpec] { get }
    var redactionTerms: [String] { get }

    func attach(to state: AppState)
    func refreshed(_ items: [WorkItem], details: [String: IssueDetail]) async
    func seed(_ annotation: inout Annotation)

    func isWorking(on item: WorkItem) -> Bool
    func attention(for item: WorkItem) -> String?

    func accessory(for item: WorkItem) -> AnyView?
    func issueDetail(for item: WorkItem) -> AnyView?
    func toolbar() -> AnyView?
}

public extension PullListPlugin {
    var id: String { String(describing: type(of: self)) }
    var name: String { id }
    var summary: String { "" }

    var lanes: [LaneSpec] { [] }
    var redactionTerms: [String] { [] }

    func attach(to state: AppState) {}
    func refreshed(_ items: [WorkItem], details: [String: IssueDetail]) async {}
    func seed(_ annotation: inout Annotation) {}

    func isWorking(on item: WorkItem) -> Bool { false }
    func attention(for item: WorkItem) -> String? { nil }

    func accessory(for item: WorkItem) -> AnyView? { nil }
    func issueDetail(for item: WorkItem) -> AnyView? { nil }
    func toolbar() -> AnyView? { nil }
}

public struct IssueDetail: Sendable {
    public let fingerprint: String
    public let body: String
    public let subTasks: String
}

public struct LaneSpec: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var label: String
    public var match: String
    public var link: String?
    public var passingTint: String?
    public var passingSymbol: String?
    public var pendingSymbol: String?
    public var failingSymbol: String?
    public var actionHint: String?
    public var openHint: String?
    public var redact: [String]?
    public var hidden: Bool?
    /// Hides the lane on drafts only. `hidden` takes precedence, and matching checks stay out of main CI.
    public var hideOnDraft: Bool?

    public init(
        id: String, label: String, match: String, link: String? = nil,
        passingTint: String? = nil, passingSymbol: String? = nil,
        pendingSymbol: String? = nil, failingSymbol: String? = nil,
        actionHint: String? = nil, openHint: String? = nil, redact: [String]? = nil,
        hidden: Bool? = nil, hideOnDraft: Bool? = nil
    ) {
        self.id = id
        self.label = label
        self.match = match
        self.link = link
        self.passingTint = passingTint
        self.passingSymbol = passingSymbol
        self.pendingSymbol = pendingSymbol
        self.failingSymbol = failingSymbol
        self.actionHint = actionHint
        self.openHint = openHint
        self.redact = redact
        self.hidden = hidden
        self.hideOnDraft = hideOnDraft
    }

    func matches(_ checkName: String) -> Bool {
        !match.isEmpty && checkName.range(of: match, options: .caseInsensitive) != nil
    }

    func symbol(for state: LaneState) -> String {
        switch state {
        case .passing: return passingSymbol ?? "checkmark.seal.fill"
        case .pending: return pendingSymbol ?? "seal"
        case .failing: return failingSymbol ?? "xmark.seal.fill"
        }
    }

    func text(for state: LaneState) -> String { "\(label) \(state.rawValue)" }

    func expandLink(repo: String, number: Int) -> String? {
        guard let link, !link.isEmpty else { return nil }
        let parts = repo.split(separator: "/", maxSplits: 1).map(String.init)
        let owner = parts.count == 2 ? parts[0] : ""
        let name = parts.last ?? repo
        guard !name.isEmpty else { return nil }
        return link
            .replacingOccurrences(of: "{owner}", with: owner)
            .replacingOccurrences(of: "{repo}", with: name)
            .replacingOccurrences(of: "{number}", with: String(number))
    }
}

public enum LaneState: String, Codable, Hashable, Sendable {
    case passing
    case pending
    case failing
}

struct LaneResult: Codable, Hashable, Sendable {
    let state: LaneState
    let url: String?
}

public enum JSONValue: Codable, Hashable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null; return }
        if let value = try? container.decode(Bool.self) { self = .bool(value); return }
        if let value = try? container.decode(Double.self) { self = .number(value); return }
        if let value = try? container.decode(String.self) { self = .string(value); return }
        if let value = try? container.decode([JSONValue].self) { self = .array(value); return }
        self = .object(try container.decode([String: JSONValue].self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }
}

public enum Shell {
    public static func run(_ launchPath: String, _ args: [String]) async throws -> Data {
        try await GitHubClient.shell(launchPath, args)
    }

}
