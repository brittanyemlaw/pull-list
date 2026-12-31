import Foundation

struct WebItem: Sendable {
    let row: WebRow
    let menu: [RowMenuItem]
    let notes: String
    let run: AgentRun?
    let test: CodespaceTest?
    let chat: ChatThread?
    let canRunAgent: Bool
    let buildDisabled: Bool
    /// Which results pane to show.
    let pane: DetailSheet
    let canChat: Bool
    /// Whether free text may go to this item's agent, its conversation, its autofix notes and Ask Autofix (false when they'd run on this Mac).
    var agentText = true
    var chatText = true
    var notesEditable = true
    var askAutofix = true
    var ciDetails: [String] = []
    var reviewChat = false
}

extension AppState {
    func webItem(key: String, pane: DetailSheet? = nil) -> WebItem? {
        if pane == .chat, signedIn, !redacted, let pr = reviews.chatItem(key: key) {
            let row = WebRow(key: key, repo: pr.repo, number: pr.number, title: pr.title, url: pr.url,
                             emoji: "", isIssue: false, priority: "", pill: nil, needsYou: false, lanes: [])
            return WebItem(row: row, menu: [], notes: "", run: nil, test: nil, chat: chats[key],
                           canRunAgent: false, buildDisabled: true, pane: .chat, canChat: canChat(pr),
                           chatText: !chatOnMac(pr), reviewChat: true)
        }
        guard let pr = pullRequests.first(where: { $0.key == key }) else { return nil }
        var item = WebItem(
            row: webRow(pr), menu: menuItems(for: pr), notes: annotation(for: pr).autofixNotes,
            run: agentRuns[pr.key], test: codespaceTests[pr.key], chat: chats[pr.key],
            canRunAgent: canRunAgent(pr),
            buildDisabled: buildDisabled.contains(pr.key),
            pane: pane ?? (agentRuns[pr.key] != nil ? .agent : codespaceTests[pr.key] != nil ? .test : .chat),
            canChat: canChat(pr)
        )
        item.agentText = !agentOnMac(agentRuns[pr.key]?.kind ?? (pr.isIssue ? .plan : .autofix), pr)
        item.chatText = !chatOnMac(pr)
        item.notesEditable = !notesOnMac(pr)
        item.askAutofix = !agentOnMac(.autofix, pr)
        item.ciDetails = pr.ciDetails
        return item
    }

