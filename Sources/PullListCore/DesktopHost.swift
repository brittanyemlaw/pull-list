import Foundation

public enum Storage {
    public static let directory: URL = {
        if let path = ProcessInfo.processInfo.environment["PULL_LIST_DATA"] {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.temporaryDirectory.appendingPathComponent("PullList-\(UUID())")
    }()

    // Foundation documents UserDefaults as thread-safe, but it isn't Sendable.
    nonisolated(unsafe) static let defaults = UserDefaults(suiteName:
        ProcessInfo.processInfo.environment["PULL_LIST_SUITE"] ?? "PullList.tests.\(UUID())")!
}

struct PageRequest: Decodable, Sendable {
    let id: Int
    let desktop: Bool
    let method: String
    let path: String
    let fields: [String: String]
}

struct PageResponse: Encodable {
    var status = 200
    var type = "text/html"
    var body = ""
    var location: String?

    static func json<T: Encodable>(_ value: T) throws -> Self {
        Self(type: "application/json", body: String(decoding: try JSONEncoder().encode(value), as: UTF8.self))
    }

    static func redirect(_ path: String?) -> Self {
        Self(status: 303, location: path ?? "/?stale=1")
    }
}

@MainActor
public enum DesktopHost {
    nonisolated private static let outputLock = NSLock()

    nonisolated static func send(_ message: [String: String]) throws {
        try write(message)
    }

    nonisolated private static func write<T: Encodable>(_ message: T) throws {
        var data = try JSONEncoder().encode(message)
        data.append(10)
        try outputLock.withLock { try FileHandle.standardOutput.write(contentsOf: data) }
    }

    nonisolated static func notify(_ event: String, _ value: String) {
        do { try send(["event": event, "value": value]) }
        catch { WebServer.log("Desktop connection failed: \(error.localizedDescription)") }
    }

    @discardableResult
    static func open(_ url: URL) -> Bool {
        guard ["https", "http", "ghapp"].contains(url.scheme) else { return false }
        notify("open", url.absoluteString)
        return true
    }

    public static func run(plugins: [any PullListPlugin] = []) async {
        struct Startup: Decodable {
            let token: String?
            let preview: Bool
        }
        guard let first = readLine(), let startup = try? JSONDecoder().decode(Startup.self, from: Data(first.utf8)) else {
            WebServer.log("Start Pull List from Electron.")
            return
        }
        Auth.restore(startup.token)
        let state = AppState.shared
        if startup.preview { state.autoMode = false }
        state.install(plugins)
        let refresh = Task { await state.autoRefresh() }
        await Task.detached {
            while let line = readLine() {
                do {
                    let request = try JSONDecoder().decode(PageRequest.self, from: Data(line.utf8))
                    Task { @MainActor in await answer(request) }
                } catch {
                    WebServer.log("Invalid desktop message: \(error.localizedDescription)")
                }
            }
        }.value
        refresh.cancel()
        CLIRunner.stopLocalRuns()
        Storage.defaults.synchronize()
    }

    private static func answer(_ request: PageRequest) async {
        struct Reply: Encodable {
            let id: Int
            let response: PageResponse
        }
        let response: PageResponse
        do {
            response = try await route(request, state: .shared)
            if request.method == "POST" { Storage.defaults.synchronize() }
        } catch {
            response = PageResponse(status: 400, type: "text/plain", body: error.localizedDescription)
        }
        do { try write(Reply(id: request.id, response: response)) }
        catch { WebServer.log("Couldn't send page: \(error.localizedDescription)") }
    }

