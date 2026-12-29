import SwiftUI

struct BoardTabStrip: View {
    let state: AppState
    @Binding var selectedTab: UUID?
    @Binding var showingRollout: Bool
    @State private var bounds = CGRect.zero
    @State private var frames: [UUID: CGRect] = [:]
    @GestureState private var drag: DragGesture.Value?
    @State private var cancelled = false
    @State private var escapeMonitor: Any?

    private var selection: String { showingRollout ? "rollout" : selectedTab?.uuidString ?? "board" }

    private func insertion(at point: CGPoint) -> (id: UUID, side: BoardTab.Side)? {
        guard !cancelled, bounds.contains(point) else { return nil }
        for tab in state.boardTabs {
            if let frame = frames[tab.id], point.x < frame.midX { return (tab.id, .before) }
        }
        return state.boardTabs.last.map { ($0.id, .after) }
    }

    private var edge: Int {
        guard let point = drag?.location, !cancelled, bounds.contains(point) else { return 0 }
        if point.x < bounds.minX + 24 { return -1 }
        if point.x > bounds.maxX - 24 { return 1 }
        return 0
    }

    var body: some View {
        let target = drag.flatMap { insertion(at: $0.location) }
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack {
                    tabButton("Board")
                    ForEach(state.boardTabs) { tab in
                        tabButton(Redactor.text(tab.name, state.redacted), id: tab.id)
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                                frames[tab.id] = $0
                            }
                            .onDisappear { frames[tab.id] = nil }
                            .overlay(alignment: target?.side == .before ? .leading : .trailing) {
                                if target?.id == tab.id {
                                    Capsule().fill(Color.accentColor).frame(width: 3)
                                        .offset(x: target?.side == .before ? -4 : 4)
                                }
                            }
                            .highPriorityGesture(DragGesture(minimumDistance: 6, coordinateSpace: .global)
                                .updating($drag) { value, drag, _ in drag = value }
                                .onEnded { value in
                                    if let drop = insertion(at: value.location) {
                                        state.moveTab(tab.id, drop.side, drop.id)
                                    }
                                })
                    }
                    if state.workflow.rolloutBatching { tabButton("Rollout", rollout: true) }
                }
                .padding(4)
            }
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { bounds = $0 }
            .onChange(of: selection) { _, id in proxy.scrollTo(id, anchor: .center) }
            .onChange(of: state.boardTabs.map(\.id)) { _, _ in proxy.scrollTo(selection, anchor: .center) }
            .task(id: edge) {
                let direction = edge
                guard direction != 0 else { return }
                while !Task.isCancelled {
                    let next = direction < 0
                        ? state.boardTabs.last { (frames[$0.id]?.minX ?? bounds.minX) < bounds.minX }
                        : state.boardTabs.first { (frames[$0.id]?.maxX ?? bounds.maxX) > bounds.maxX }
                    guard let next else { return }
                    proxy.scrollTo(next.id.uuidString, anchor: direction < 0 ? .leading : .trailing)
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
            .onChange(of: drag != nil) { _, dragging in
                guard dragging else { endDrag(); return }
                escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    guard event.keyCode == 53 else { return event }
                    cancelled = true
                    return nil
                }
            }
            .onDisappear(perform: endDrag)
        }
    }

    private func endDrag() {
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        escapeMonitor = nil
        cancelled = false
    }

    private func tabButton(_ title: String, id: UUID? = nil, rollout: Bool = false) -> some View {
        let active = showingRollout == rollout && (rollout || selectedTab == id)
        return Button {
            showingRollout = rollout
            if !rollout { selectedTab = id }
        } label: {
            Text(verbatim: title).fontWeight(active ? .semibold : .regular).lineLimit(1).frame(maxWidth: 190)
        }
        .buttonStyle(.bordered)
        .overlay(alignment: .bottom) {
            if active { Capsule().fill(Color.accentColor).frame(height: 3).offset(y: 4) }
        }
        .accessibilityAddTraits(active ? .isSelected : [])
        .id(rollout ? "rollout" : id?.uuidString ?? "board")
    }
}
