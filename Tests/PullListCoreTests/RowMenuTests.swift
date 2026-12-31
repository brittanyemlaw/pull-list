import Foundation
import Testing
@testable import PullListCore

@MainActor
struct RowMenuTests {
    @Test(arguments: [true, false])
    func blockedAndWorkingElsewhereAreIndependent(issue: Bool) throws {
        let row = item(1, "Map", .none, .none, issue: issue)
        let state = AppState(previewItems: [row])
        func action(_ command: RowMenuItem.Command) throws -> RowMenuItem {
            try #require(state.menuItems(for: row).first { $0.command == command })
        }
        let blocked = try action(.blocked)
        #expect(blocked.checked == false)
        state.run(blocked, on: row)
        #expect(try action(.workingElsewhere).checked == false)
        state.run(try action(.workingElsewhere), on: row)
        #expect(try action(.blocked).checked == true)
        #expect(state.step(for: row)?.id == "blocked")
        let html = WebPages.actions(try #require(state.webItem(key: row.key)))
        #expect(html.contains("Blocked<span>✓ on"))
        #expect(!html.contains("value=\"priority:"))
        #expect(state.runFromWeb(key: row.key, command: "priority:normal", fields: [:]) == nil)
        #expect(state.runFromWeb(key: row.key, command: "blocked", fields: [:]) != nil)
        #expect(state.annotation(for: row).priority == .normal)
        #expect(state.step(for: row)?.id == "working-elsewhere")
        #expect(try action(.workingElsewhere).checked == true)
    }

    @Test(arguments: ["high", "low", "blocked"])
    func legacyAnnotationsDropHammerOnly(priority: String) throws {
        let data = Data("""
        {"priority":"\(priority)","workingMarker":"abc","workingSince":123,"workingElsewhere":true,
         "order":7,"plugin":{"label":"saved"}}
        """.utf8)
        let note = try JSONDecoder().decode(Annotation.self, from: data)
        let saved = try JSONEncoder().encode(note)
        let fields = try #require(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        #expect(fields["priority"] as? String == (priority == "blocked" ? "blocked" : "normal"))
        #expect(fields["workingMarker"] == nil)
        #expect(fields["workingSince"] == nil)
        #expect(fields["workingElsewhere"] as? Bool == true)
        #expect(fields["order"] as? Int == 7)
        #expect(fields["plugin"] as? [String: String] == ["label": "saved"])
    }

    @Test func hammerNoLongerPausesAutoButPluginWorkDoes() throws {
        final class Working: PullListPlugin {
            func isWorking(on item: WorkItem) -> Bool { true }
        }
        var pr = item(1, "Map", .failure, .none, head: "abc")
        pr.rerunTargets = [RerunTarget(kind: .workflowRun, id: 42)]
        let state = AppState(previewItems: [pr])
        let data = Data(#"{"workingMarker":"abc","workingSince":123}"#.utf8)
        state.annotations[pr.key] = try JSONDecoder().decode(Annotation.self, from: data)
        #expect(state.step(for: pr)?.auto == true)
        state.install([Working()])
        #expect(state.step(for: pr)?.id == "working")
        #expect(state.step(for: pr)?.auto == false)
    }

    @Test func prioritySortPutsBlockedLastAndNewestFirstWithinEachGroup() {
        let items = (1...4).map { item($0, "Map", .none, .none, updatedAt: Date(timeIntervalSince1970: Double($0))) }
        let state = AppState(previewItems: items)
        let previous = UserDefaults.standard.string(forKey: "sortMode")
        defer { UserDefaults.standard.set(previous, forKey: "sortMode") }
        state.sortMode = .priority
        for row in items where row.number.isMultiple(of: 2) {
            state.annotations[row.key] = Annotation(priority: .blocked)
        }
        #expect(state.sorted.map(\.number) == [3, 1, 4, 2])
    }
}
