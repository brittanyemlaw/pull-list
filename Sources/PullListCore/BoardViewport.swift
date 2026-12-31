import SwiftUI

struct BoardOrder: Equatable {
    let ids: [String]
    let search: String
    let collapsed: Set<String>
    let sort: SortMode
    let move: Int
    var stacked: Set<String> = []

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
        let height = table.frame.height
        let visibleRows = table.rows(in: table.visibleRect)
        let first = visibleRows.location
        guard origin.y > 0, old.ids.indices.contains(first), first < table.numberOfRows,
              let target = old.targetRow(for: first, in: new) else { return }
        let clipped = origin.y - table.rect(ofRow: first).minY
        let replacing = old.ids[first] != new.ids[target]
        // Invalidating a visible successor's height can replace its measurement with an estimate.
        let measuredHeight: CGFloat?
        if replacing, let previous = old.ids.firstIndex(of: new.ids[target]), visibleRows.contains(previous) {
            measuredHeight = table.rect(ofRow: previous).height
        } else {
            measuredHeight = nil
        }

        // List applies its diff after onChange. AppKit can move the origin by the
        // change in document height, keeping the distance to the bottom fixed.
        pending = Task { @MainActor [weak table] in
            guard !Task.isCancelled, let table, let window = table.window,
                  table.visibleRect.minX == origin.x else { return }
            let shift = table.visibleRect.minY - origin.y
            let growth = table.frame.height - height
            if shift != 0 && shift != growth {
                // AppKit can adjust for remeasured rows but not the inserted prefix.
                let added = new.ids.count - old.ids.count
                guard added > 0, target == first + added, table.numberOfRows == new.ids.count,
                      new.ids.dropFirst(added).elementsEqual(old.ids) else { return }
                let prefixHeight = table.rect(ofRow: added).minY - table.rect(ofRow: 0).minY
                guard shift == growth - prefixHeight else { return }
            }
            window.layoutIfNeeded()
            guard !Task.isCancelled, table.numberOfRows == new.ids.count else { return }
            if replacing && measuredHeight == nil {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0
                    table.noteHeightOfRows(withIndexesChanged: IndexSet(integer: target))
                }
                window.layoutIfNeeded()
                guard !Task.isCancelled, table.numberOfRows == new.ids.count else { return }
            }
            @MainActor func targetY() -> CGFloat {
                let rect = table.rect(ofRow: target)
                let height = measuredHeight ?? rect.height
                return rect.minY + min(clipped, max(0, height - 1))
            }
            let y = targetY()
            guard y != table.visibleRect.minY else { return }
            table.scroll(NSPoint(x: origin.x, y: y))
            // Measuring rows can move the target or the viewport.
            window.layoutIfNeeded()
            guard !Task.isCancelled, table.numberOfRows == new.ids.count else { return }
            let finalY = targetY()
            if finalY != table.visibleRect.minY {
                table.scroll(NSPoint(x: origin.x, y: finalY))
            }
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