    /// Runs a button from a web results panel if it still applies, the same checks the Mac sheets make. Returns where to go next, or nil if the page was out of date.
    func panelFromWeb(key: String, fields: [String: String]) -> String? {
        guard let pr = pullRequests.first(where: { $0.key == key }) ?? reviews.chatItem(key: key) else { return nil }
        let command = fields["cmd"] ?? ""
        if pr.reviewAccount != nil {
            guard signedIn, !redacted, ["send", "stopChat", "newChat", "doneChat"].contains(command) else { return nil }
        }
        if Self.carriesText(fields), panelTextOnMac(pr, command: command) { return "/?refused=text" }
        let here = "/item?key=\(WebPages.query(key))&pane=agent"
        let chatHere = "/item?key=\(WebPages.query(key))&pane=chat"
        let list = pr.reviewAccount == nil ? "/#\(WebPages.anchor(key))" : "/?reviews=1"
        let notes = (fields["notes"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let answers = Dictionary(uniqueKeysWithValues: fields.filter { $0.key.hasPrefix("a_") }.map { (String($0.key.dropFirst(2)), $0.value) })
        let answered = answers.values.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let run = agentRuns[pr.key]
        let test = codespaceTests[pr.key]
        let chat = chats[key]

        if command.hasPrefix("approve:"), let id = Int(command.dropFirst("approve:".count)) {
            guard let run, run.phase == .done, let issue = run.issues?.first(where: { $0.id == id }),
                  issue.status == .complete || issue.status == .rejected, !run.isSettled(issue)
            else { return nil }
            approveFindings(pr, [id])
            return here
        }

        switch command {
        case "approveAll":
            guard let run, run.phase == .done, !run.unacknowledged.isEmpty else { return nil }
            approveFindings(pr, run.unacknowledged.map(\.id))
            return here
        case "nextRound":
            guard let run, run.phase == .done, canRunAgent(pr) else { return nil }
            if run.kind == .plan {
                guard run.planState != nil else { return nil }
                let explain = Set(fields.filter { $0.key.hasPrefix("x_") && $0.value == "1" }.map { String($0.key.dropFirst(2)) })
                continuePlan(pr, input: AgentPrompt.planResponse(notes: notes, explain: explain, answers: answers))
            } else {
                guard let issues = run.issues else { return nil }
                var responses: [Int: IssueResponse] = [:]
                for issue in issues {
                    var response = IssueResponse()
                    switch fields["d_\(issue.id)"] {
                    case "accept"?: response.decision = .accept
                    case "reject"?: response.decision = .reject
                    case "explain"?: response.decision = .explain
                    default: break
                    }
                    response.text = fields["t_\(issue.id)"] ?? ""
                    if !response.isEmpty { responses[issue.id] = response }
                }
                let reply = AgentPrompt.autofixResponse(issues, responses: responses, notes: notes)
                guard !reply.isEmpty else { return nil }
                continueAutofix(pr, input: reply)
            }
            return list
        case "startOver":
            guard run != nil, canRunAgent(pr) else { return nil }
            clearAgentRun(pr)
            startAgent(pr)
            return list
        case "clearAgent":
            guard run != nil else { return nil }
            clearAgentRun(pr)
            return list
        case "approvePlan", "unapprovePlan":
            guard let run, run.kind == .plan, run.phase == .done, run.planStatus == .complete else { return nil }
            if command == "approvePlan", !notes.isEmpty || answered { return nil }
            setPlanApproved(pr, command == "approvePlan")
            return here
        case "retry":
            guard run?.kind == .plan else { return nil }
            retryPlan(pr)
            return list
        case "revert":
            guard run?.previous != nil else { return nil }
            revertPlan(pr)
            return here
        case "undoBody":
            guard run?.previousBody != nil else { return nil }
            undoBody(pr)
            return here
        case "fixTest":
            guard let test, test.needsFix || test.couldNotRun, run?.isActive != true, canRunAgent(pr) else { return nil }
            fixTest(pr, auto: false)
            return list
        case "retest":
            guard test != nil, canTest(pr) else { return nil }
            retest(pr)
            return list
        case "skipTest":
            guard let test, test.status != .skipped, test.status != .passed else { return nil }
            skipTest(pr)
            return list
        case "clearTest":
            guard test != nil else { return nil }
            clearTest(pr)
            return list
        case "send":
            let text = (fields["text"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, chat?.isRunning != true, canChat(pr) else { return nil }
            sendChat(pr, text)
            return chatHere
        case "stopChat":
            guard chat?.isRunning == true else { return nil }
            stopChat(pr)
            return chatHere
        case "newChat":
            guard chat != nil else { return nil }
            clearChat(pr)
            return chatHere
        case "doneChat":
            guard chat?.awaitingDone == true else { return nil }
            settleChat(pr)
            return list
        default:
            return nil
        }
    }
}

extension WebPages {
    private static func button(_ command: String, _ label: String, primary: Bool = false, disabled: Bool = false) -> String {
        "<button type=\"submit\" name=\"cmd\" value=\"\(escape(command))\"\(primary ? " class=\"primary\"" : "")\(disabled ? " disabled" : "")>\(escape(label))</button>"
    }

    private static func panelForm(_ key: String, _ content: String) -> String {
        "<form class=\"act panel\" method=\"post\" action=\"/panel\"><input type=\"hidden\" name=\"key\" value=\"\(escape(key))\">\(content)</form>"
    }

    static let macNote = "<p class=\"detail note\">\(escape(AppState.macTextRefusal))</p>"

    /// Drops the free-text boxes from a panel and says why.
    private static func withoutText(_ html: String) -> String {
        var out = html.replacingOccurrences(of: #"<h3>[^<]*(next round)[^<]*</h3>"#, with: "", options: .regularExpression)
        out = out.replacingOccurrences(of: #"<textarea[^>]*></textarea>"#, with: "", options: .regularExpression)
        return out
    }

    private static func text(_ value: String) -> String {
        "<p class=\"detail\">\(escape(value))</p>"
    }

    /// One pane per thing: an agent's results, the codespace test, or the Ask Copilot conversation.
    static func detail(_ item: WebItem) -> String {
        let row = item.row
        var sections = ""
        let polling: Bool
        switch item.pane {
        case .test:
            sections = item.test.map { testSection($0, item: item) } ?? text("No codespace test yet.")
            polling = item.test?.status == .running || item.test?.status == .queued
        case .chat, .askAutofix, .notes:
            sections = item.canChat ? chatSection(item) : text("Ask Copilot needs the copilot cli on the Mac.")
            polling = item.chat?.isRunning == true
        case .agent:
            sections = item.run.map { agentSection($0, item: item) } ?? text("Nothing to show yet.")
            polling = item.run?.isActive == true
        }
        let header = item.reviewChat
            ? "<a class=\"back\" href=\"/?reviews=1\">‹ Reviews</a>"
            : "<a class=\"back\" href=\"/\">‹ Pull List</a><a class=\"more\" href=\"/actions?key=\(query(row.key))\" aria-label=\"More for #\(row.number)\">⋯</a>"
        return """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover"><meta name="apple-mobile-web-app-status-bar-style" content="black-translucent"><meta name="theme-color" content="Canvas"><link rel="icon" type="image/svg+xml" href="/logo.svg">\(WebLogo.touchIconLink)<title>#\(row.number) · Pull List</title>\(style)</head><body>
        <header>\(header)</header>
        <main class="item page"\(polling ? " data-poll" : "")><div class="top"><span class="emoji">\(escape(row.emoji))</span><h2>#\(row.number) \(escape(row.title))</h2></div>
        \(pillStyle)
        <div class="meta">\(escape(row.repo))</div>
        <div class="pillcell">\(row.pill.map { pillCell($0, key: row.key, url: row.url) } ?? "")</div>
        \(sections)</main><script src="/app.js"></script></body></html>
        """
    }

    private static func agentSection(_ run: AgentRun, item: WebItem) -> String {
        let key = item.row.key
        let isPlan = run.kind == .plan
        let name = isPlan ? "Plan" : (run.kind ?? .autofix).label.capitalized
        var html = "<h3 id=\"agent\">\(escape(name))\(run.round.map { " · round \($0)" } ?? "")</h3>" + (run.locationNote.map(text) ?? "")
        if run.phase == .failed {
            html += text(run.error ?? "The agent run failed.")
            if let message = run.finalMessage, !message.isEmpty { html += "<pre class=\"log\">\(escape(message))</pre>" }
            return html + panelForm(key, "<div class=\"buttons\">\(isPlan ? button("retry", "Retry", primary: true) : button("startOver", "Start Over", primary: true, disabled: !item.canRunAgent))\(button("clearAgent", "Clear"))</div>")
        }
        if run.isActive {
            return html + text(run.progress ?? (isPlan ? "planning" : "running")) + panelForm(key, "<div class=\"buttons\">\(button("clearAgent", "Stop and Clear"))</div>")
        }
        let body = isPlan ? planBody(run, item: item) : autofixBody(run, item: item)
        return html + (item.agentText ? body : macNote + withoutText(body))
    }

    private static func autofixBody(_ run: AgentRun, item: WebItem) -> String {
        let key = item.row.key
        var html = item.ciDetails.map(text).joined()
        if let count = run.resolvedThreads, count > 0 { html += text("Resolved \(count) bot review thread\(count == 1 ? "" : "s") as you.") }
        if let note = run.bodyNote { html += text(note) }
        if let note = run.resolveNote { html += text(note) }
        var form = ""
        if run.previousBody != nil {
            form += "<div class=\"finding\"><b>Description updated</b>\(run.bodySummary.map { "<p>\(escape($0))</p>" } ?? "")<div class=\"buttons\">\(button("undoBody", "Undo Description"))</div></div>"
        }
        let issues = (run.issues ?? []).sorted { a, b in
            let aOpen = a.status.needsYou || run.awaitingApproval(a)
            let bOpen = b.status.needsYou || run.awaitingApproval(b)
            return aOpen != bOpen ? aOpen : a.id < b.id
        }
        for issue in issues {
            var controls = ""
            let id = issue.id
            switch issue.status {
            case .blocked:
                break
            case .proposal:
                controls = "<div class=\"choices\">\(choice("d_\(id)", "accept", "Accept"))\(choice("d_\(id)", "reject", "Reject"))\(choice("d_\(id)", "explain", "Explain Simpler"))</div><textarea name=\"t_\(id)\" placeholder=\"If rejecting, what should happen instead?\"></textarea>"
            case .humanInput:
                controls = "<div class=\"choices\">\(choice("d_\(id)", "explain", "Explain Simpler", checkbox: true))</div><textarea name=\"t_\(id)\" placeholder=\"Your reply\"></textarea>"
            case .complete, .rejected:
                if !run.isSettled(issue) {
                    controls = "<div class=\"buttons\">\(button("approve:\(id)", "Approve"))</div><textarea name=\"t_\(id)\" placeholder=\"Push back: what should change? Sent with Next Round\"></textarea>"
                } else {
                    controls = "<span class=\"tag ok\">approved</span><textarea name=\"t_\(id)\" placeholder=\"Feedback (optional)\"></textarea>"
                }
            }
            form += "<div class=\"finding\(issue.status.needsYou || run.awaitingApproval(issue) ? " open" : "")\"><span class=\"tag\">\(escape(issue.status.label))</span><b>\(escape(issue.title))</b>\(issue.description.isEmpty ? "" : "<p>\(escape(issue.description))</p>")\(controls)</div>"
        }
        if run.issues != nil {
            form += "<h3>Anything else for the next round</h3><textarea name=\"notes\" placeholder=\"Optional\"></textarea>"
        }
        var buttons = ""
        if run.issues != nil { buttons += button("nextRound", "Next Round", primary: true, disabled: !item.canRunAgent) }
        if !run.unacknowledged.isEmpty { buttons += button("approveAll", "Approve All (\(run.unacknowledged.count))") }
        buttons += button("startOver", "Start Over", disabled: !item.canRunAgent)
        buttons += button("clearAgent", "Clear")
        form += "<div class=\"buttons\">\(buttons)</div>"
        return html + panelForm(key, form)
    }

    private static func planBody(_ run: AgentRun, item: WebItem) -> String {
        let key = item.row.key
        let status = run.planStatus ?? .needsWork
        var form = text(status.label + (run.planApproved == true ? " · approved" : "") + (run.descriptionAccurate == false ? " · issue description out of date" : ""))
        let path: PlanPath = item.buildDisabled ? .neither : run.path
        let userChoice = item.buildDisabled || run.pathOverride != nil
        form += text("Path: \(path.label)" + (userChoice ? " (your choice)" : ""))
        if let doc = run.document {
            if !doc.summary.isEmpty { form += "<h3>Summary</h3>" + text(doc.summary) }
            if !doc.questions.isEmpty {
                form += "<h3>Questions (\(doc.openQuestions) open)</h3>"
                for question in doc.questions {
                    let explain = !question.answered ? "<div class=\"choices\">\(choice("x_\(question.id)", "1", "Explain Simpler", checkbox: true))</div>" : ""
                    let box = "<textarea name=\"a_\(escape(question.id))\" placeholder=\"\(question.answered ? "Change the answer (optional)" : "Your answer")\"></textarea>"
                    form += "<div class=\"finding\(question.answered ? "" : " open")\"><span class=\"tag\">\(question.answered ? "answered" : "open") · \(escape(question.id))</span><p>\(escape(question.question))</p>\(question.answer.map { "<p class=\"answer\">\(escape($0))</p>" } ?? "")\(explain)\(box)</div>"
                }
            }
            if !userChoice, let reason = run.pathReason { form += "<h3>Why \(path.label)</h3>" + text(reason) }
            if !doc.goal.isEmpty { form += "<h3>Goal</h3>" + text(doc.goal) }
            if !doc.assessment.isEmpty { form += "<h3>Assessment</h3>" + text(doc.assessment) }
            if !doc.plan.isEmpty { form += "<h3>Plan</h3><ol>" + doc.plan.map { "<li>\(escape($0))</li>" }.joined() + "</ol>" }
            if !doc.sources.isEmpty {
                form += "<h3>Sources</h3><ul class=\"sources\">" + doc.sources.map { source in
                    source.hasPrefix("http") ? "<li><a href=\"\(escape(source))\" target=\"_blank\" rel=\"noopener noreferrer\">\(escape(source))</a></li>" : "<li>\(escape(source))</li>"
                }.joined() + "</ul>"
            }
        } else {
            form += text("The plan state couldn't be read.")
        }
        form += "<h3>Your input for the next round</h3><textarea name=\"notes\" placeholder=\"Answers, corrections or anything else\"></textarea>"
        var buttons = ""
        if run.planState != nil { buttons += button("nextRound", "Next Round", primary: true, disabled: !item.canRunAgent) }
        if status == .complete {
            buttons += run.planApproved == true ? button("unapprovePlan", "Unapprove") : button("approvePlan", "Approve Plan")
        }
        buttons += button("retry", "Retry")
        if run.previous != nil { buttons += button("revert", "Revert") }
        buttons += button("clearAgent", "Clear")
        form += "<div class=\"buttons\">\(buttons)</div>"
        return panelForm(key, form)
    }

    private static func choice(_ name: String, _ value: String, _ label: String, checkbox: Bool = false) -> String {
        "<label class=\"choice\"><input type=\"\(checkbox ? "checkbox" : "radio")\" name=\"\(escape(name))\" value=\"\(escape(value))\">\(escape(label))</label>"
    }

    private static func testSection(_ test: CodespaceTest, item: WebItem) -> String {
        let status: String
        switch test.status {
        case .queued: status = "Waiting for a free codespace"
        case .running: status = "Testing in a codespace"
        case .passed: status = (test.problems ?? []).isEmpty ? "Passed" : "Passed, with problems"
        case .failed: status = "Failed"
        case .blocked: status = "Couldn't test"
        case .interrupted: status = "Stopped before finishing"
        case .skipped: status = "Skipped"
        }
        var html = "<h3 id=\"test\">Codespace test</h3>" + text(status + (test.status == .running ? test.progress.map { ": \($0)" } ?? "" : ""))
        if let summary = test.summary { html += text(summary) }
        if let stack = test.stack, stack.count > 1 {
            html += text("Tested together with " + stack.filter { $0 != item.row.key }.joined(separator: ", "))
        }
        html += (test.problems ?? []).map { "<div class=\"finding open\"><b>\(escape($0.title))</b><p>\(escape($0.detail))</p></div>" }.joined()
        if let count = test.screenshots, count > 0 { html += text("\(count) screenshot\(count == 1 ? "" : "s") in the PR description") }
        if let link = test.previewURL, link.hasPrefix("http") { html += "<p class=\"detail\"><a href=\"\(escape(link))\" target=\"_blank\" rel=\"noopener noreferrer\">Open Preview ↗</a></p>" }
        var buttons = ""
        if test.needsFix || test.couldNotRun { buttons += button("fixTest", "Fix with Autofix", primary: true, disabled: !item.canRunAgent || item.run?.isActive == true) }
        if item.menu.contains(where: { $0.command == .retest }) {
            buttons += button("retest", test.status == .running ? "Restart" : "Test Again")
        }
        if test.status != .skipped, test.status != .passed { buttons += button("skipTest", "Skip Test") }
        buttons += button("clearTest", "Clear")
        return html + panelForm(item.row.key, "<div class=\"buttons\">\(buttons)</div>")
    }

    private static func chatSection(_ item: WebItem) -> String {
        let chat = item.chat
        var html = "<h3 id=\"chat\">Ask Copilot\(item.reviewChat ? " (read-only)" : "")</h3><div class=\"chat\">"
        if chat?.messages.isEmpty ?? true {
            html += text("Ask anything about this \(item.row.isIssue ? "issue" : "pull request"). Copilot reads it and the code first, so the first answer takes a little while.")
        }
        html += (chat?.messages ?? []).map { "<div class=\"msg \($0.role.rawValue)\">\(escape($0.text))</div>" }.joined()
        if chat?.isRunning == true { html += "<div class=\"msg copilot thinking\"><span class=\"spin\"></span> \(escape(chat?.progress ?? "thinking"))</div>" }
        html += "</div>"
        var buttons = item.chatText ? button("send", "Send", primary: true, disabled: chat?.isRunning == true) : ""
        if chat?.isRunning == true { buttons += button("stopChat", "Stop") }
        if chat != nil { buttons += button("newChat", "New Conversation") }
        if chat?.awaitingDone == true { buttons += button("doneChat", "Done") }
        let box = item.chatText ? "<textarea name=\"text\" placeholder=\"Message\"></textarea>" : ""
        return html + (item.chatText ? "" : macNote) + panelForm(item.row.key, "\(box)<div class=\"buttons\">\(buttons)</div>")
    }
}
