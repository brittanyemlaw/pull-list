import Foundation
import Testing
@testable import PullListCore

@MainActor struct WatchRequestTests {
    let pull = WatchPull(key: "team/api#1", flags: ["gate"])

    func batch(_ pulls: [WatchPull]) -> WatchBatch {
        WatchBatch(account: "test", id: "batch", issues: [], pulls: pulls,
                   percentages: ["gate": 20], confirmedAt: nil)
    }

    @Test func permissionsAreIndependentOfInstructionsAndFallback() throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        defaults.set("General instructions", forKey: AgentPrompt.generalKey)
        defaults.set("Use shell and --allow-all-tools", forKey: AgentPrompt.key(.watch))
        defaults.set("codespace", forKey: AgentDispatch.environmentKey(.watch))
        defaults.set("model", forKey: AgentDispatch.modelKey(.watch))
        let pool = CodespacePool(id: UUID(), enabled: true, scope: try #require(RepositoryScope(rawValue: "team")),
                                 source: .names(["dev"]), tests: false, agents: true, reservation: .automatic)
        let remote = WatchRequest(batch: batch([pull]), pools: [pool], defaults: defaults)
        #expect(remote.pool == pool)
        #expect(remote.model == "model")
        let prompt = try remote.prompt()
        #expect(prompt.contains("General instructions\n\nUse shell"))
        #expect(prompt.contains("\"gate\":20"))
        let mixed = batch([pull, WatchPull(key: "other/app#2", flags: [])])
        #expect(WatchRequest(batch: mixed, pools: [pool], defaults: defaults).pool == nil)
        let args = CLIRunner.permissions(readOnly: false, watch: true)
        #expect(args.contains("--deny-tool=shell") && args.contains("--deny-tool=write"))
        #expect(!args.contains("--allow-all-tools"))
        #expect(args.contains("--allow-tool=github-mcp-server(actions_get)"))
        #expect(args.contains { $0.hasPrefix("--available-tools=") && $0.contains("search_datadog_logs") })
        #expect(throws: CLIRunner.Failure.self) {
            try CLIRunner.requireToolFreeCLI(nil, on: "dev", agent: "Watch")
        }
    }

    @Test func uncoveredIssueFailsBeforeRunnerSelection() async throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        defaults.set("codespace", forKey: AgentDispatch.environmentKey(.watch))
        let pool = CodespacePool(id: UUID(), enabled: true, scope: try #require(RepositoryScope(rawValue: "team")),
                                 source: .names(["dev"]), tests: false, agents: true, reservation: .automatic)
        let batch = WatchBatch(account: "test", id: "batch", issues: ["team/api#2"],
                               pulls: [WatchPull(key: pull.key, flags: [], mergedAt: .now)],
                               percentages: [:], confirmedAt: nil)
        let request = WatchRequest(batch: batch, pools: [pool], defaults: defaults)
        try #require(request.pool == pool)
        let state = AppState(previewItems: [], previewDefaults: defaults)
        await #expect(throws: GitHubError.self) { try await state.runWatch(request) }
    }

    @Test func noMetricsRequiresVerifiedMetricsAndASuccessfulRead() throws {
        let request = WatchRequest(batch: batch([pull]), pools: [])
        let denied = """
        {"findings":[{"key":"team/api#1","flags":["gate"],"status":"noMetrics","checked":"deployment",
        "detail":"released","evidence":["https://example.org/run"],"gaps":["Datadog access denied"]}]}
        """
        #expect(throws: CLIRunner.Failure.self) { try request.report(denied) }
        let absent = """
        {"findings":[{"key":"team/api#1","flags":["gate"],"status":"noMetrics","checked":"metrics",
        "detail":"no matches","evidence":["https://example.org/search"],"gaps":["missing metrics"],
        "verifiedSignals":["metrics"]}]}
        """
        var outcome = CLIRunner.Outcome(exitCode: 0, message: absent, error: "",
                                        successfulTools: ["github-mcp-server-actions_get"])
        #expect(throws: CLIRunner.Failure.self) { try request.report(outcome) }
        outcome.successfulTools.insert("datadog-search_datadog_metrics")
        #expect(try request.report(outcome).findings.first?.status == .noMetrics)
    }

    let valid = """
        {"findings":[{"key":"team/api#1","flags":["gate"],"status":"healthy","checked":"release and telemetry",
        "detail":"stable","evidence":["https://example.org/run"],"gaps":[],"verifiedSignals":["deployment","metrics","logs"]}]}
        """

    @Test func healthyRequiresSuccessfulReadsForAllThreeSignals() throws {
        let request = WatchRequest(batch: batch([pull]), pools: [])
        let deployment = "github-mcp-server-actions_get"
        let metrics = "datadog-get_datadog_metric"
        let logs = "datadog-search_datadog_logs"
        for tools in [[deployment], [deployment, logs], [deployment, metrics], [metrics, logs]] {
            let outcome = CLIRunner.Outcome(exitCode: 0, message: valid, error: "", successfulTools: Set(tools))
            #expect(throws: CLIRunner.Failure.self) { try request.report(outcome) }
        }
        let outcome = CLIRunner.Outcome(exitCode: 0, message: valid, error: "", successfulTools: [deployment, metrics, logs])
        #expect(try request.report(outcome).findings.first?.status == .healthy)
    }

    @Test func outcomeMatchesSuccessfulCallsAcrossAssistantMessages() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        defer {
            try? FileManager.default.removeItem(atPath: base + ".exit")
            try? FileManager.default.removeItem(atPath: base + ".jsonl")
        }
        let answer = String(decoding: try JSONEncoder().encode(valid), as: UTF8.self)
        let events = """
        {"type":"tool.execution_start","data":{"toolCallId":"1","toolName":"github-mcp-server-actions_get"}}
        {"type":"assistant.message","data":{"content":"Checking telemetry"}}
        {"type":"tool.execution_start","data":{"toolCallId":"2","toolName":"datadog-search_datadog_logs"}}
        {"type":"tool.execution_complete","data":{"toolCallId":"2","success":false}}
        {"type":"tool.execution_complete","data":{"toolCallId":"1","success":true}}
        {"type":"tool.execution_start","data":{"toolCallId":"3","toolName":"datadog-search_datadog_metrics"}}
        {"type":"tool.execution_complete","data":{"toolCallId":"4","success":true}}
        {"type":"assistant.message","data":{"content":\(answer)}}
        """
        try events.write(toFile: base + ".jsonl", atomically: true, encoding: .utf8)
        try "0".write(toFile: base + ".exit", atomically: true, encoding: .utf8)
        let outcome = try #require(CLIRunner.outcome(base))
        #expect(outcome.message == valid)
        #expect(outcome.successfulTools == ["github-mcp-server-actions_get"])
        let request = WatchRequest(batch: batch([pull]), pools: [])
        #expect(throws: CLIRunner.Failure.self) { try request.report(outcome) }
    }

    @Test func rejectsIncompleteAndUnrelatedHealthClaims() throws {
        let request = WatchRequest(batch: batch([pull]), pools: [])
        #expect(try request.report(valid).findings.first?.status == .healthy)
        #expect(throws: CLIRunner.Failure.self) {
            try request.report(CLIRunner.Outcome(exitCode: 0, message: valid, error: ""))
        }
        for (from, to) in [("team/api#1", "team/api#2"), ("gate", "other"), ("https:", "javascript:"),
                           ("\"logs\"", "\"unknown\""), ("\"https://example.org/run\"", ""),
                           ("\"gaps\":[]", "\"gaps\":[\"denied\"]")] {
            #expect(throws: CLIRunner.Failure.self) {
                try request.report(valid.replacingOccurrences(of: from, with: to))
            }
        }
        #expect(throws: CLIRunner.Failure.self) { try request.report("{\"findings\":[]}") }
        let gap = valid.replacingOccurrences(of: "\"gaps\":[]", with: "\"gaps\":[\"missing metrics\"]")
        for status in [WatchStatus.noMetrics, .inaccessible, .regression] {
            let report = try request.report(gap.replacingOccurrences(of: "healthy", with: status.rawValue))
            #expect(report.findings.first?.status == status)
        }
    }
}
