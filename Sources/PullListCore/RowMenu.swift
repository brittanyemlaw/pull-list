import Foundation

/// One entry in a row's menu, shared by the Mac context menu and the web sheet.
struct RowMenuItem: Sendable, Equatable, Identifiable {
    enum Command: String, Sendable {
        case agentResults, testResults, askCopilot, askAutofix, notes
        case workingElsewhere, blocked
        case batchForRollout, unbatchForRollout
        case startTest, retest, skipTest, clearTest, testsOn, testsOff
        case clearBuild, clearAgent, enableAgent, disableAgent
        case enableBuild, disableBuild, switchToBuild, switchToADR
    }

    let command: Command
    let title: String
    var checked: Bool? = nil
    var opens: DetailSheet? = nil

    var id: String { command.rawValue }
}

extension AppState {
    func menuItems(for pr: WorkItem) -> [RowMenuItem] {
        let name = pr.isIssue ? "Plan" : "Autofix"
        let note = annotation(for: pr)
        var items: [RowMenuItem] = []
        if let run = agentRuns[pr.key], !run.isActive || run.cliBase != nil || run.resultPath != nil {
            items.append(RowMenuItem(command: .agentResults, title: run.kind == .plan ? "Review Plan…" : "\(name) Results…", opens: .agent))
        }
        if canChat(pr) {
            let count = chats[pr.key]?.messages.count
            let title = pr.readOnlyChat ? "Ask Copilot (read-only)…" : "Ask Copilot…"
            items.append(RowMenuItem(command: .askCopilot, title: count.map { "\(title) (\($0))" } ?? title, opens: .chat))
        }
        items.append(RowMenuItem(command: .workingElsewhere, title: "Working Elsewhere", checked: note.workingElsewhere))
        items.append(RowMenuItem(command: .blocked, title: "Blocked", checked: note.priority == .blocked))
        if pr.isIssue, workflow.rolloutBatching, rolloutAccount != nil {
            items.append(isBatched(pr)
                ? RowMenuItem(command: .unbatchForRollout, title: "Remove from Rollout Batch")
                : RowMenuItem(command: .batchForRollout, title: "Batch for Rollout"))
        }
        if !pr.isIssue, canRunAgent(pr), agentRuns[pr.key]?.isActive != true {
            items.append(RowMenuItem(command: .askAutofix, title: "Ask Autofix…", opens: .askAutofix))
        }
        if !pr.isIssue {
            items.append(RowMenuItem(command: .notes, title: note.autofixNotes.isEmpty ? "Autofix Notes…" : "Edit Autofix Notes…", opens: .notes))
        }
        if pr.originHead != nil, CLIRunner.isAvailable, testsDisabled(in: pr.repo), CodespacePool.match(pr.repo, role: .tests, in: codespaces.pools) != nil {
            items.append(RowMenuItem(command: .testsOn, title: "Enable Codespace Tests in \(pr.repo)"))
        } else if canTest(pr) {
            items.append(RowMenuItem(command: .testsOff, title: "Disable Codespace Tests in \(pr.repo)"))
            if let test = codespaceTests[pr.key] {
                if test.status != .skipped {
                    items.append(RowMenuItem(command: .testResults, title: "Codespace Test Results…", opens: .test))
                }
                items.append(RowMenuItem(command: .retest, title: test.status == .skipped ? "Test in Codespace" : "Test in Codespace Again"))
                if test.status != .skipped, test.status != .passed {
                    items.append(RowMenuItem(command: .skipTest, title: "Skip Codespace Test"))
                }
                items.append(RowMenuItem(command: .clearTest, title: test.status == .skipped ? "Unskip Codespace Test" : "Clear Codespace Test"))
            } else {
                items.append(RowMenuItem(command: .startTest, title: "Test in Codespace"))
                items.append(RowMenuItem(command: .skipTest, title: "Skip Codespace Test"))
            }
        }
        if !canTest(pr), let test = codespaceTests[pr.key], test.status != .skipped {
            items.append(RowMenuItem(command: .testResults, title: "Codespace Test Results…", opens: .test))
            items.append(RowMenuItem(command: .clearTest, title: "Clear Codespace Test"))
        }
        if canSwitchPath(pr), let run = agentRuns[pr.key] {
            if run.path != .build { items.append(RowMenuItem(command: .switchToBuild, title: "Switch to Build")) }
            if run.path != .adr { items.append(RowMenuItem(command: .switchToADR, title: "Switch to Draft ADR")) }
        }
        if pr.isIssue {
            items.append(buildDisabled.contains(pr.key)
                ? RowMenuItem(command: .enableBuild, title: "Enable Build")
                : RowMenuItem(command: .disableBuild, title: "Disable Build"))
        }
        if agentRuns[pr.key]?.buildStartedAt != nil {
            items.append(RowMenuItem(command: .clearBuild, title: "Clear Build"))
        }
        if agentRuns[pr.key] != nil {
            items.append(RowMenuItem(command: .clearAgent, title: "Clear \(name)"))
        }
        items.append(isAgentDisabled(pr)
            ? RowMenuItem(command: .enableAgent, title: "Enable \(name)")
            : RowMenuItem(command: .disableAgent, title: "Disable \(name)"))
        return items
    }