    static func route(_ request: PageRequest, state: AppState) async throws -> PageResponse {
        let f = request.fields
        let key = f["key"] ?? ""
        let desktop = request.desktop
        switch (request.method, request.path) {
        case ("GET", "/logo.svg"): return PageResponse(type: "image/svg+xml", body: WebLogo.svg())
        case ("GET", "/pair"): return PageResponse(body: WebPages.pair(error: f["error"] == nil ? nil : "Invalid or expired code. Pair again from Settings."))
        default: break
        }
        if desktop, request.path.hasPrefix("/desktop/") {
            return try await state.desktopPage(request)
        }
        guard state.signedIn else {
            if request.method == "GET", request.path == "/" {
                return PageResponse(body: desktop ? WebPages.signIn(state.signIn) : WebPages.message("Sign in on the desktop first."))
            }
            return PageResponse(status: 403, type: "text/plain", body: "Sign in on the desktop first.")
        }
        switch (request.method, request.path) {
        case ("GET", "/"):
            let notice: String? = f["refused"] == "auto" ? AppState.autoOnRefusal : f["refused"] != nil ? AppState.desktopTextRefusal
                : f["stale"] != nil ? "That item changed. Nothing was done."
                : state.errorMessage.map { state.redacted ? "Sync failed." : $0 }
            return PageResponse(body: WebPages.list(state.webRows(desktop: desktop), auto: state.autoMode,
                autoOnAllowed: desktop || state.webCanTurnAutoOn, pool: state.codespaceUsage, notice: notice,
                toolbar: WebPages.toolbar(state, desktop: desktop)))
        case ("GET", "/actions"), ("GET", "/item"):
            let pane = f["pane"].flatMap(DetailSheet.init(rawValue:)) ?? (f["chat"] != nil ? .chat : nil)
            guard let item = state.webItem(key: key, pane: pane, desktop: desktop) else { return .redirect(nil) }
            return PageResponse(body: request.path == "/item" ? WebPages.detail(item) : WebPages.actions(item))
        case ("GET", "/emoji"):
            return try .json(WebPages.emoji(state.recentEmoji, search: f["q"] ?? ""))
        case ("POST", "/board"):
            return .redirect(state.boardAction(f))
        case ("POST", "/auto"):
            let on = f["on"] == "1"
            if on && !desktop && !state.webCanTurnAutoOn { return .redirect("/?refused=auto") }
            state.autoMode = on
            return .redirect("/")
        case ("POST", "/act"):
            guard Set(f.keys) == ["key", "action"] else { return .redirect("/?refused=text") }
            return .redirect(state.performFromWeb(key: key, action: f["action"] ?? "", desktop: desktop) ? "/" : nil)
        case ("POST", "/menu"):
            return .redirect(state.runFromWeb(key: key, command: f["cmd"] ?? "", fields: f, desktop: desktop))
        case ("POST", "/panel"):
            return .redirect(state.panelFromWeb(key: key, fields: f, desktop: desktop))
        default: return PageResponse(status: 404, type: "text/plain", body: "Unknown page.")
        }
    }
}

extension AppState {
    func desktopPage(_ request: PageRequest) async throws -> PageResponse {
        let f = request.fields
        let data = Data((f["data"] ?? "").utf8)
        switch (request.method, request.path) {
        case ("POST", "/desktop/sign-in"):
            guard !signedIn else { return .redirect("/") }
            switch f["action"] {
            case "device": beginSignIn()
            case "cancel": cancelSignIn()
            case "token": try await useToken(f["token"] ?? "")
            default: return .redirect(nil)
            }
            return .redirect("/")
        case ("POST", "/desktop/sign-out"):
            signOut()
            return .redirect("/")
        case ("GET", "/desktop/options"):
            struct Options: Encodable {
                struct Agent: Encodable {
                    let kind: AgentKind
                    let title: String
                    let prompt: String
                    let extras: Bool
                    let environments: [[String: String]]
                }
                let general: String
                let agents: [Agent]
                let signedIn: Bool
                let auto: Bool
                let plugins: [[String: String]]
                let codespaces: [String]
                let poolError: String?
            }
            let agents = AgentKind.allCases.map { kind in
                Options.Agent(kind: kind, title: kind.title, prompt: AgentPrompt.defaultPrompt(kind),
                    extras: kind.usesExtraRepos, environments: kind.environments.map {
                        ["id": $0.rawValue, "label": $0.label, "access": kind.access(in: $0)]
                    })
            }
            return try .json(Options(general: AgentPrompt.defaultGeneralPrompt, agents: agents,
                signedIn: signedIn, auto: autoMode, plugins: installed.map {
                    ["id": $0.id, "name": $0.name, "summary": $0.summary]
                }, codespaces: codespaces.list.map { "\($0.name) · \($0.repository) · \($0.state)" }, poolError: codespaces.error))
        case ("GET", "/desktop/models"):
            return try .json(await AgentModels.refresh())
        case ("GET", "/desktop/export"):
            let body = try exportSettings()
            return PageResponse(type: "application/json", body: String(decoding: body, as: UTF8.self))
        case ("POST", "/desktop/save"), ("POST", "/desktop/import"), ("POST", "/desktop/preview"):
            let settings = try SettingsFile.read(data)
            if request.path == "/desktop/preview" { return try .json(settings) }
            try importSettings(settings, replacing: request.path == "/desktop/import")
        case ("POST", "/desktop/lanes"):
            let preview = try previewLanes(data)
            if f["apply"] == "1" { try importLanes(preview) }
            return try .json(preview.replaced.sorted())
        case ("POST", "/desktop/verify"):
            let pool = try PoolDraft(JSONDecoder().decode(CodespacePool.self, from: data)).pool()
            return try .json(await Task.detached { try CLIRunner.verify(pool) }.value)
        case ("POST", "/desktop/cancel-build"):
            guard let item = pullRequests.first(where: { $0.key == f["key"] }),
                  let run = agentRuns[item.key], run.buildStartedAt != nil, run.buildError == nil else { return .redirect(nil) }
            cancelBuild(item)
            return .redirect("/")
        case ("POST", "/desktop/redact"):
            redacted.toggle()
            return .redirect("/")
        default: return PageResponse(status: 404, type: "text/plain", body: "Unknown desktop action.")
        }
        return try .json(true)
    }

    func boardAction(_ fields: [String: String]) -> String? {
        let action = fields["action"]
        if action == "refresh" {
            Task { await refresh() }
            return "/"
        }
        if action == "sort", let mode = fields["mode"].flatMap(SortMode.init(rawValue:)) {
            sortMode = mode
            return "/"
        }
        guard let item = pullRequests.first(where: { $0.key == fields["key"] }) else { return nil }
        switch action {
        case "working": toggleWorking(item)
        case "seen": markSeen(item)
        case "emoji":
            let value = fields["emoji"] ?? ""
            guard value.isEmpty || EmojiCatalog.groups.contains(where: { $0.emoji.contains { $0.character == value } }) else { return nil }
            update(item) { $0.emoji = value }
            rememberEmoji(value)
        case "move":
            let rows = BoardRow.rows(sorted, annotations: annotations)
            guard let target = pullRequests.first(where: { $0.key == fields["target"] }),
                  item.parentID == target.parentID,
                  let from = rows.firstIndex(where: { $0.id == item.id }),
                  let to = rows.firstIndex(where: { $0.id == target.id }),
                  rows[from].depth == rows[to].depth else { return nil }
            move(rows, from: IndexSet(integer: from), to: to + (fields["after"] == "1" ? 1 : 0))
        default: return nil
        }
        return "/"
    }
}
