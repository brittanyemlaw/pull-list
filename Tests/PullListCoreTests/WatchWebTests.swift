import Foundation
import Testing
@testable import PullListCore

@MainActor
struct WatchWebTests {
    private func preview() throws -> AppState {
        let issues = (1...3).map { item($0, "Issue \($0)", .none, .none, issue: true) }
        let state = AppState(previewItems: issues)
        state.workflow.rolloutBatching = true
        for issue in issues {
            state.perform(.batchForRollout, on: issue)
            let pull = try #require(BuildPull(["url": "https://github.com/sample/atlas/pull/\(issue.number + 10)",
                                               "featureFlags": ["gate"]]))
            state.annotations.record([pull], issue: issue.key, account: "preview")
        }
        try #require(state.moveRollout(issues[2].key, to: nil, newName: "Next <wave>"))
        return state
    }

    @Test func pairedControlIsBoundToTheVisibleBatchAndAccount() throws {
        let state = try preview()
        let id = try #require(state.rolloutRows?.first(where: { $0.batchID != "default" })?.batchID)
        let body = "batchAccount=preview&batchID=\(id)&action="
        for extra in ["&prompt=do+more", "&text=", "&instructions=read", "&action=extend", "&batchID=default"] {
            #expect(!state.watchFromWeb(body + "start" + extra))
        }
        #expect(!state.watchFromWeb(body + "move"))
        #expect(!state.watchFromWeb("batchAccount=other&batchID=\(id)&action=start"))
        #expect(!state.watchFromWeb("batchAccount=preview&batchID=unknown&action=start"))
        #expect(state.rolloutRows?.allSatisfy { $0.watch == nil } == true)
        func window() -> WatchWindow? { state.rolloutRows?.first(where: { $0.batchID == id })?.watch }
        #expect(state.watchFromWeb(body + "start"))
        let end = try #require(window()?.end)
        #expect(state.watchFromWeb(body + "extend"))
        let extended = try #require(window()?.end)
        #expect(extended > end)
        #expect(state.watchFromWeb(body + "stop"))
        #expect(window()?.stopped == true)
        #expect(state.watchFromWeb(body + "restart"))
        #expect(window()?.active == true)
        #expect(state.rolloutRows?.filter { $0.batchID == "default" }.allSatisfy { $0.watch == nil } == true)
        state.rolloutAccount = "other"
        #expect(!state.watchFromWeb(body + "stop"))
    }

    @Test func oneFormPerBatchWithEvidenceAndSeparateMonitoringFailure() throws {
        let state = try preview()
        let tab = try #require(state.createTab("Work", copying: nil, includeNew: false))
        var rows = try #require(state.rolloutRows)
        var watch = WatchWindow(start: .now)
        watch.failure = "Runner <offline>"
        watch.missed = 2
        watch.lastSuccess = .now
        watch.report = WatchReport(findings: [
            WatchFinding(key: "sample/atlas#11", flags: ["gate"], status: .regression,
                         checked: "API latency", detail: "p95 > 1s",
                         evidence: ["https://example.org/chart?a=1&b=2"], gaps: ["Logs unavailable"])
        ])
        for index in rows.indices where rows[index].batchID == "default" { rows[index].watch = watch }
        func page(redacted: Bool) -> String {
            WebPages.list([], repositories: [], rollout: rows, showingRollout: true,
                          boardTabs: state.boardTabs, tabID: tab, redacted: redacted)
        }
        let html = page(redacted: false)
        #expect(html.components(separatedBy: "action=\"/watch?tab=\(tab)\"").count == 3)
        #expect(html.components(separatedBy: "Watch check failed: Runner &lt;offline&gt;").count == 2)
        for text in ["Next &lt;wave&gt;", "Regression", "sample/atlas#11", "API latency", "p95 &gt; 1s",
                     "https://example.org/chart?a=1&amp;b=2", "Gap: Logs unavailable", "Missed: 2", "Last success:"] {
            #expect(html.contains(text))
        }
        for action in ["start", "extend", "stop", "restart"] {
            #expect(html.components(separatedBy: "name=\"action\" value=\"\(action)\"").count == 2)
        }
        let hidden = page(redacted: true)
        #expect(!hidden.contains("example.org/chart"))
        #expect(!hidden.contains("API latency"))
        #expect(!hidden.contains("Next &lt;wave&gt;"))
    }
}
