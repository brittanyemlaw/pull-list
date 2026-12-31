import SwiftUI

struct RolloutPullControls: View {
    let state: AppState
    let group: BatchPulls
    @State private var url = ""
    @State private var invalidURL = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("GitHub PR URL", text: $url)
                Button("Add PR") {
                    invalidURL = !state.changePull(.addPull, account: group.account, batch: group.batch, value: url)
                    if !invalidURL { url = "" }
                }
            }
            if invalidURL { Text("Check the PR URL and batch.").foregroundStyle(.red) }
            ForEach(group.pulls) { pull in
                let title = Redactor.text(pull.id, state.redacted)
                if pull.included {
                    HStack {
                        if let url = pull.url { Link(title, destination: url) }
                        if pull.shipped {
                            Text("Merged")
                        } else if let status = pull.status {
                            Text(status)
                            Button("Retry") { change(.retryPull, pull) }
                        } else {
                            Text("Checking merge…")
                        }
                        if pull.direct { Button("Remove PR") { change(.removePull, pull) } }
                    }
                    if pull.shipped {
                        PullFlagEditor(pull: pull, redacted: state.redacted) { value in
                            state.changePull(.saveFlags, account: group.account, batch: group.batch, key: pull.id, value: value)
                        }
                        .id(pull.flags)
                    }
                }
                ForEach(pull.mentions, id: \.self) { issue in
                    HStack {
                        if let url = pull.url { Link(title, destination: url) }
                        Text("May belong to \(Redactor.text(issue, state.redacted))")
                        Button("Confirm link") { change(.confirmPull, pull, issue) }
                    }
                }
            }
        }
        .buttonStyle(.bordered)
    }

    private func change(_ action: RolloutPullAction, _ pull: RolloutPull, _ issue: String = "") {
        state.changePull(action, account: group.account, batch: group.batch, key: pull.id, issue: issue)
    }
}

private struct PullFlagEditor: View {
    let pull: RolloutPull
    let redacted: Bool
    let save: (String) -> Bool
    @State private var draft: String?
    @State private var invalid = false

    var body: some View {
        let names = pull.flags?.joined(separator: ", ") ?? ""
        VStack(alignment: .leading) {
            if pull.flags == nil { Text("Flags not reported") }
            if pull.flags == [] { Text("No flags needed") }
            if !redacted {
                HStack {
                    TextField("Flags, comma separated", text: Binding(get: { draft ?? names }, set: { draft = $0 }))
                    Button("Save flags") { invalid = !save(draft ?? names) }
                }
                Text("Save blank for no flags.").font(.caption)
                if invalid { Text("Check the flag names and batch.").foregroundStyle(.red) }
            }
        }
    }
}

extension WebPages {
    static func pullControls(_ group: BatchPulls, redacted: Bool) -> String {
        func form(_ action: RolloutPullAction, _ label: String, key: String = "", issue: String = "", input: String = "") -> String {
            """
            <form method="post" action="/menu">
            <input type="hidden" name="batchAccount" value="\(escape(group.account))">
            <input type="hidden" name="batchID" value="\(group.batch)">
            <input type="hidden" name="cmd" value="\(action.rawValue)">
            <input type="hidden" name="key" value="\(escape(key))">
            <input type="hidden" name="issue" value="\(escape(issue))">
            \(input)<button type="submit">\(label)</button></form>
            """
        }
        let add = form(.addPull, "Add PR", input: #"<input type="url" name="pullURL" placeholder="GitHub PR URL" aria-label="GitHub PR URL" required>"#)
        var rows = ""
        var mentions = ""
        for pull in group.pulls {
            let link = "<a href=\"\(escape(pull.url?.absoluteString ?? ""))\">\(escape(Redactor.text(pull.id, redacted)))</a>"
            for issue in pull.mentions {
                mentions += "<p>\(link) may belong to \(escape(Redactor.text(issue, redacted)))</p>"
                mentions += form(.confirmPull, "Confirm link", key: pull.id, issue: issue)
            }
            guard pull.included else { continue }
            rows += "<p>\(link) "
            if pull.shipped {
                rows += "Merged</p>"
                if pull.flags == nil { rows += "<p>Flags not reported</p>" }
                if pull.flags == [] { rows += "<p>No flags needed</p>" }
                if !redacted {
                    let flags = escape(pull.flags?.joined(separator: ", ") ?? "")
                    rows += form(.saveFlags, "Save flags", key: pull.id, input: """
                    <label>Flags (comma separated, blank for none)
                    <input name="pullFlags" value="\(flags)"></label>
                    """)
                }
            } else {
                rows += "\(escape(pull.status ?? "Checking merge…"))</p>"
                if pull.status != nil { rows += form(.retryPull, "Retry", key: pull.id) }
            }
            if pull.direct { rows += form(.removePull, "Remove PR", key: pull.id) }
        }
        return "<section style=\"overflow-wrap:anywhere\"><h2>Pull requests</h2>\(add)\(rows)\(mentions)</section>"
    }
}
