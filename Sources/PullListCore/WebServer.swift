import Foundation

enum WebServer {
    static let enabledKey = "webServerEnabled"
    static let portKey = "webServerPort"

    static func log(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}

struct WebRow: Sendable {
    struct Lane: Sendable {
        let label: String
        let link: String?
        let state: LaneState
        let tint: String?
        let symbol: String
    }
    let key: String
    let repo: String
    let number: Int
    let title: String
    let url: String
    let emoji: String
    let isIssue: Bool
    let priority: String
    let pill: PillDisplay?
    let needsYou: Bool
    let lanes: [Lane]
    var working = false
    var elsewhere = false
    var redacted = false
    var badge = ""
    var reason: String?
    var metadata: [String] = []
}

enum WebPages {
    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    static let style = """
    <link rel="stylesheet" href="/app.css">
    <style>
    :root { color-scheme: light dark; --accent: #8250df; --line: rgba(128,128,128,.22); }
    * { box-sizing: border-box; }
    html { -webkit-text-size-adjust: 100%; }
    body { font: 16px/1.35 -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; margin: 0; padding: 0 env(safe-area-inset-right) env(safe-area-inset-bottom) env(safe-area-inset-left); }
    header { position: sticky; top: 0; z-index: 1; display: flex; justify-content: flex-start; align-items: center; gap: 12px; min-height: calc(52px + env(safe-area-inset-top)); padding: env(safe-area-inset-top) 14px 0; background: Canvas; border-bottom: 1px solid var(--line); }
    h1 { display: flex; align-items: center; margin: 0; font-size: 17px; font-weight: 600; white-space: nowrap; }
    h1 .logo { width: 20px; height: 20px; margin-right: 7px; }
    header form { margin: 0; }
    header span.auto { display: inline-flex; align-items: center; min-height: 36px; padding: 6px 14px; border-radius: 999px; border: 1px solid var(--line); font-size: 14px; font-weight: 600; opacity: .6; }
    .item p.note { font-size: 14px; opacity: .7; font-style: italic; }
    header .pool { display: inline-flex; align-items: center; gap: 4px; font-size: 13px; opacity: .7; white-space: nowrap; }
    header .pool.full { color: #e0823d; opacity: 1; }
    header .pool .icon { width: 13px; height: 13px; fill: currentColor; }
    html, body { overscroll-behavior-y: none; }
    #ptr { height: 0; overflow: hidden; display: flex; align-items: flex-end; justify-content: center; font-size: 13px; opacity: .7; transition: height .15s; }
    button.auto { min-height: 36px; border-radius: 999px; padding: 6px 14px; background: transparent; color: inherit; font-size: 14px; font-weight: 600; }
    button.auto.on { background: #e0823d; border-color: #e0823d; color: white; }
    header button { min-height: 36px; }
    main { container-type: inline-size; padding: 0 0 24px; }
    ul { list-style: none; padding: 0; margin: 0; }
    li { display: grid; grid-template-columns: 34px minmax(0, 1fr) 36px; grid-template-areas: "emoji main more" ". pill pill"; column-gap: 10px; row-gap: 6px; padding: 10px 14px 10px 11px; border-bottom: 1px solid var(--line); border-left: 3px solid transparent; break-inside: avoid; }
    li.you { border-left-color: var(--accent); background: rgba(130,80,223,.07); }
    li.dim { opacity: .55; }
    .board > li { padding-left: calc(11px + min(var(--depth), 4) * 12px); }
    .board > li[hidden] { display: none; }
    .board .disclosure { display: flex; align-items: center; justify-content: center; gap: 3px; width: 38px; min-height: 38px; padding: 0; margin: 0 -2px; font-size: 13px; color: inherit; background: transparent; border: 0; }
    .disclosure::before { content: "›"; font-size: 20px; transform: rotate(90deg); }
    .disclosure[aria-expanded=false]::before { transform: none; }
    .board > li.group-heading:not([hidden]) { display: flex; align-items: center; padding-block: 2px; font-size: 13px; font-weight: 500; opacity: .7; break-after: avoid; }
    .emoji { grid-area: emoji; font-size: 24px; line-height: 30px; text-align: center; }
    .main { grid-area: main; min-width: 0; }
    .title { display: -webkit-box; -webkit-line-clamp: 2; -webkit-box-orient: vertical; overflow: hidden; color: inherit; text-decoration: none; padding: 2px 0; }
    .title.high { font-weight: 700; }
    .meta { font-size: 13px; opacity: .7; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
    .num { font: 600 13px ui-monospace, monospace; opacity: .7; margin-right: 6px; }
    .pillcell { grid-area: pill; min-width: 0; display: flex; flex-wrap: wrap; gap: 6px; }
    .pill { display: inline-flex; align-items: center; gap: 5px; max-width: 100%; overflow: hidden; font-size: 13px; font-weight: 500; padding: 4px 10px; border-radius: 999px; white-space: nowrap; color: var(--c); background: color-mix(in srgb, var(--c) 13%, transparent); border: 1px solid color-mix(in srgb, var(--c) 25%, transparent); }
    form.act { display: inline; margin: 0; }
    button.pill, a.pill { font: inherit; font-size: 13px; font-weight: 500; cursor: pointer; text-decoration: none; min-height: 32px; -webkit-tap-highlight-color: transparent; }
    button.pill:active, a.pill:active { filter: brightness(.85); }
    .pill.dashed { border-style: dashed; border-color: color-mix(in srgb, var(--c) 45%, transparent); }
    .pill.companion { opacity: .85; background: color-mix(in srgb, var(--c) 9%, transparent); }
    .pill .text { min-width: 0; overflow: hidden; text-overflow: ellipsis; }
    .pill .icon { flex: none; width: 13px; height: 13px; fill: currentColor; }
    .pill .trail { display: inline-flex; opacity: .8; }
    .pill .trail .icon { width: 12px; height: 12px; }
    .pill .spin { flex: none; width: 11px; height: 11px; border-radius: 50%; border: 2px solid color-mix(in srgb, var(--c) 30%, transparent); border-top-color: var(--c); animation: spin .9s linear infinite; }
    @keyframes spin { to { transform: rotate(360deg); } }
    .t-red { --c: #e5534b; } .t-orange { --c: #e0823d; } .t-yellow { --c: #c69026; } .t-green { --c: #3fb950; }
    .t-mint { --c: #2fbf9a; } .t-cyan { --c: #39c5cf; } .t-teal { --c: #20a7a0; } .t-blue { --c: #4493f8; }
    .t-indigo { --c: #6e6ee8; } .t-purple { --c: #a371f7; } .t-gray { --c: #8b949e; }
    @container (min-width: 560px) {
      li { grid-template-columns: 34px minmax(0, 1fr) auto 36px; grid-template-areas: "emoji main pill more"; align-items: center; }
      .title { -webkit-line-clamp: 1; }
      .pillcell { justify-self: end; justify-content: flex-end; max-width: 360px; }
    }
    @media (horizontal-viewport-segments: 2) {
      main { container-type: normal; }
      ul { columns: 2; column-gap: calc(env(viewport-segment-left 1 0) - env(viewport-segment-right 0 0)); }
      li { grid-template-columns: 34px minmax(0, 1fr) 36px; grid-template-areas: "emoji main more" ". pill pill"; }
    }
    a.more { grid-area: more; align-self: start; display: flex; align-items: center; justify-content: center; width: 36px; height: 32px; border-radius: 8px; color: inherit; opacity: .6; text-decoration: none; font-size: 20px; line-height: 1; -webkit-tap-highlight-color: transparent; }
    a.more:active { background: var(--line); }
    @container (min-width: 560px) { a.more { align-self: center; } }
    .item { padding: 6px 16px 24px; }
    .item .top { display: flex; align-items: center; gap: 10px; padding: 8px 0; }
    .item .top h2 { flex: 1; min-width: 0; margin: 0; font-size: 17px; overflow-wrap: anywhere; }
    .item, .item * { min-width: 0; overflow-wrap: anywhere; }
    .layer { position: fixed; inset: 0; z-index: 10; overflow-y: auto; overscroll-behavior: contain; background: Canvas; box-shadow: -8px 0 24px rgba(0,0,0,.18); padding: 0 env(safe-area-inset-right) env(safe-area-inset-bottom) env(safe-area-inset-left); }
    @media (horizontal-viewport-segments: 2) { .layer { left: 50%; left: env(viewport-segment-left 1 0); padding-left: 0; } }
    header a.back { color: inherit; text-decoration: none; font-size: 17px; font-weight: 600; }
    header a.more { margin-left: auto; }
    .item h3 { font-size: 13px; text-transform: uppercase; letter-spacing: .04em; opacity: .6; margin: 18px 0 8px; }
    .item .pillcell { display: flex; flex-wrap: wrap; gap: 6px; margin: 4px 0 6px; }
    .item ul.menu { border: 1px solid var(--line); border-radius: 12px; overflow: hidden; }
    .item ul.menu li { display: block; padding: 0; border-bottom: 1px solid var(--line); border-left: 0; }
    .item ul.menu li:last-child { border-bottom: 0; }
    .item ul.menu form { margin: 0; }
    .item ul.menu button, .item ul.menu a { display: flex; width: 100%; justify-content: space-between; align-items: center; min-height: 46px; padding: 10px 14px; border: 0; border-radius: 0; background: transparent; color: inherit; text-align: left; text-decoration: none; font-size: 16px; }
    .item ul.menu button:active, .item ul.menu a:active { background: var(--line); }
    .item .prio { display: grid; grid-template-columns: repeat(4, 1fr); gap: 6px; }
    .item .prio form { margin: 0; }
    .item .prio button { width: 100%; padding: 10px 2px; background: transparent; color: inherit; font-size: 15px; overflow-wrap: normal; white-space: nowrap; }
    .item .prio button.on { background: var(--accent); border-color: var(--accent); color: white; }
    .item form.text { display: grid; gap: 8px; margin: 0; }
    .item textarea { font: inherit; font-size: 16px; min-height: 96px; padding: 10px; border-radius: 10px; border: 1px solid var(--line); background: transparent; color: inherit; }
    .item form.text button { justify-self: end; background: var(--accent); border-color: var(--accent); color: white; font-weight: 600; }
    .item .finding { padding: 10px 0; border-bottom: 1px solid var(--line); }
    .item .finding b { display: block; }
    .item .finding .tag { font-size: 12px; opacity: .7; text-transform: uppercase; letter-spacing: .03em; }
    .item .finding p, .item .detail { padding: 0; margin: 4px 0 0; font-size: 15px; white-space: pre-wrap; }
    .item ol { padding-left: 22px; margin: 6px 0; }
    .item form.panel { display: grid; gap: 10px; margin: 0; }
    .item .finding.open { border-left: 3px solid var(--accent); padding-left: 10px; }
    .item .finding textarea { width: 100%; min-height: 44px; margin-top: 8px; }
    .item form.panel > textarea { width: 100%; }
    .item .tag.ok { color: #3fb950; opacity: 1; display: inline-block; margin-top: 6px; }
    .item .answer { opacity: .8; border-left: 2px solid var(--line); padding-left: 8px; }
    .item .choices { display: flex; flex-wrap: wrap; gap: 6px; margin-top: 8px; }
    .item label.choice { display: inline-flex; align-items: center; min-height: 34px; padding: 4px 12px; border-radius: 999px; border: 1px solid var(--line); font-size: 14px; font-weight: 600; cursor: pointer; }
    .item label.choice input { position: absolute; opacity: 0; pointer-events: none; }
    .item label.choice:has(input:checked) { background: var(--accent); border-color: var(--accent); color: white; }
    .item .buttons { display: flex; flex-wrap: wrap; gap: 8px; margin-top: 4px; }
    .item .buttons button { background: transparent; color: inherit; font-size: 15px; }
    .item .buttons button.primary { background: var(--accent); border-color: var(--accent); color: white; font-weight: 600; }
    .item .buttons button:disabled { opacity: .4; }
    .item pre.log { white-space: pre-wrap; font-size: 13px; opacity: .8; }
    .item ul.sources { padding-left: 18px; }
    .item ul.sources li { display: list-item; padding: 2px 0; border: 0; font-size: 14px; }
    .item .chat { display: grid; gap: 8px; margin-bottom: 10px; }
    .item .msg { max-width: 85%; padding: 9px 12px; border-radius: 14px; white-space: pre-wrap; font-size: 15px; background: color-mix(in srgb, CanvasText 8%, transparent); justify-self: start; }
    .item .msg.me { justify-self: end; background: color-mix(in srgb, var(--accent) 18%, transparent); }
    .item .msg.error { color: #e5534b; }
    .item .msg .spin { display: inline-block; width: 11px; height: 11px; border-radius: 50%; border: 2px solid var(--line); border-top-color: currentColor; animation: spin .9s linear infinite; vertical-align: -1px; }
    .item ol li { display: list-item; padding: 3px 0; border: 0; font-size: 15px; }
    form.pair { display: grid; gap: 14px; padding: 0 14px; max-width: 420px; }
    form.pair label { display: grid; gap: 6px; }
    input, button { font: inherit; padding: 10px 12px; border-radius: 8px; border: 1px solid var(--line); }
    input[name=code] { font: 600 24px ui-monospace, monospace; letter-spacing: 4px; }
    p { padding: 0 14px; }
    .error { color: #cf222e; }
    .notice { margin: 0; padding: 10px 14px; background: rgba(210,153,34,.15); border-bottom: 1px solid var(--line); font-size: 14px; }
    </style>
    """

