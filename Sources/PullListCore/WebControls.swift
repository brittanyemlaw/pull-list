import Foundation

extension WebPages {
    static func signIn(_ progress: SignInProgress?) -> String {
        var message = ""
        var waiting = false
        switch progress {
        case .starting:
            waiting = true
            message = "<p>Getting your sign-in code…</p>"
        case .waiting(let code, let url):
            waiting = true
            message = "<p>Enter this code on <a href=\"\(escape(url))\" target=\"_blank\" rel=\"noreferrer\">GitHub</a>. It’s on your clipboard.</p><strong>\(escape(code))</strong>"
        case .failed(let error): message = "<p class=\"error\">\(escape(error))</p>"
        case nil: break
        }
        return """
        <!doctype html><html><head><meta charset="utf-8"><title>Pull List</title>\(style)</head>
        <body class="welcome"><main class="signin" \(waiting ? "data-waiting" : "")>
        <img width="64" alt="" src="/logo.svg"><h1>Pull List</h1>
        <p>See your pull requests, assigned issues, and what needs your attention next.</p>
        \(message)
        <form method="post" action="/desktop/sign-in">
        <button class="primary" name="action" value="\(waiting ? "cancel" : "device")">\(waiting ? "Cancel sign-in" : "Sign in with GitHub")</button></form>
        <details><summary>Use a personal access token</summary>
        <p><a href="\(escape(Auth.tokenURL.absoluteString))" target="_blank" rel="noreferrer">Create a token</a> with repo and read:org access.</p>
        <form method="post" action="/desktop/sign-in"><input name="token" type="password" autocomplete="off" aria-label="GitHub token" required>
        <button name="action" value="token">Sign in</button></form></details>
        <a href="/desktop/settings">Settings</a></main><script src="/app.js"></script></body></html>
        """
    }

    @MainActor
    static func toolbar(_ state: AppState, desktop: Bool) -> String {
        let options = SortMode.allCases.map { mode in
            "<option value=\"\(mode.rawValue)\"\(mode == state.sortMode ? " selected" : "")>\(mode.label)</option>"
        }.joined()
        let freshness = state.lastRefreshed.map { (state.isShowingCache ? "Cached " : "Updated ") + AppState.shortAge($0) + " ago" }
        let settings = desktop ? "<a class=\"settings\" href=\"/desktop/settings\">Settings</a>" : ""
        return """
        <select id="sort" aria-label="Sort by">\(options)</select>
        <input type="search" id="find" aria-label="Find work" placeholder="Search title or number">
        <span class="freshness">\(state.isLoading ? "Refreshing…" : freshness ?? "")</span>
        <button id="refresh" \(state.isLoading ? "disabled" : "") title="Refresh">Refresh</button>\(settings)
        """
    }

    static func emoji(_ recent: [String], search: String) -> [[String]] {
        if !search.isEmpty { return [["Matches"] + EmojiCatalog.search(search).map(\.character)] }
        return [["Recent"] + recent] + EmojiCatalog.groups.map { [$0.id] + $0.emoji.map(\.character) }
    }
}