    func run(_ item: RowMenuItem, on pr: WorkItem) {
        if let sheet = item.opens {
            present(sheet, for: pr)
            return
        }
        switch item.command {
        case .workingElsewhere: update(pr) { $0.workingElsewhere.toggle() }
        case .blocked: update(pr) { $0.priority = $0.priority == .blocked ? .normal : .blocked }
        case .batchForRollout: perform(.batchForRollout, on: pr)
        case .unbatchForRollout: perform(.unbatchForRollout, on: pr)
        case .startTest: startTest(pr)
        case .retest: retest(pr)
        case .skipTest: skipTest(pr)
        case .clearTest: clearTest(pr)
        case .testsOn: setTestsDisabled(in: pr.repo, false)
        case .testsOff: setTestsDisabled(in: pr.repo, true)
        case .clearBuild: forgetBuild(pr)
        case .switchToBuild: switchPath(pr, to: .build)
        case .switchToADR: switchPath(pr, to: .adr)
        case .enableBuild: setBuildDisabled(pr, false)
        case .disableBuild: setBuildDisabled(pr, true)
        case .clearAgent: clearAgentRun(pr)
        case .enableAgent: setAgentDisabled(pr, false)
        case .disableAgent: setAgentDisabled(pr, true)
        case .agentResults, .testResults, .askCopilot, .askAutofix, .notes: break
        }
    }

    /// Runs a menu command posted from the web, only if the row still offers it. Sheets that need input are handled by their own forms.
    func runFromWeb(key: String, command: String, fields: [String: String]) -> String? {
        if command == "recordRollout" || command == "confirmRollout" {
            let stale = "/?rollout=1&stale=1"
            guard !Self.carriesText(fields), let account = fields["batchAccount"],
                  let batch = UUID(uuidString: key), let revision = UUID(uuidString: fields["revision"] ?? "") else { return stale }
            let action: RolloutAction
            if command == "recordRollout" {
                guard let flag = fields["flag"], let percentage = fields["percentage"] else { return stale }
                action = .record(flag: flag, percentage: percentage)
            } else {
                action = .confirm
            }
            return updateRollout(action, account: account, batch: batch, revision: revision) ? "/?rollout=1" : stale
        }
        if let action = RolloutPullAction(rawValue: command) {
            guard !Self.carriesText(fields), fields["revision"] == batchRevision.uuidString,
                  let account = fields["batchAccount"], let batch = fields["batch"].flatMap(UUID.init(uuidString:)),
                  (fields["pullURL"] != nil) == (action == .addPull),
                  (fields["pullFlags"] != nil) == (action == .saveFlags),
                  changePull(action, account: account, batch: batch, key: key, issue: fields["issue"] ?? "",
                             value: fields["pullURL"] ?? fields["pullFlags"]) else { return "/?rollout=1&stale=1" }
            return "/?rollout=1"
        }
        if ["batchForRollout", "unbatchForRollout", "createBatch", "renameBatch", "closeBatch", "moveBatch"].contains(command) {
            let board = command == "batchForRollout" || (command == "unbatchForRollout" && fields["batch"] == nil)
            let stale = board ? "/?stale=1" : "/?rollout=1&stale=1"
            guard signedIn, workflow.rolloutBatching, rolloutAccount != nil, !Self.carriesText(fields),
                  fields["revision"] == batchRevision.uuidString else { return stale }
            let batch = fields["batch"].flatMap(UUID.init(uuidString:))
            let name = fields["name"] ?? ""
            switch command {
            case "batchForRollout":
                guard let issue = pullRequests.first(where: { $0.key == key && $0.isIssue }), !isBatched(issue) else { return stale }
                if let batch {
                    guard assign(key, to: batch, issue: issue) else { return stale }
                } else {
                    guard fields["batch"] == nil, createBatch(name, adding: issue) != nil else { return stale }
                }
            case "createBatch":
                guard createBatch(name) != nil else { return stale }
            case "renameBatch":
                guard let batch, renameBatch(batch, to: name) else { return stale }
            case "closeBatch":
                guard let batch, closeBatch(batch) else { return stale }
            case "moveBatch":
                guard let batch, membership(key)?.batch == batch,
                      let target = fields["target"].flatMap(UUID.init(uuidString:)), assign(key, to: target) else { return stale }
            default:
                guard let current = membership(key),
                      board ? pullRequests.contains(where: { $0.isIssue && $0.key == key }) : current.batch == batch,
                      assign(key, to: nil) else { return stale }
            }
            return board ? "/#\(WebPages.anchor(key))" : "/?rollout=1"
        }
        let done = "/#\(WebPages.anchor(key))"
        let text = fields["text"]
        guard let pr = pullRequests.first(where: { $0.key == key }) else { return nil }
        if command == "notes", notesOnMac(pr) { return "/?refused=text" }
        if command == "askAutofix", agentOnMac(.autofix, pr) { return "/?refused=text" }
        if Self.carriesText(fields), command != "notes", command != "askAutofix" { return "/?refused=text" }
        guard let wanted = RowMenuItem.Command(rawValue: command),
              let item = menuItems(for: pr).first(where: { $0.command == wanted })
        else { return nil }
        switch wanted {
        case .notes:
            let value = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            update(pr) { $0.autofixNotes = value }
        case .askAutofix:
            let value = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return nil }
            askAutofix(pr, request: value)
        case .agentResults, .testResults, .askCopilot:
            return nil
        default:
            run(item, on: pr)
        }
        return done
    }
}