    static func message(_ text: String) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover"><link rel="icon" type="image/svg+xml" href="/logo.svg">\(WebLogo.touchIconLink)<title>Pull List</title>\(style)</head><body>
        <header><h1><img class="logo" src="/logo.svg" alt="">Pull List</h1></header><p>\(escape(text))</p><p><a href="/">Back to the list</a></p></body></html>
        """
    }

    static func pair(error: String?) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover"><meta name="apple-mobile-web-app-capable" content="yes"><meta name="apple-mobile-web-app-status-bar-style" content="black-translucent"><meta name="apple-mobile-web-app-title" content="Pull List"><meta name="theme-color" content="Canvas"><link rel="icon" type="image/svg+xml" href="/logo.svg">\(WebLogo.touchIconLink)<title>Pair · Pull List</title>\(style)</head><body>
        <header><h1><img class="logo" src="/logo.svg" alt="">Pair with Pull List</h1></header>
        <p>In Pull List on the desktop, open Settings › Web and click Pair a Device, then enter the code here.</p>
        \(error.map { "<p class=\"error\">\(escape($0))</p>" } ?? "")
        <form class="pair" method="post" action="/pair">
        <label>Code <input name="code" inputmode="numeric" autocomplete="one-time-code" maxlength="6" required autofocus></label>
        <label>Device name <input name="name" maxlength="60" placeholder="Living room iPad"></label>
        <button type="submit">Pair</button>
        </form></body></html>
        """
    }

