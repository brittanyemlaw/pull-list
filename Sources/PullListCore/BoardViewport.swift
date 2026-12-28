import SwiftUI

struct BoardOrder: Equatable {
    let ids: [String]
    let search: String
    let collapsed: Set<String>
    let sort: SortMode
    let move: Int

    func targetRow(for first: Int, in new: BoardOrder) -> Int? {
        if let row = new.ids.firstIndex(of: ids[first]) { return row }

        let positions = Dictionary(uniqueKeysWithValues: zip(new.ids, new.ids.indices))
        return ids[(first + 1)...].lazy.compactMap { positions[$0] }.first
            ?? ids[..<first].reversed().lazy.compactMap { positions[$0] }.first
    }
}

@MainActor final class BoardViewport {
    weak var table: NSTableView?
    private var pending: Task<Void, Never>?

    func preserve(from old: BoardOrder, to new: BoardOrder) {
        pending?.cancel()
        guard old.search == new.search, old.collapsed == new.collapsed,
              old.sort == new.sort, old.move == new.move, let table else { return }
        let origin = table.visibleRect.origin
        let first = table.rows(in: table.visibleRect).location
        guard origin.y > 0, old.ids.indices.contains(first), first < table.numberOfRows,
              let target = old.targetRow(for: first, in: new) else { return }
        var clipped = origin.y - table.rect(ofRow: first).minY
        let replacement = new.ids[target]
        let replacing = old.ids[first] != replacement
        if replacing, let previous = old.ids.firstIndex(of: replacement), previous < table.numberOfRows {
            print("Board anchor", old.ids[first], replacement, origin, clipped, table.rect(ofRow: previous), table.numberOfRows, new.ids.count)
            clipped = min(clipped, max(0, table.rect(ofRow: previous).height - 1))
        }

        // List applies its diff after onChange. Only correct an unchanged scroll origin.
        pending = Task { @MainActor [weak table] in
            guard !Task.isCancelled, let table, let window = table.window else { return }
            window.layoutIfNeeded()
            if replacing { print("Board layout", replacement, table.visibleRect, table.numberOfRows, table.rect(ofRow: target)) }
            guard table.numberOfRows == new.ids.count, table.visibleRect.origin == origin else { return }
            if replacing {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0
                    table.noteHeightOfRows(withIndexesChanged: IndexSet(integer: target))
                }
                window.layoutIfNeeded()
                print("Board measured", replacement, table.visibleRect, table.rect(ofRow: target), clipped)
                guard !Task.isCancelled, table.numberOfRows == new.ids.count,
                      table.visibleRect.origin == origin else { return }
            }
            let rect = table.rect(ofRow: target)
            let offset = replacing ? min(clipped, max(0, rect.height - 1)) : clipped
            let y = rect.minY + offset
            guard y != origin.y else { return }
            table.scroll(NSPoint(x: origin.x, y: y))
        }
    }
}

struct BoardTableReader: NSViewRepresentable {
    let viewport: BoardViewport

    func makeNSView(context: Context) -> Reader {
        Reader(viewport: viewport)
    }

    func updateNSView(_ view: Reader, context: Context) {}

    final class Reader: NSView {
        let viewport: BoardViewport

        init(viewport: BoardViewport) {
            self.viewport = viewport
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let table = enclosingScrollView?.documentView as? NSTableView {
                viewport.table = table
            }
        }
    }
}
