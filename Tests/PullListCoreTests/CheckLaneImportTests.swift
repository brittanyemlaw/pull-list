import Foundation
import Testing
@testable import PullListCore

@Test func firstLaneImportCreatesSettingsOnConfirmationOnly() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let input = Data(#"[{"id":"gate","label":"Gate","match":"approval"}]"#.utf8)
    let preview = try CheckLaneImport(data: input, destination: url, plugins: [])
    #expect(!FileManager.default.fileExists(atPath: url.path))
    _ = try preview.save()
    let saved = try JSONDecoder().decode([LaneSpec].self, from: Data(contentsOf: url))
    #expect(saved == preview.incoming)
}

@Test func importingLanesPreviewsOverridesAndKeepsUnrelatedLanes() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let original = Data(#"[{"id":"keep","label":"Keep","match":"keep"},{"id":"update","label":"Old","match":"old"}]"#.utf8)
    try original.write(to: url)
    let input = Data(#"""
    [
      {"id":"update","label":"New","match":"new","hidden":true},
      {"id":"deploy","label":"Deploy","match":"gate","link":"https://example.com/{owner}/{repo}/{number}"}
    ]
    """#.utf8)
    let plugin = LaneSpec(id: "deploy", label: "Plugin", match: "deploy")
    let preview = try CheckLaneImport(data: input, destination: url, plugins: [plugin])
    #expect(preview.replaced == ["update", "deploy"])
    #expect(try Data(contentsOf: url) == original)
    let saved = try preview.save()
    #expect(saved.map(\.id) == ["keep", "update", "deploy"])
    #expect(saved[1].hidden == true && saved[1].matches("New status"))
    #expect(saved[2].expandLink(repo: "team/app", number: 7) == "https://example.com/team/app/7")
    #expect(try JSONDecoder().decode([LaneSpec].self, from: Data(contentsOf: url)) == saved)
}

@Test func invalidLaneImportsLeaveNoFile() {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    for json in [
        "[]", "not JSON",
        #"[{"id":"a","label":"A","match":" "}]"#,
        #"[{"id":"a","label":"A","match":"x"},{"id":"a","label":"B","match":"y"}]"#,
        #"[{"id":"a","label":"A","match":"x","link":"file:///tmp/test"}]"#
    ] {
        #expect(throws: CheckLaneImport.Failure.self) {
            try CheckLaneImport(data: Data(json.utf8), destination: url, plugins: [])
        }
    }
    #expect(!FileManager.default.fileExists(atPath: url.path))
}

@Test func importDoesNotOverwriteChangedOrUnreadableSettings() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let input = Data(#"[{"id":"a","label":"A","match":"gate"}]"#.utf8)
    let preview = try CheckLaneImport(data: input, destination: url, plugins: [])
    let edited = Data("unfinished edit".utf8)
    try edited.write(to: url)
    #expect(throws: CheckLaneImport.Failure.self) { try preview.save() }
    #expect(throws: CheckLaneImport.Failure.self) {
        try CheckLaneImport(data: input, destination: url, plugins: [])
    }
    #expect(try Data(contentsOf: url) == edited)
}
