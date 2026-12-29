import SwiftUI

struct BoardTab: Identifiable, Codable, Sendable {
    let id: UUID
    var name: String
    var includeNew: Bool
    var visible: Set<String>
    var unreadOnly: Bool?
    var hideRequested: Bool?
    var labelFilter: LabelFilter?
}

struct LabelFilter: Codable, Sendable, Equatable {
    enum Mode: String, Codable, Sendable { case showOnly, hide }

    var mode: Mode = .showOnly
    var names: Set<String> = []

    func contains(_ name: String) -> Bool {
        names.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    func matchingIssues(in items: [WorkItem]) -> Set<String> {
        guard !names.isEmpty else { return [] }
        return Set(items.lazy.filter { $0.isIssue && $0.issueLabels?.contains(where: contains) == true }.map(\.id))
    }

    func includes(_ item: WorkItem, matching: Set<String>) -> Bool {
        guard !names.isEmpty else { return true }
        let issue = item.isIssue ? item.id : item.parentID
        return (issue.map(matching.contains) ?? false) == (mode == .showOnly)
    }
}

struct BoardRepository: Sendable {
    let name: String
    let visible: Bool
}

struct BoardEntry<Item: Sendable>: Identifiable, Sendable {
    enum Content: Sendable {
        case item(Item, childCount: Int)
        case heading(String)
    }

    let id: String
    let depth: Int
    let content: Content

    static func ancestors(of id: String, in rows: [Self]) -> Set<String> {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return [] }
        var depth = rows[index].depth
        var result: Set<String> = []
        for row in rows[..<index].reversed() where row.depth < depth {
            result.insert(row.id)
            depth = row.depth
        }
        return result
    }

    func map<T: Sendable>(_ transform: (Item) -> T) -> BoardEntry<T> {
        switch content {
        case .item(let item, let count):
            return BoardEntry<T>(id: id, depth: depth, content: .item(transform(item), childCount: count))
        case .heading(let title):
            return BoardEntry<T>(id: id, depth: depth, content: .heading(title))
        }
    }
}

typealias BoardRow = BoardEntry<WorkItem>

extension BoardEntry where Item == WorkItem {
    /// Keep the board sort within each group. Searching reveals matches and their ancestors
    /// without changing which groups the user collapsed.
    static func rows(_ items: [WorkItem], collapsed: Set<String> = [], search: String = "",
                     annotations: [String: Annotation] = [:]) -> [BoardRow] {
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        var included = Set<String>()
        if !search.isEmpty {
            let number = Int(search.hasPrefix("#") ? String(search.dropFirst()) : search)
            for item in items where item.number == number || item.key.caseInsensitiveCompare(search) == .orderedSame
                || item.title.localizedCaseInsensitiveContains(search) {
                var next: WorkItem? = item
                while let current = next, included.insert(current.id).inserted {
                    next = current.parentID.flatMap { byID[$0] }
                }
            }
        }
        let groups = Dictionary(grouping: items.filter { search.isEmpty || included.contains($0.id) }) {
            $0.parentID.flatMap { byID[$0]?.id }
        }
        var rows: [BoardRow] = []
        func blocked(_ item: WorkItem) -> Bool { annotations[item.key]?.priority == .blocked }
        func append(_ item: WorkItem, depth: Int) {
            let children = groups[item.id] ?? []
            rows.append(BoardRow(id: item.id, depth: depth, content: .item(item, childCount: children.count)))
            guard !search.isEmpty || !collapsed.contains(item.id) else { return }
            let blockedChildren = children.filter(blocked)
            for child in children where blockedChildren.count < 2 || !blocked(child) {
                append(child, depth: depth + 1)
            }
            if blockedChildren.count > 1 {
                let groupID = "blocked:\(item.id)"
                rows.append(BoardRow(id: groupID, depth: depth + 1,
                                     content: .heading("\(blockedChildren.count) blocked items")))
                guard !search.isEmpty || !collapsed.contains(groupID) else { return }
                for child in blockedChildren { append(child, depth: depth + 2) }
            }
        }
        for item in groups[nil] ?? [] { append(item, depth: 0) }
        return rows
    }

    /// Only reorder real siblings at the same display depth, not headings or the other priority group.
    static func move(_ items: inout [WorkItem], visible: [BoardRow], from offsets: IndexSet, to destination: Int) {
        guard let first = offsets.first, case .item(let sourceItem, _) = visible[first].content else { return }
        let siblingIndices = visible.indices.filter { index in
            guard case .item(let item, _) = visible[index].content else { return false }
            return item.parentID == sourceItem.parentID && visible[index].depth == visible[first].depth
        }
        let siblingIDs = Set(siblingIndices.map { visible[$0].id })
        let indices = items.indices.filter { siblingIDs.contains(items[$0].id) }
        var siblings = indices.map { items[$0] }
        let selected = Set(offsets.map { visible[$0].id })
        let source = IndexSet(siblings.indices.filter { selected.contains(siblings[$0].id) })
        let target = siblingIndices.prefix { $0 < destination }.count
        siblings.move(fromOffsets: source, toOffset: target)
        for (index, item) in zip(indices, siblings) { items[index] = item }
    }
}