    static func anchor(_ key: String) -> String {
        key.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? String($0) : "-" }.joined()
    }

    static func pillCell(_ pill: PillDisplay, key: String, url: String) -> String {
        ([pill] + pill.extras).map { pillHTML($0, key: key, url: url) }.joined()
            + (pill.companion.map { pillHTML($0, key: key, url: url).replacingOccurrences(of: "class=\"pill ", with: "class=\"pill companion ") } ?? "")
    }

    static func externalLink(_ link: String, _ title: String) -> String {
        guard let url = URL(string: link), ["http", "https"].contains(url.scheme) else { return "" }
        return "<a href=\"\(escape(link))\" target=\"_blank\" rel=\"noopener noreferrer\">\(escape(title)) ↗</a> "
    }

    static func pillHTML(_ pill: PillDisplay, key: String, url: String) -> String {
        let icon = pill.symbol == PillDisplay.progress ? "<span class=\"spin\" aria-hidden=\"true\"></span>" : Octicons.svg(for: pill.symbol)
        let trail = pill.trailing.map { "<span class=\"trail\">\(Octicons.svg(for: $0))</span>" } ?? ""
        let label = "\(icon)<span class=\"text\">\(escape(pill.text))</span>\(trail)"
        let classes = "pill t-\(pill.tint.rawValue)\(pill.dashed ? " dashed" : "")"
        if let action = pill.perform {
            return "<form class=\"act\" method=\"post\" action=\"/act\"><input type=\"hidden\" name=\"key\" value=\"\(escape(key))\"><input type=\"hidden\" name=\"action\" value=\"\(action.rawValue)\"><button type=\"submit\" class=\"\(classes)\">\(label)</button></form>"
        }
        if let link = pill.link, let target = URL(string: link), ["http", "https"].contains(target.scheme) {
            return "<a class=\"\(classes)\" href=\"\(escape(link))\" target=\"_blank\" rel=\"noopener noreferrer\">\(label)</a>"
        }
        if pill.opensPR, pill.opens != .chat {
            return "<a class=\"\(classes)\" href=\"\(escape(url))\" target=\"_blank\" rel=\"noopener noreferrer\">\(label)</a>"
        }
        if let opens = pill.opens {
            return "<a class=\"\(classes)\" href=\"/item?key=\(query(key))&amp;pane=\(opens.rawValue)\">\(label)</a>"
        }
        return "<span class=\"\(classes)\">\(label)</span>"
    }

    static func query(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
    }

    private static func menuForm(_ key: String, _ command: String, _ label: String, trailing: String = "") -> String {
        "<form class=\"act\" method=\"post\" action=\"/menu\"><input type=\"hidden\" name=\"key\" value=\"\(escape(key))\"><input type=\"hidden\" name=\"cmd\" value=\"\(escape(command))\"><button type=\"submit\">\(escape(label))<span>\(trailing)</span></button></form>"
    }

    static func actions(_ item: WebItem) -> String {
        let row = item.row
        let key = row.key
        var menu: [String] = []
        var forms: [String] = []
        if let run = item.run {
            if let link = run.taskURL { menu.append("<li>\(externalLink(link, "Open agent task"))</li>") }
            if let link = run.buildTaskURL { menu.append("<li>\(externalLink(link, "Open build task"))</li>") }
            if item.desktop, run.buildStartedAt != nil, run.buildError == nil {
                menu.append("<li><form class=\"act\" method=\"post\" action=\"/desktop/cancel-build\"><input type=\"hidden\" name=\"key\" value=\"\(escape(key))\"><button>Cancel Build…</button></form></li>")
            }
        }
        for entry in item.menu {
            switch entry.opens {
            case .agent? where item.run != nil, .test? where item.test != nil:
                menu.append("<li><a href=\"/item?key=\(query(key))&amp;pane=\(entry.opens?.rawValue ?? "agent")\">\(escape(entry.title.replacingOccurrences(of: "…", with: "")))<span>›</span></a></li>")
            case .chat?:
                if item.chat.map({ !$0.messages.isEmpty }) == true {
                    menu.append("<li><a href=\"/item?key=\(query(key))&amp;pane=chat\">Ask Copilot conversation<span>›</span></a></li>")
                }
                forms.append("<h3>Ask Copilot</h3>" + (item.chatText
                    ? "<form class=\"act text\" method=\"post\" action=\"/panel\"><input type=\"hidden\" name=\"key\" value=\"\(escape(key))\"><textarea name=\"text\" placeholder=\"Ask anything about this \(item.row.isIssue ? "issue" : "pull request")\" required></textarea><button type=\"submit\" name=\"cmd\" value=\"send\"\(item.chat?.isRunning == true ? " disabled" : "")>Send</button></form>"
                    : desktopNote))
            case .notes? where !item.notesEditable:
                forms.append("<h3>Autofix notes</h3>" + (item.notes.isEmpty ? "<p class=\"detail\">None.</p>" : "<p class=\"detail\">\(escape(item.notes))</p>") + desktopNote)
            case .askAutofix? where !item.askAutofix:
                forms.append("<h3>Ask Autofix</h3>" + desktopNote)
            case .notes?:
                forms.append("<h3>Autofix notes</h3><form class=\"act text\" method=\"post\" action=\"/menu\"><input type=\"hidden\" name=\"key\" value=\"\(escape(key))\"><input type=\"hidden\" name=\"cmd\" value=\"notes\"><textarea name=\"text\" placeholder=\"Standing guidance added to every autofix run on this pull request\">\(escape(item.notes))</textarea><button type=\"submit\">Save Notes</button></form>")
            case .askAutofix?:
                forms.append("<h3>Ask Autofix</h3><form class=\"act text\" method=\"post\" action=\"/menu\"><input type=\"hidden\" name=\"key\" value=\"\(escape(key))\"><input type=\"hidden\" name=\"cmd\" value=\"askAutofix\"><textarea name=\"text\" placeholder=\"What should autofix change?\" required></textarea><button type=\"submit\">Start</button></form>")
            case nil:
                let mark = entry.checked.map { $0 ? "✓ on" : "off" } ?? ""
                menu.append("<li>\(menuForm(key, entry.command.rawValue, entry.title, trailing: mark))</li>")
            default:
                break
            }
        }
        let priorities = Priority.allCases.map { priority in
            "<form class=\"act\" method=\"post\" action=\"/menu\"><input type=\"hidden\" name=\"key\" value=\"\(escape(key))\"><input type=\"hidden\" name=\"cmd\" value=\"priority:\(priority.rawValue)\"><button type=\"submit\"\(row.priority == priority.rawValue ? " class=\"on\" aria-pressed=\"true\"" : "")>\(escape(priority.label))</button></form>"
        }.joined()
        return """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover"><meta name="apple-mobile-web-app-status-bar-style" content="black-translucent"><meta name="theme-color" content="Canvas"><link rel="icon" type="image/svg+xml" href="/logo.svg">\(WebLogo.touchIconLink)<title>#\(row.number) · Pull List</title>\(style)</head><body>
        <header><a class="back" href="/">‹ Pull List</a></header>
        <main class="item page"><div class="top"><span class="emoji">\(escape(row.emoji))</span><h2>#\(row.number) \(escape(row.title))</h2></div>
        <div class="meta">\(escape(row.repo))</div>
        <div class="pillcell">\(row.pill.map { pillCell($0, key: key, url: row.url) } ?? "")</div>
        <h3>Priority</h3><div class="prio">\(priorities)</div>
        <h3>Actions</h3><ul class="menu"><li><a href="\(escape(row.url))" target="_blank" rel="noopener noreferrer">Open on GitHub<span>↗</span></a></li><li><button data-copy="\(escape(row.url))">Copy URL</button></li>\(menu.joined())</ul>
        \(forms.joined())</main><script src="/app.js"></script></body></html>
        """
    }

    private static func autoControl(auto: Bool, onAllowed: Bool) -> String {
        guard auto || onAllowed else {
            return "<span class=\"auto\" title=\"\(escape(AppState.autoOnRefusal))\">⚡ Auto off</span>"
        }
        let next = auto ? "0" : "1"
        let state = auto ? "on" : "off"
        let classes = auto ? "auto on" : "auto"
        return "<form method=\"post\" action=\"/auto\"><input type=\"hidden\" name=\"on\" value=\"\(next)\"><button type=\"submit\" class=\"\(classes)\" aria-pressed=\"\(auto)\">⚡ Auto \(state)</button></form>"
    }

    private static func poolHTML(_ pool: (inUse: Int, total: Int, queued: Int)?) -> String {
        guard let pool else { return "" }
        let queued = pool.queued > 0 ? " · \(pool.queued) queued" : ""
        let label = "\(pool.inUse) of \(pool.total) codespaces in use, \(pool.queued) tests queued"
        return "<span class=\"pool\(pool.inUse == pool.total ? " full" : "")\" aria-label=\"\(label)\">\(Octicons.svg(for: "shippingbox"))\(pool.inUse)/\(pool.total)\(queued)</span>"
    }

    static func list(_ rows: [BoardEntry<WebRow>], auto: Bool = false, autoOnAllowed: Bool = true, pool: (inUse: Int, total: Int, queued: Int)? = nil, notice: String? = nil, toolbar: String = "") -> String {
        let items = rows.map { entry -> String in
            let depth = "data-depth=\"\(entry.depth)\" style=\"--depth:\(entry.depth)\""
            let row: WebRow
            let childCount: Int
            switch entry.content {
            case .heading(let title):
                return """
                <li class="group-heading" \(depth)><button type="button" class="disclosure" data-group="collapsed:\(escape(entry.id))" aria-expanded="true" aria-label="\(escape(title))"></button>\
                <span role="heading" aria-level="\(entry.depth + 2)">\(escape(title))</span></li>
                """
            case .item(let item, let count):
                row = item
                childCount = count
            }
            let classes = [row.needsYou ? "you" : nil, row.priority == "low" || row.priority == "blocked" || row.elsewhere ? "dim" : nil].compactMap { $0 }.joined(separator: " ")
            let lanes = row.lanes.map { lane -> String in
                let tint = lane.state == .passing ? PillDisplay.Tint(rawValue: lane.tint ?? "") ?? .green : lane.state == .pending ? .yellow : .red
                let label = "<span class=\"pill t-\(tint.rawValue)\(lane.state == .failing && lane.link != nil ? " dashed" : "")\">\(Octicons.svg(for: lane.symbol))\(escape(lane.label))</span>"
                guard let link = lane.link, let url = URL(string: link), ["http", "https"].contains(url.scheme) else { return label }
                return "<a href=\"\(escape(link))\" target=\"_blank\" rel=\"noopener noreferrer\">\(label)</a>"
            }.joined()
            let number = Redactor.number(row.number, row.redacted)
            let badge = row.badge.isEmpty ? "" : "<span class=\"badge\">\(escape(row.badge))</span>"
            var metadata = [Redactor.text(row.repo, row.redacted)] + (row.isIssue ? ["issue"] : []) + row.metadata
            if childCount > 0 { metadata.append("\(childCount) linked") }
            if row.priority != "normal" { metadata.append(row.priority) }
            let disclosure = childCount == 0 ? "" : """
            <button type="button" class="disclosure" data-group="collapsed:\(escape(row.key))" aria-expanded="true" aria-label="\(childCount) items under \(number)"></button>
            """
            return """
            <li id="\(anchor(row.key))" class="\(classes)" \(depth) data-key="\(escape(row.key))" draggable="true"><div class="emoji"><button class="pick" aria-label="Choose emoji">\(row.emoji.isEmpty ? "＋" : escape(row.emoji))</button>\(disclosure)</div><div class="main">\
            <a class="title\(row.priority == "high" ? " high" : "")" href="\(escape(row.url))" target="_blank" rel="noopener noreferrer"><span class="num">\(number)</span>\(badge)<span class="subject">\(escape(Redactor.title(row.title, row.redacted)))</span></a>\
            <div class="meta">\(escape(metadata.joined(separator: " · ")))</div></div>\
            <div class="pillcell" title="\(escape(row.reason ?? ""))">\(row.pill.map { pillCell($0, key: row.key, url: row.url) } ?? "")\(lanes)<button class="work" aria-label="Working on this until the next push" aria-pressed="\(row.working)" title="Working on this until the next push">\(Octicons.svg(for: "hammer"))</button></div>\
            <a class="more" href="/actions?key=\(query(row.key))" aria-label="More for \(number)">⋯</a></li>
            """
        }.joined(separator: "\n")
        return """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover"><meta name="apple-mobile-web-app-capable" content="yes"><meta name="apple-mobile-web-app-status-bar-style" content="black-translucent"><meta name="apple-mobile-web-app-title" content="Pull List"><meta name="theme-color" content="Canvas"><noscript><meta http-equiv="refresh" content="60"></noscript><link rel="icon" type="image/svg+xml" href="/logo.svg">\(WebLogo.touchIconLink)<title>Pull List</title>\(style)</head><body>
        <header class="tools"><h1><img class="logo" src="/logo.svg" alt="">Pull List</h1>\(toolbar)\(poolHTML(pool))\(autoControl(auto: auto, onAllowed: autoOnAllowed))</header>
        <div id="ptr" aria-live="polite"></div>
        \(notice.map { "<p class=\"notice\">\(escape($0))</p>" } ?? "")<main><ul class="board">\(items)</ul><p id="empty" \(items.isEmpty ? "" : "hidden")>\(items.isEmpty ? "No open work on your board." : "No matching items.")</p></main><script src="/app.js"></script></body></html>
        """
    }
}
