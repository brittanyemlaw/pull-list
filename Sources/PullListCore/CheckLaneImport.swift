import Foundation

struct CheckLaneImport: Identifiable {
    let id = UUID()
    let incoming: [LaneSpec]
    let replaced: Set<String>
    private let existing: [LaneSpec]
    private let destination: URL
    private let original: Data?

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    init(data: Data, destination: URL, plugins: [LaneSpec]) throws {
        self.destination = destination
        incoming = try Self.decode(data, name: "The selected file")
        guard !incoming.isEmpty else { throw Failure(message: "There are no check lanes to share.") }
        try Self.validateLinks(incoming)
        original = try Self.read(destination)
        existing = try original.map { try Self.decode($0, name: "Your existing lanes.json") } ?? []
        replaced = Set((existing + plugins).map(\.id)).intersection(incoming.map(\.id))
    }

    private static func validateLinks(_ lanes: [LaneSpec]) throws {
        for lane in lanes {
            if let link = lane.expandLink(repo: "owner/repo", number: 1) {
                guard let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased()),
                      url.host?.isEmpty == false else {
                    throw Failure(message: "The fallback link for \(lane.id) must be a web URL.")
                }
            }
        }
    }

    private static func read(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return nil
        }
    }

    private static func decode(_ data: Data, name: String) throws -> [LaneSpec] {
        let lanes: [LaneSpec]
        do { lanes = try JSONDecoder().decode([LaneSpec].self, from: data) }
        catch is DecodingError {
            throw Failure(message: "\(name) must be a JSON array of lanes with an id, label and match.")
        }
        try validate(lanes, name: name)
        return lanes
    }

    private static func validate(_ lanes: [LaneSpec], name: String) throws {
        var ids = Set<String>()
        for lane in lanes {
            guard [lane.id, lane.label, lane.match].allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                throw Failure(message: "\(name) contains a blank id, label or match.")
            }
            guard ids.insert(lane.id).inserted else {
                throw Failure(message: "\(name) contains more than one lane named \(lane.id).")
            }
        }
    }

    private static func encode(_ lanes: [LaneSpec]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(lanes)
    }

    static func validateConfiguration(_ lanes: [LaneSpec]) throws {
        try validate(lanes, name: "Your check lane configuration")
        try validateLinks(lanes)
    }

    static func export(_ lanes: [LaneSpec], to url: URL) throws {
        guard !lanes.isEmpty else { throw Failure(message: "There are no check lanes to share.") }
        try replace(lanes, at: url)
    }

    static func replace(_ lanes: [LaneSpec], at url: URL) throws {
        try validateConfiguration(lanes)
        try encode(lanes).write(to: url, options: .atomic)
    }

    func save() throws -> [LaneSpec] {
        guard try Self.read(destination) == original else {
            throw Failure(message: "Your lanes.json changed during preview. Select the file again to review the changes.")
        }
        let updates = Dictionary(uniqueKeysWithValues: incoming.map { ($0.id, $0) })
        let merged = existing.map { updates[$0.id] ?? $0 } + incoming.filter { lane in
            !existing.contains { $0.id == lane.id }
        }
        try Self.encode(merged).write(to: destination, options: .atomic)
        return merged
    }
}
