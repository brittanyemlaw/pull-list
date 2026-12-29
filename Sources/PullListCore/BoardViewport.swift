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
        let visibleRows = table.rows(in: table.visibleRect)
        let first = visibleRows.location
        guard origin.y > 0, old.ids.indices.contains(first), first < table.numberOfRows,
              let target = old.targetRow(for: first, in: new) else { return }
        let clipped = origin.y - table.rect(ofRow: first).minY
        let replacing = old.ids[first] != new.ids[target]
        print("anchor capture", first, old.ids[first], target, origin.y, clipped, table.frame.height)
        // Invalidating a visible successor's height can replace its measurement with an estimate.
        let measuredHeight: CGFloat?
        if replacing, let previous = old.ids.firstIndex(of: new.ids[target]), visibleRows.contains(previous) {
            measuredHeight = table.rect(ofRow: previous).height
        } else {
            measuredHeight = nil
        }

        // List applies its diff after onChange. Only correct an unchanged scroll origin.
        pending = Task { @MainActor [weak table] in
            if let table {
                print("anchor task", target, table.visibleRect.minY, table.rect(ofRow: target), table.frame.height, Task.isCancelled)
            }
            guard !Task.isCancelled, let table, let window = table.window,
                  table.visibleRect.origin == origin else { return }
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
            print("anchor layout", target, table.visibleRect.minY, y)
            guard y != table.visibleRect.minY else { return }
            table.scroll(NSPoint(x: origin.x, y: y))
            // Bringing the target onscreen can replace estimated heights above it.
            window.layoutIfNeeded()
            guard !Task.isCancelled, table.numberOfRows == new.ids.count else { return }
            let finalY = targetY()
            print("anchor final", target, table.visibleRect.minY, finalY)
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
