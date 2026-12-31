import CryptoKit
import Foundation
import Hummingbird
import HummingbirdTLS
import NIOCore
import NIOSSL
import Observation
import SystemConfiguration

enum WebNetwork {
    static func allows(_ address: SocketAddress?) -> Bool {
        guard let ip = address?.ipAddress else { return false }
        if ip.contains(":") { return allowsV6(ip.lowercased()) }
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        switch (parts[0], parts[1]) {
        case (127, _), (10, _), (192, 168), (169, 254): return true
        case (172, 16...31): return true
        default: return false
        }
    }

    private static func allowsV6(_ ip: String) -> Bool {
        if ip == "::1" { return true }
        if ip.hasPrefix("::ffff:") { return allows(try? SocketAddress(ipAddress: String(ip.dropFirst(7)), port: 0)) }
        if ip.hasPrefix("fd7a:115c:a1e0:") { return false }
        return ip.hasPrefix("fe80:") || ip.hasPrefix("fc") || ip.hasPrefix("fd")
    }

    static var bonjourName: String? {
        SCDynamicStoreCopyLocalHostName(nil) as String?
    }

    static func lanAddresses() -> [String] {
        var found: [String] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor?.pointee {
            defer { cursor = entry.ifa_next }
            guard let addr = entry.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  String(cString: entry.ifa_name).hasPrefix("en")
            else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            if allows(try? SocketAddress(ipAddress: ip, port: 0)), !ip.hasPrefix("127."), !ip.hasPrefix("169.254.") {
                found.append(ip)
            }
        }
        return found
    }
}

enum WebCertificate {
    static let folder: URL = {
        let url = Storage.directory.appendingPathComponent("web", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }()

    static var certURL: URL { folder.appendingPathComponent("cert.pem") }
    static var keyURL: URL { folder.appendingPathComponent("key.pem") }

    struct Failure: Error {
        let message: String
    }

    static func ensure() throws {
        let manager = FileManager.default
        guard !manager.fileExists(atPath: certURL.path) || !manager.fileExists(atPath: keyURL.path) else { return }
        let names = ["DNS:localhost", "IP:127.0.0.1"] + (WebNetwork.bonjourName.map { ["DNS:\($0).local"] } ?? []) + WebNetwork.lanAddresses().map { "IP:\($0)" }
        try run([
            "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-pkeyopt", "ec_param_enc:named_curve", "-nodes",
            "-keyout", keyURL.path, "-out", certURL.path, "-days", "825",
            "-subj", "/CN=Pull List", "-addext", "subjectAltName=" + names.joined(separator: ","),
        ])
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
    }

    static func fingerprint() -> String? {
        guard let pem = try? String(contentsOf: certURL, encoding: .utf8) else { return nil }
        let base64 = pem.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
        guard let der = Data(base64Encoded: base64) else { return nil }
        return SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    static func regenerate() throws {
        try? FileManager.default.removeItem(at: certURL)
        try? FileManager.default.removeItem(at: keyURL)
        try ensure()
    }

    static func tlsConfiguration() throws -> TLSConfiguration {
        try ensure()
        let chain = try NIOSSLCertificate.fromPEMFile(certURL.path).map { NIOSSLCertificateSource.certificate($0) }
        let key = try NIOSSLPrivateKey(file: keyURL.path, format: .pem)
        return TLSConfiguration.makeServerConfiguration(certificateChain: chain, privateKey: .privateKey(key))
    }

    private static func run(_ args: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        process.arguments = args
        let err = Pipe()
        process.standardError = err
        process.standardOutput = Pipe()
        try process.run()
        let errors = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure(message: "openssl: " + (String(data: errors, encoding: .utf8) ?? "failed"))
        }
    }
}

struct WebDevice: Codable, Hashable, Sendable, Identifiable {
    let id: UUID
    let name: String
    let tokenHash: String
    let pairedAt: Date
    var lastSeen: Date?
}

actor WebAuth {
    static let shared = WebAuth()

    private struct Pairing {
        let code: String
        let expires: Date
        var attemptsLeft: Int
    }

    private var pairing: Pairing?
    private var devices: [WebDevice]
    private let url = Storage.directory.appendingPathComponent("web-devices.json")

    init() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        devices = (try? Data(contentsOf: Storage.directory.appendingPathComponent("web-devices.json")))
            .flatMap { try? decoder.decode([WebDevice].self, from: $0) } ?? []
    }

    func newPairingCode() -> (code: String, expires: Date) {
        let code = String(format: "%06d", Int.random(in: 0...999_999))
        let expires = Date().addingTimeInterval(300)
        pairing = Pairing(code: code, expires: expires, attemptsLeft: 5)
        return (code, expires)
    }

    func pairingActive() -> Bool {
        pairing.map { $0.expires > Date() } ?? false
    }

    func cancelPairing() {
        pairing = nil
    }

    func pair(code: String, name: String) -> String? {
        guard var current = pairing, current.expires > Date() else {
            pairing = nil
            return nil
        }
        guard code.trimmingCharacters(in: .whitespaces) == current.code else {
            current.attemptsLeft -= 1
            pairing = current.attemptsLeft > 0 ? current : nil
            return nil
        }
        pairing = nil
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        let token = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let label = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        devices.append(WebDevice(id: UUID(), name: label.isEmpty ? "unnamed device" : label, tokenHash: Self.hash(token), pairedAt: Date()))
        save()
        return token
    }

    func device(for token: String?) -> WebDevice? {
        guard let token, !token.isEmpty else { return nil }
        let hash = Self.hash(token)
        guard let index = devices.firstIndex(where: { $0.tokenHash == hash }) else { return nil }
        if (devices[index].lastSeen ?? .distantPast).timeIntervalSinceNow < -300 {
            devices[index].lastSeen = Date()
            save()
        }
        return devices[index]
    }

    func list() -> [WebDevice] {
        devices
    }

    func revoke(_ id: UUID) {
        devices.removeAll { $0.id == id }
        save()
    }

    private static func hash(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(devices) else { return }
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

struct WebBatchOptions: Sendable {
    let revision: UUID
    let choices: [(id: UUID, name: String)]
    let redacted: Bool
}

struct WebRow: Sendable {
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
    var focused = false
    let lanes: [String]
    var mergeOffer: MergeOffer? = nil
    var queueLabel: String? = nil
    var batchOptions: WebBatchOptions? = nil
}

extension MergeOffer {
    func confirmedAction(_ form: [String: String]) -> MergeAction? {
        guard form.count == 6, form["action"] == "merge", form["key"] == key,
              form["id"] == id, form["head"] == head, form["base"] == base,
              let method = form["method"], let action = MergeAction(rawValue: method),
              actions.contains(action) else { return nil }
        return action
    }
}

struct WebContext: RequestContext, RemoteAddressRequestContext {
    var coreContext: CoreRequestContextStorage
    let remoteAddress: SocketAddress?

    init(source: ApplicationRequestContextSource) {
        coreContext = .init(source: source)
        remoteAddress = source.channel.remoteAddress
    }
}

struct LocalNetworkOnly: RouterMiddleware {
    typealias Context = WebContext

    func handle(_ request: Request, context: Context, next: (Request, Context) async throws -> Response) async throws -> Response {
        guard WebNetwork.allows(context.remoteAddress) else {
            return Response(status: .forbidden)
        }
        var response = try await next(request, context)
        response.headers[.contentSecurityPolicy] = "default-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; frame-ancestors 'none'; form-action 'self'"
        response.headers[.cacheControl] = "no-store"
        response.headers[.init("X-Content-Type-Options")!] = "nosniff"
        response.headers[.init("Referrer-Policy")!] = "same-origin"
        return response
    }
}

@MainActor
@Observable
final class WebServer {
    static let shared = WebServer()
    static let enabledKey = "webServerEnabled"
    static let portKey = "webServerPort"

    @ObservationIgnored private var task: Task<Void, Never>?
    private(set) var running = false
    private(set) var lastError: String?

    var port: Int {
        let saved = UserDefaults.standard.integer(forKey: Self.portKey)
        return (1024...65535).contains(saved) ? saved : 8443
    }

    var urls: [String] {
        return ["https://localhost:\(port)"] + (WebNetwork.bonjourName.map { ["https://\($0).local:\(port)"] } ?? []) + WebNetwork.lanAddresses().map { "https://\($0):\(port)" }
    }

    func startIfEnabled() {
        if UserDefaults.standard.bool(forKey: Self.enabledKey) { start() }
    }

    func start() {
        guard task == nil else { return }
        let port = port
        do {
            let tls = try WebCertificate.tlsConfiguration()
            let router = Router(context: WebContext.self)
            router.add(middleware: LocalNetworkOnly())
            Self.routes(router)
            let app = Application(
                router: router,
                server: try .tls(.http1(), tlsConfiguration: tls),
                configuration: .init(address: .hostname("0.0.0.0", port: port), serverName: "Pull List")
            )
            lastError = nil
            running = true
            Self.log("starting on port \(port)")
            task = Task.detached {
                do {
                    try await app.runService(gracefulShutdownSignals: [])
                } catch {
                    WebServer.log("stopped: \(error)")
                    await MainActor.run {
                        WebServer.shared.lastError = "\(error)"
                    }
                }
                await MainActor.run {
                    WebServer.shared.running = false
                    WebServer.shared.task = nil
                }
            }
        } catch {
            lastError = (error as? WebCertificate.Failure)?.message ?? "\(error)"
            Self.log("couldn't start: \(lastError ?? "")")
            running = false
        }
    }

    nonisolated static func log(_ line: String) {
        let url = WebCertificate.folder.appendingPathComponent("server.log")
        let entry = "\(Date().formatted(.iso8601)) \(line)\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(entry.utf8))
            try? handle.close()
        } else {
            try? entry.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        running = false
    }

    nonisolated private static let cookie = "pl_session"

    nonisolated private static func routes(_ router: Router<WebContext>) {
        router.get("/") { request, _ -> Response in
            guard await WebAuth.shared.device(for: request.cookies[cookie]?.value) != nil else {
                return redirect("/pair")
            }
            let showingRollout = request.uri.queryParameters["rollout"] != nil
            let id = tabID(request)
            let (rows, repositories, tabs, unread, hideRequested, redacted, auto, pool, autoOnAllowed, rollout, error) = await MainActor.run {
                let state = AppState.shared
                return (state.webRows(in: id), state.repositories(in: id), state.boardTabs, state.unreadOnly(in: id),
                        state.hideRequested(in: id), state.redacted,
                        state.autoMode, state.codespaceUsage, state.webCanTurnAutoOn, state.rollout, state.errorMessage)
            }
            if request.uri.queryParameters["tab"] != nil && !tabs.contains(where: { $0.id == id }) {
                return redirect("/?stale=1")
            }
            let refused = request.uri.queryParameters["refused"].map(String.init)
            let notice: String? = refused == "auto" ? AppState.autoOnRefusal
                : refused != nil ? AppState.macTextRefusal
                : request.uri.queryParameters["stale"] != nil ? "That had already changed, so nothing was done. Here's the current list." : error
            return html(WebPages.list(rows, repositories: repositories, auto: auto, autoOnAllowed: autoOnAllowed, pool: pool, notice: notice,
                                      rollout: rollout, showingRollout: showingRollout, boardTabs: tabs, tabID: id,
                                      unreadOnly: unread, hideRequested: hideRequested, redacted: redacted))
        }
        router.get("/pair") { _, _ -> Response in
            html(WebPages.pair(error: nil))
        }
        router.post("/pair") { request, _ -> Response in
            let body = try await request.body.collect(upTo: 4096)
            let form = WebPages.form(String(buffer: body))
            guard let token = await WebAuth.shared.pair(code: form["code"] ?? "", name: form["name"] ?? "") else {
                return html(WebPages.pair(error: "That code didn't work. Make a new one in Pull List › Settings › Web."), status: .unauthorized)
            }
            var response = redirect("/")
            response.headers[.setCookie] = "\(cookie)=\(token); Path=/; Max-Age=31536000; Secure; HttpOnly; SameSite=Strict"
            return response
        }
        router.post("/act") { request, _ -> Response in
            guard await WebAuth.shared.device(for: request.cookies[cookie]?.value) != nil else {
                WebServer.log("act refused: not paired")
                return redirect("/pair")
            }
            if let origin = request.headers[.origin], let host = request.head.authority, origin != "https://\(host)" {
                WebServer.log("act refused: origin \(origin) for host \(host)")
                return html(WebPages.message("That request didn't come from this page, so nothing was done."), status: .forbidden)
            }
            let body = try await request.body.collect(upTo: 4096)
            let form = WebPages.form(String(buffer: body))
            let key = form["key"] ?? "", action = form["action"] ?? ""
            if action == "merge" {
                if let error = await AppState.shared.mergeFromWeb(form) {
                    return html(WebPages.inTab(WebPages.message(error), tabID(request)), status: .conflict)
                }
                return redirect("/#\(WebPages.anchor(key))", from: request)
            }
            if form.keys.contains(where: { $0 != "key" && $0 != "action" }) {
                WebServer.log("act refused: extra fields on \(key)")
                return redirect("/?refused=text", from: request)
            }
            let done = await MainActor.run { AppState.shared.performFromWeb(key: key, action: action) }
            WebServer.log("act \(action) on \(key): \(done ? "done" : "stale")")
            return redirect(done ? "/#\(WebPages.anchor(key))" : "/?stale=1", from: request)
        }
        router.get("/item") { request, _ -> Response in
            guard await WebAuth.shared.device(for: request.cookies[cookie]?.value) != nil else {
                return redirect("/pair")
            }
            let key = request.uri.queryParameters["key"].map(String.init) ?? ""
            let pane = request.uri.queryParameters["pane"].flatMap { DetailSheet(rawValue: String($0)) }
                ?? (request.uri.queryParameters["chat"] != nil ? .chat : nil)
            guard let item = await MainActor.run(body: { AppState.shared.webItem(key: key, pane: pane) }) else { return redirect("/?stale=1", from: request) }
            return html(WebPages.inTab(WebPages.detail(item), tabID(request)))
        }
        router.get("/actions") { request, _ -> Response in
            guard await WebAuth.shared.device(for: request.cookies[cookie]?.value) != nil else {
                return redirect("/pair")
            }
            let key = request.uri.queryParameters["key"].map(String.init) ?? ""
            guard let item = await MainActor.run(body: { AppState.shared.webItem(key: key) }) else { return redirect("/?stale=1", from: request) }
            return html(WebPages.inTab(WebPages.actions(item), tabID(request)))
        }
        router.post("/panel") { request, _ -> Response in
            if let refusal = await refuse(request) { return refusal }
            let body = try await request.body.collect(upTo: 262_144)
            let fields = WebPages.form(String(buffer: body))
            let key = fields["key"] ?? ""
            let next = await MainActor.run { AppState.shared.panelFromWeb(key: key, fields: fields) }
            WebServer.log("panel \(fields["cmd"] ?? "") on \(key): \(next.map { $0.hasPrefix("/?refused") ? "refused" : "done" } ?? "stale")")
            return redirect(next ?? "/?stale=1", from: request)
        }
        router.post("/menu") { request, _ -> Response in
            if let refusal = await refuse(request) { return refusal }
            let body = try await request.body.collect(upTo: 65_536)
            let form = WebPages.form(String(buffer: body))
            let key = form["key"] ?? "", command = form["cmd"] ?? ""
            let next = await MainActor.run { AppState.shared.runFromWeb(key: key, command: command, fields: form) }
            WebServer.log("menu \(command) on \(key): \(next.map { $0.hasPrefix("/?refused") ? "refused" : "done" } ?? "stale")")
            return redirect(next ?? "/?stale=1", from: request)
        }
        router.post("/watch") { request, _ -> Response in
            if let refusal = await refuse(request) { return refusal }
            if let query = request.uri.query, query != tabID(request).map({ "tab=\($0)" }) {
                return Response(status: .badRequest)
            }
            let body = try await request.body.collect(upTo: 4096)
            let applied = await AppState.shared.watchFromWeb(String(buffer: body))
            return redirect(applied ? "/?rollout=1" : "/?rollout=1&stale=1", from: request)
        }
        router.post("/tabs") { request, _ -> Response in
            if let refusal = await refuse(request) { return refusal }
            let body = try await request.body.collect(upTo: 4096)
            let fields = WebPages.form(String(buffer: body))
            let target = request.uri.queryParameters["tab"].map(String.init)
            return redirect(await AppState.shared.editTabFromWeb(fields, target: target))
        }
        router.post("/repositories") { request, _ -> Response in
            if let refusal = await refuse(request) { return refusal }
            let body = try await request.body.collect(upTo: 1024)
            let fields = WebPages.form(String(buffer: body))
            let id = tabID(request)
            if request.uri.queryParameters["tab"] != nil && id == nil { return redirect("/?stale=1") }
            let applied = await AppState.shared.filterFromWeb(fields, in: id)
            return redirect(applied ? "/" : "/?stale=1", from: request)
        }
        router.post("/auto") { request, _ -> Response in
            if let refusal = await refuse(request) { return refusal }
            let body = try await request.body.collect(upTo: 256)
            let on = WebPages.form(String(buffer: body))["on"] == "1"
            if on, !(await MainActor.run { AppState.shared.webCanTurnAutoOn }) {
                WebServer.log("auto on refused from the web")
                return redirect("/?refused=auto", from: request)
            }
            await MainActor.run { AppState.shared.autoMode = on }
            WebServer.log("auto turned \(on ? "on" : "off") from the web")
            return redirect("/", from: request)
        }
        router.get("/logo.svg") { _, _ -> Response in
            Response(status: .ok, headers: [.contentType: "image/svg+xml", .cacheControl: "max-age=86400"], body: .init(byteBuffer: ByteBuffer(string: WebLogo.svg())))
        }
        router.get("/apple-touch-icon.png") { _, _ -> Response in
            Response(status: .ok, headers: [.contentType: "image/png", .cacheControl: "max-age=86400"], body: .init(byteBuffer: ByteBuffer(bytes: WebLogo.touchIcon)))
        }
        router.get("/app.js") { _, _ -> Response in
            Response(status: .ok, headers: [.contentType: "text/javascript; charset=utf-8"], body: .init(byteBuffer: ByteBuffer(string: WebPages.script)))
        }
    }

    nonisolated private static func refuse(_ request: Request) async -> Response? {
        guard await WebAuth.shared.device(for: request.cookies[cookie]?.value) != nil else { return Response(status: .unauthorized) }
        if let origin = request.headers[.origin], let host = request.head.authority, origin != "https://\(host)" {
            return Response(status: .forbidden)
        }
        return nil
    }

    nonisolated private static func html(_ page: String, status: HTTPResponse.Status = .ok) -> Response {
        Response(status: status, headers: [.contentType: "text/html; charset=utf-8"], body: .init(byteBuffer: ByteBuffer(string: page)))
    }

    nonisolated private static func tabID(_ request: Request) -> UUID? {
        request.uri.queryParameters["tab"].flatMap { UUID(uuidString: String($0)) }
    }

    nonisolated private static func redirect(_ path: String, from request: Request? = nil) -> Response {
        let location = WebPages.tabPath(path, request.flatMap(tabID))
        return Response(status: .seeOther, headers: [.location: location])
    }
}

extension AppState {
    func watchFromWeb(_ body: String) -> Bool {
        let fields = WebPages.form(body)
        guard body.split(separator: "&", omittingEmptySubsequences: false).count == 3,
              let account = fields["batchAccount"], account == rolloutAccount,
              let id = fields["batchID"], let action = fields["action"].flatMap(WatchAction.init(rawValue:)) else { return false }
        return controlWatch(action, account: account, batchID: id)
    }

    func editTabFromWeb(_ fields: [String: String], target: String?) -> String {
        let id = target.flatMap(UUID.init(uuidString:))
        let stale = "/?stale=1"
        guard target == nil || boardTab(id) != nil else { return stale }
        switch fields["op"] {
        case "create":
            guard let name = fields["name"],
                  fields.count == 2 || (fields.count == 3 && fields["include"] == "1"),
                  let created = createTab(name, copying: id, includeNew: fields["include"] == "1") else { return stale }
            return WebPages.tabPath("/", created)
        case "rename":
            guard let id, fields.count == 2, let name = fields["name"], renameTab(id, to: name) else { return stale }
        case "include":
            guard let id, fields.count == 2, let value = fields["include"], value == "0" || value == "1",
                  setIncludeNew(value == "1", in: id) else { return stale }
        case "remove":
            guard let id, fields.count == 1 else { return stale }
            removeTab(id)
            return "/"
        default:
            return stale
        }
        return WebPages.tabPath("/", id)
    }
}

enum WebPages {
    static func tabPath(_ path: String, _ id: UUID?) -> String {
        guard let id, var url = URLComponents(string: path) else { return path }
        url.percentEncodedQuery = (url.percentEncodedQuery.map { $0 + "&" } ?? "") + "tab=\(id)"
        return url.string ?? path
    }

    // Carry the view in local URLs, outside the strictly validated action payloads.
    static func inTab(_ html: String, _ id: UUID?) -> String {
        guard let id else { return html }
        return html
            .replacingOccurrences(of: #"action="(/(?:auto|menu|panel|act|repositories|tabs|watch))""#,
                                  with: "action=\"$1?tab=\(id)\"", options: .regularExpression)
            .replacingOccurrences(of: #"href="(/(?:item|actions))\?"#, with: "href=\"$1?tab=\(id)&amp;", options: .regularExpression)
            .replacingOccurrences(of: "href=\"/\"", with: "href=\"/?tab=\(id)\"")
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    static func form(_ body: String) -> [String: String] {
        var fields: [String: String] = [:]
        for pair in body.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1).map {
                String($0).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? ""
            }
            if let key = parts.first { fields[key] = parts.count > 1 ? parts[1] : "" }
        }
        return fields
    }

    private static let interactionColors = PillDisplay.Tint.allCases.compactMap { tint -> String? in
        guard let rgb = tint.rgb else { return nil }
        let light = String(format: "#%06x", rgb.light)
        let dark = String(format: "#%06x", rgb.dark)
        let accent = String(format: "#%06x", rgb.accent)
        return """
        .t-\(tint.rawValue) { --c: \(light); --companion-opacity: 1; }
        .pill.t-\(tint.rawValue) {
            background: color-mix(in srgb, \(accent) var(--pill-fill, \(PillDisplay.Tint.fillPercent)%), transparent);
            border-color: color-mix(in srgb, \(accent) var(--pill-border, 50%), transparent);
        }
        @media (prefers-color-scheme: dark) { .t-\(tint.rawValue) { --c: \(dark); } }
        """
    }.joined(separator: "\n")

    // Older tabs copy only header and main when opening a panel.
    static let pillStyle = "<style>\(interactionColors)</style>"

    static let style = """
    <style>
    :root { color-scheme: light dark; --accent: #8250df; --line: rgba(128,128,128,.22); }
    * { box-sizing: border-box; }
    html { -webkit-text-size-adjust: 100%; }
    body { font: 16px/1.35 -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; margin: 0; padding: 0 env(safe-area-inset-right) env(safe-area-inset-bottom) env(safe-area-inset-left); }
    header { position: sticky; top: 0; z-index: 1; display: flex; justify-content: flex-start; align-items: center; gap: 12px; min-height: calc(52px + env(safe-area-inset-top)); padding: env(safe-area-inset-top) 14px 0; background: Canvas; border-bottom: 1px solid var(--line); }
    h1 { display: flex; align-items: center; margin: 0; font-size: 17px; font-weight: 600; white-space: nowrap; }
    h1 .logo { width: 20px; height: 20px; margin-right: 7px; }
    header form { margin: 0; }
    header.board-header { flex-wrap: wrap; gap: 6px 10px; }
    .board-header, .tabs, body > .notice, body > main { max-width: 1080px; margin-inline: auto; }
    body > header:has(.back), body > main.item { max-width: 740px; margin-inline: auto; }
    .board-filters { display: flex; flex-wrap: wrap; justify-content: flex-end; align-items: center; gap: 6px; margin-left: auto; }
    .repos { font-size: 14px; }
    .repos summary { cursor: pointer; padding: 12px 4px; font-weight: 600; }
    .repos.filtered summary { text-decoration: underline; text-underline-offset: 4px; }
    .board-filters > form button { background: transparent; color: inherit; border: 1px solid var(--line); border-radius: 999px; padding: 6px 10px; font-size: 14px; }
    .board-filters > form button[aria-pressed=true] { background: var(--accent); color: white; }
    .board-filters > form button[aria-pressed=true]::before { content: "✓ "; }
    .repos > div { position: absolute; top: 100%; right: 8px; width: min(340px, 95%); max-height: 65dvh; overflow: auto; overscroll-behavior: contain; background: Canvas; border: 1px solid var(--line); border-radius: 10px; padding: 8px; box-shadow: 0 4px 16px #0002; }
    .repos button { display: block; width: 100%; text-align: left; min-height: 44px; overflow-wrap: anywhere; background: transparent; color: inherit; border: 0; }
    .repos button[aria-pressed]::before { content: ""; display: inline-block; width: 20px; }
    .repos button[aria-pressed=true]::before { content: "✓"; }
    .repos p { margin: 6px 12px; }
    .board-empty { text-align: center; }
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
    .tabs { display: flex; align-items: center; gap: 12px; border-bottom: 1px solid var(--line); padding-inline: 14px; }
    .tabs section { position: relative; display: flex; gap: 16px; overflow-x: auto; }
    .tabs a { flex: none; max-width: 60vw; overflow: hidden; white-space: nowrap; text-overflow: ellipsis; padding: 10px 4px; text-decoration: none; color: inherit; }
    .tabs summary { cursor: pointer; list-style: none; padding: 6px 10px; font-size: 22px; }
    .tabs summary::-webkit-details-marker { display: none; }
    .tabs details form { position: absolute; right: 8px; z-index: 2; width: min(320px, 95%); background: Canvas; padding: 12px; border: 1px solid var(--line); border-radius: 10px; }
    .tab-editor { display: grid; gap: 8px; }
    .tab-editor input:not([type=checkbox]) { min-width: 0; font-size: 16px; padding: 8px; }
    .tabs a[aria-current] { border-bottom: 3px solid var(--accent); font-weight: 600; }
    .rollout li { display: flex; flex-wrap: wrap; align-items: flex-start; padding: 14px; gap: 12px; }
    .watch { padding: 14px; overflow-wrap: anywhere; border-bottom: 1px solid var(--line); }
    .watch.attention { background: rgba(224,130,61,.1); border-left: 3px solid #e0823d; }
    .watch form.act { display: flex; align-items: center; flex-wrap: wrap; gap: 8px; }
    .watch form h3 { flex: 1 1 100px; font-size: 16px; margin: 0; }
    .watch p { margin: 6px 0 0; font-size: 14px; }
    .watch article { margin-top: 10px; }
    .watch .quiet { opacity: .75; }
    .watch .gap { border-left: 3px solid #e0823d; padding-left: 8px; }
    .watch .problem { border-left: 3px solid #cf4444; padding-left: 8px; }
    .rollout section { flex: 1 1 230px; min-width: 0; overflow-wrap: anywhere; }
    .rollout h2 { font-size: 16px; margin: 3px 0 8px; }
    .batch-controls form.act, .rollout form.act, .batch-picker form.act { display: flex; align-items: center; flex-wrap: wrap; gap: 8px; margin: 8px 0; }
    .batch-controls { padding: 8px 14px; }
    .batch-controls summary { cursor: pointer; padding: 6px 0; }
    .rollout :is(input,select), .batch-controls input, .batch-picker :is(input,select) { max-width: 100%; min-width: 0; font-size: 16px; padding: 6px; }
    .rollout summary { cursor: pointer; padding: 8px 0; }
    .rollout h3 { overflow-wrap: anywhere; margin: 14px 0 4px; }
    .rollout a { color: inherit; }
    .batch-picker { width: min(340px, 92vw); white-space: normal; overflow-wrap: anywhere; }
    .rollout .member { border-top: 1px solid var(--line); padding-top: 8px; margin-top: 12px; }
    .rollout code { font-size: 14px; }
    .rollout strong { background: rgba(130,80,223,.16); padding: 2px 6px; border-radius: 5px; font-size: 13px; }
    .rollout p { margin: 6px 0 0; font-size: 14px; }
    .progress input[type=number] { width: 6em; font-size: 16px; }
    .empty { padding: 16px; }
    ul { list-style: none; padding: 0; margin: 0; }
    li { display: grid; grid-template-columns: 34px minmax(0, 1fr) 36px; grid-template-areas: "emoji main more" ". pill pill"; column-gap: 10px; row-gap: 6px; padding: 10px 14px 10px 11px; border-bottom: 1px solid var(--line); border-left: 3px solid transparent; break-inside: avoid; }
    li.you { border-left-color: var(--accent); background: rgba(130,80,223,.07); }
    li.focus { border-left-color: #e87914; background: rgba(232,121,20,.13); }
    .disclosure[aria-expanded=true] .focus-inside { display: none; }
    .focus-inside { background: #e87914; border-radius: 50%; width: 8px; height: 8px; }
    li.dim { opacity: .55; }
    li.dim-content { --dim: .55; border-bottom-color: color-mix(in srgb, var(--line) 55%, transparent); }
    li.dim-content.you { border-left-color: color-mix(in srgb, var(--accent) 55%, transparent); background: rgba(130,80,223,calc(.07 * var(--dim))); }
    li.dim-content.focus { border-left-color: color-mix(in srgb, #e87914 55%, transparent); background: rgba(232,121,20,calc(.13 * var(--dim))); }
    li.dim-content > :not(.pillcell, .more) { opacity: var(--dim); }
    .board > li { padding-left: calc(11px + min(var(--depth), 4) * 12px); }
    .board > li[hidden] { display: none; }
    .board .disclosure { display: flex; align-items: center; justify-content: center; gap: 3px; width: 38px; min-height: 38px; padding: 0; margin: 0 -2px; font-size: 13px; color: inherit; background: transparent; border: 0; }
    .disclosure::before { content: "›"; font-size: 20px; transform: rotate(90deg); }
    .disclosure[aria-expanded=false]::before { transform: none; }
    .board > li.group-heading:not([hidden]) { display: flex; align-items: center; padding-block: 2px; font-size: 13px; font-weight: 500; opacity: .7; break-after: avoid; }
    .emoji { grid-area: emoji; font-size: 24px; line-height: 30px; text-align: center; }
    .main { grid-area: main; min-width: 0; }
    .title { display: -webkit-box; -webkit-line-clamp: 2; -webkit-box-orient: vertical; overflow: hidden; overflow-wrap: anywhere; color: inherit; text-decoration: none; padding: 2px 0; }
    .meta { font-size: 13px; opacity: .7; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
    .num { font: 600 13px ui-monospace, monospace; color: color-mix(in srgb, CanvasText 70%, Canvas); background: color-mix(in srgb, var(--kind-tint) 16%, transparent); border-radius: 5px; padding: 2px 6px; margin-right: 6px; }
    .num.issue { --kind-tint: #4493f8; }
    .num.pr { --kind-tint: #a371f7; }
    .pillcell { grid-area: pill; min-width: 0; display: flex; flex-wrap: wrap; gap: 6px; }
    .pill { display: inline-flex; align-items: center; gap: 5px; max-width: 100%; overflow: hidden; font-size: 13px; font-weight: 500; padding: 4px 10px; border-radius: 999px; white-space: nowrap; color: var(--c); background: color-mix(in srgb, var(--c) 13%, transparent); border: 1px solid color-mix(in srgb, var(--c) 25%, transparent); }
    form.act { display: inline; min-width: 0; margin: 0; }
    .pill.merge { background: #1a7f37; color: white; }
    .pill.queue { --c: CanvasText; }
    .merge-confirm .pill { white-space: normal; }
    dialog.merge-confirm { max-width: min(90vw, 28rem); border: 1px solid var(--line); border-radius: 12px; overflow-wrap: anywhere; }
    dialog.merge-confirm::backdrop { background: rgba(0,0,0,.4); }
    .merge-confirm form { display: flex; flex-wrap: wrap; gap: 8px; margin: 8px 0 0; }
    button.pill, a.pill { font: inherit; font-size: 13px; font-weight: 500; cursor: pointer; text-decoration: none; min-height: 32px; -webkit-tap-highlight-color: transparent; }
    button.pill:active, a.pill:active { filter: brightness(.85); }
    .pill.dashed { --pill-border: 75%; border-style: dashed; border-color: color-mix(in srgb, var(--c) 45%, transparent); }
    .pill.companion { --pill-fill: \(PillDisplay.Tint.companionFillPercent)%; opacity: var(--companion-opacity, .85); background: color-mix(in srgb, var(--c) 9%, transparent); }
    .pill .text { min-width: 0; overflow: hidden; text-overflow: ellipsis; }
    .pill .icon { flex: none; width: 13px; height: 13px; fill: currentColor; }
    .pill .trail { display: inline-flex; opacity: .8; }
    .pill .trail .icon { width: 12px; height: 12px; }
    .pill .spin { flex: none; width: 11px; height: 11px; border-radius: 50%; border: 2px solid color-mix(in srgb, var(--c) 30%, transparent); border-top-color: var(--c); animation: spin .9s linear infinite; }
    @keyframes spin { to { transform: rotate(360deg); } }
    .t-red { --c: #e5534b; } .t-orange { --c: #e0823d; } .t-yellow { --c: #c69026; } .t-green { --c: #3fb950; }
    .t-mint { --c: #2fbf9a; } .t-cyan { --c: #39c5cf; } .t-teal { --c: #20a7a0; } .t-blue { --c: #4493f8; }
    .t-indigo { --c: #6e6ee8; } .t-purple { --c: #a371f7; } .t-gray { --c: #8b949e; }
    @media (prefers-color-scheme: light) {
      a.pill.t-gray { color: #57606a; }
    }
    @container (min-width: 820px) {
      .board > li { grid-template-columns: 34px minmax(0, 1fr) auto 36px; grid-template-areas: "emoji main pill more"; align-items: center; }
      .board .pillcell { justify-self: end; justify-content: flex-end; max-width: 360px; }
      .board a.more { align-self: center; }
    }
    @media (horizontal-viewport-segments: 2) {
      .board-header, .tabs, body > .notice, body > main { max-width: none; container-type: normal; }
      .board, .rollout { columns: 2; column-gap: calc(env(viewport-segment-left 1 0) - env(viewport-segment-right 0 0)); }
    }
    a.more { grid-area: more; align-self: start; display: flex; align-items: center; justify-content: center; width: 36px; height: 32px; border-radius: 8px; color: inherit; opacity: calc(.6 * var(--dim, 1)); text-decoration: none; font-size: 20px; line-height: 1; -webkit-tap-highlight-color: transparent; }
    a.more:active { background: var(--line); }
    .item { padding: 6px 16px 24px; }
    .item .top { display: flex; align-items: center; gap: 10px; padding: 8px 0; }
    .item .top h2 { flex: 1; min-width: 0; margin: 0; font-size: 17px; overflow-wrap: anywhere; }
    .item, .item * { min-width: 0; overflow-wrap: anywhere; }
    html:has(dialog[open]) { overflow: hidden; }
    .layer { position: fixed; inset: 0 0 0 auto; z-index: 10; margin: 0; border: 0; width: min(100%, 740px); height: 100%; max-width: none; max-height: none; overflow-y: auto; overscroll-behavior: contain; background: Canvas; color: CanvasText; box-shadow: -8px 0 24px rgba(0,0,0,.18); padding: 0 env(safe-area-inset-right) env(safe-area-inset-bottom) env(safe-area-inset-left); }
    .layer::backdrop { background: rgba(0,0,0,.3); }
    @media (horizontal-viewport-segments: 2) { .layer { left: 50%; left: env(viewport-segment-left 1 0); width: auto; padding-left: 0; } }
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
    .notice { margin-block: 0; padding: 10px 14px; background: rgba(210,153,34,.15); border-bottom: 1px solid var(--line); font-size: 14px; }
    :is(a, button, summary, textarea, input) { scroll-margin-top: 110px; }
    :focus-visible, label.choice:has(input:focus-visible) { outline: 2px solid Highlight; outline-offset: 2px; }
    .menu :focus-visible { outline-offset: -3px; }
    button:enabled { cursor: pointer; }
    @media (hover: hover) {
      a:hover, summary:hover { text-decoration: underline; }
      .repos button:hover, .menu :is(a, button):hover, .board .disclosure:hover, a.more:hover { background: var(--line); }
      button:enabled:hover, a.pill:hover { box-shadow: inset 0 0 0 1px currentColor; }
    }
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
        <p>In Pull List on the Mac, open Settings › Web and click Pair a Device, then enter the code here.</p>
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

    static func pillCell(_ pill: PillDisplay, key: String, url: String, batches: WebBatchOptions? = nil) -> String {
        pillHTML(pill, key: key, url: url, batches: batches)
            + (pill.companion.map { pillHTML($0, key: key, url: url).replacingOccurrences(of: "class=\"pill ", with: "class=\"pill companion ") } ?? "")
    }

    static func pillHTML(_ pill: PillDisplay, key: String, url: String, batches: WebBatchOptions? = nil) -> String {
        let icon = pill.symbol == PillDisplay.progress ? "<span class=\"spin\" aria-hidden=\"true\"></span>" : Octicons.svg(for: pill.symbol)
        let trail = pill.trailing.map { "<span class=\"trail\">\(Octicons.svg(for: $0))</span>" } ?? ""
        let label = "\(icon)<span class=\"text\">\(escape(pill.text))</span>\(trail)"
        let classes = "pill t-\(pill.tint.rawValue)\(pill.dashed ? " dashed" : "")"
        if let action = pill.perform {
            if action == .batchForRollout || action == .unbatchForRollout {
                return batchButton(key, action.rawValue, label, classes, batches)
            }
            return "<form class=\"act\" method=\"post\" action=\"/act\"><input type=\"hidden\" name=\"key\" value=\"\(escape(key))\"><input type=\"hidden\" name=\"action\" value=\"\(action.rawValue)\"><button type=\"submit\" class=\"\(classes)\">\(label)</button></form>"
        }
        if pill.opensPR, pill.opens != .chat {
            return "<a class=\"\(classes)\" href=\"\(escape(url))\" target=\"_blank\" rel=\"noopener noreferrer\">\(label)</a>"
        }
        if let opens = pill.opens {
            return "<a class=\"\(classes)\" href=\"/item?key=\(query(key))&amp;pane=\(opens.rawValue)\">\(label)</a>"
        }
        return "<span class=\"\(classes)\">\(label)</span>"
    }

    static func mergeButton(_ offer: MergeOffer) -> String {
        let buttons = offer.actions.map {
            "<button class=\"pill merge\" type=\"submit\" name=\"method\" value=\"\($0.rawValue)\">\($0.label)</button>"
        }.joined()
        let title = "merge-\(query(offer.key))"
        return """
        <button class="pill merge" type="button" aria-label="Merge \(escape(offer.key))" aria-haspopup="dialog">Merge</button>\
        <dialog class="merge-confirm" aria-labelledby="\(title)"><strong id="\(title)">\(escape(offer.prompt))</strong>
        <form method="dialog"><button autofocus>Cancel</button></form>
        <form method="post" action="/act">
        <input type="hidden" name="action" value="merge"><input type="hidden" name="key" value="\(escape(offer.key))">
        <input type="hidden" name="id" value="\(escape(offer.id))"><input type="hidden" name="head" value="\(escape(offer.head))">
        <input type="hidden" name="base" value="\(escape(offer.base))">\(buttons)</form></dialog>
        """
    }

    static let script = """
    (() => {
      const onList = location.pathname === '/';
      const layers = () => [...document.querySelectorAll('.layer')];
      const top = () => layers().pop();

      const updateGroups = () => {
        let hiddenBelow = null;
        for (const row of document.querySelectorAll('.board > li')) {
          const depth = Number(row.dataset.depth);
          if (hiddenBelow !== null && depth <= hiddenBelow) hiddenBelow = null;
          row.hidden = hiddenBelow !== null;
          const toggle = row.querySelector('.disclosure');
          if (!toggle || row.hidden) continue;
          const collapsed = localStorage.getItem(toggle.dataset.group) === 'closed';
          toggle.setAttribute('aria-expanded', String(!collapsed));
          if (collapsed) hiddenBelow = depth;
        }
      };
      const currentTab = () => document.querySelector('.tabs a[aria-current]');
      const showTab = () => {
        const link = currentTab();
        if (!link) return;
        link.parentElement.scrollLeft = link.offsetLeft - link.parentElement.offsetWidth / 2 + link.offsetWidth / 2;
      };
      if (onList) { updateGroups(); showTab(); }

      const rolloutKey = data => JSON.stringify(['batchAccount', 'key', 'flag'].map(name => data.get(name)));
      const swap = (html, saved = null) => {
        if (document.querySelector('.merge-confirm[open]')) return;
        const next = new DOMParser().parseFromString(html, 'text/html');
        const drafts = new Map();
        const percentages = '.progress input[name="percentage"]';
        for (const input of document.querySelectorAll(percentages)) {
          if (input.value) drafts.set(rolloutKey(new FormData(input.form)), input.value);
        }
        if (saved && drafts.get(rolloutKey(saved)) === saved.get('percentage')) {
          drafts.delete(rolloutKey(saved));
        }
        for (const input of next.querySelectorAll(percentages)) {
          const draft = drafts.get(rolloutKey(new FormData(input.form)));
          if (draft) input.value = draft;
        }
        const y = scrollY;
        document.body.replaceChildren(...next.body.childNodes);
        updateGroups();
        showTab();
        if (currentTab()) history.replaceState(null, '', currentTab().href);
        scrollTo(0, y);
      };

      const fill = (layer, href, html, polling = false) => {
        const page = new DOMParser().parseFromString(html, 'text/html');
        const main = page.querySelector('main.item');
        if (!main) return false;
        const y = layer.scrollTop;
        if (polling) {
          layer.querySelector('main').replaceWith(main);
        } else {
          layer.replaceChildren(page.querySelector('header'), main);
          if (layer.open) layer.querySelector('.back').focus({ preventScroll: true });
        }
        layer.setAttribute('aria-label', main.querySelector('h2').textContent);
        layer.dataset.href = href;
        layer.scrollTop = y;
        return true;
      };

      let opening = false;
      setInterval(async () => {
        const layer = top();
        const main = layer?.querySelector('main[data-poll]');
        const busy = () => document.hidden || opening || layer !== top() || !main.isConnected ||
          layer.style.transform || main.contains(document.activeElement) ||
          [...main.querySelectorAll('textarea')].some(t => t.value);
        if (!main || busy()) return;
        try {
          const response = await fetch(layer.dataset.href, { credentials: 'same-origin' });
          if (!response.ok) return;
          const html = await response.text();
          if (!busy()) fill(layer, layer.dataset.href, html, true);
        } catch (e) {}
      }, 3000);

      const open = async link => {
        if (opening) return;
        opening = true;
        const href = link.getAttribute('href');
        const parent = top();
        try {
          const response = await fetch(href, { credentials: 'same-origin' });
          const html = await response.text();
          if (!link.isConnected || parent !== top() || parent?.style.transform) return;
          const layer = document.createElement('dialog');
          layer.className = 'layer';
          if (!fill(layer, href, html)) return location.assign(href);
          layer.addEventListener('cancel', e => { e.preventDefault(); close(layer); });
          layer.addEventListener('click', e => {
            if (e.target === layer && e.clientX < layer.getBoundingClientRect().left) close(layer);
          });
          layer.style.transform = 'translateX(100%)';
          document.body.append(layer);
          link.focus({ preventScroll: true });
          layer.showModal();
          layer.querySelector('.back').focus({ preventScroll: true });
          layer.getBoundingClientRect();
          layer.style.transition = 'transform .22s ease-out';
          layer.style.transform = '';
        } catch (error) {
          location.assign(href);
        } finally {
          opening = false;
        }
      };

      const close = layer => {
        layer.style.transition = 'transform .2s ease-in';
        layer.style.transform = 'translateX(100%)';
        setTimeout(() => {
          layer.close();
          layer.remove();
        }, 190);
      };

      if (onList) {
        let start = null, pull = 0;
        const limit = 70;
        const bar = () => document.getElementById('ptr');
        addEventListener('touchstart', e => { if (scrollY <= 0 && !top() && !e.target.closest('.repos')) start = e.touches[0].clientY; }, { passive: true });
        addEventListener('touchmove', e => {
          if (start === null) return;
          pull = Math.max(0, e.touches[0].clientY - start);
          bar().style.height = Math.min(pull / 2, limit) + 'px';
          bar().textContent = pull > limit * 2 ? 'Release to reload' : 'Pull to reload';
        }, { passive: true });
        addEventListener('touchend', () => {
          if (start === null) return;
          start = null;
          if (pull > limit * 2) {
            bar().textContent = 'Reloading…';
            location.reload();
          } else {
            bar().style.height = '0px';
          }
          pull = 0;
        });

        document.addEventListener('input', e => {
          if (e.target.matches('.rollout-pulls input')) e.target.dataset.dirty = 'true';
        });
        const busy = () => document.hidden || opening || start !== null ||
          document.querySelector('.rollout-pulls input[data-dirty]') ||
          document.activeElement !== document.body || document.querySelector('dialog[open], .tabs details[open], .repos[open], .rollout details[open], .batch-controls[open]');
        setInterval(async () => {
          if (busy()) return;
          const board = document.querySelector('main');
          const link = currentTab();
          try {
            const response = await fetch(link?.href || '/', { credentials: 'same-origin' });
            if (!response.ok || new URL(response.url).pathname !== '/') return;
            const html = await response.text();
            if (board.isConnected && link === currentTab() && !busy()) swap(html);
          } catch (e) {}
        }, \(AppState.boardRefreshSeconds * 1000));
      }

      let from = null, dx = 0, dragged = null;
      addEventListener('touchstart', e => {
        const x = e.touches[0].clientX;
        const layer = top();
        const left = layer?.getBoundingClientRect().left;
        dragged = x >= left && x < left + 28 ? layer : null;
        from = dragged ? x : null;
        dx = 0;
        if (dragged) dragged.style.transition = 'none';
      }, { passive: true });
      addEventListener('touchmove', e => {
        if (!dragged) return;
        dx = Math.max(0, e.touches[0].clientX - from);
        dragged.style.transform = `translateX(${dx}px)`;
      }, { passive: true });
      addEventListener('touchend', () => {
        if (!dragged) return;
        const layer = dragged;
        dragged = null;
        if (dx > 90) {
          close(layer);
        } else {
          layer.style.transition = 'transform .18s';
          layer.style.transform = '';
        }
      });

      document.addEventListener('keydown', e => {
        if (e.key !== 'Escape' || top() || document.querySelector('dialog[open]')) return;
        const repos = document.querySelector('.repos[open]');
        if (repos) {
          repos.open = false;
          repos.querySelector('summary').focus();
        }
      });

      document.addEventListener('click', e => {
        const trigger = e.target.closest('button.merge[type="button"], button[data-batch-picker]');
        if (trigger) {
          trigger.nextElementSibling.showModal();
          return;
        }
        const toggle = e.target.closest('button.disclosure');
        if (toggle) {
          if (toggle.getAttribute('aria-expanded') === 'true') localStorage.setItem(toggle.dataset.group, 'closed');
          else localStorage.removeItem(toggle.dataset.group);
          updateGroups();
          return;
        }
        if (e.defaultPrevented || e.button !== 0 || e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return;
        const back = e.target.closest('a.back');
        if (back) {
          e.preventDefault();
          const layer = back.closest('.layer');
          if (layer) close(layer); else location.replace(back.href);
          return;
        }
        const link = e.target.closest('a[href^="/item"], a[href^="/actions"]');
        if (link && onList) { e.preventDefault(); open(link); }
      });

      document.addEventListener('submit', async e => {
        const form = e.target;
        if (!form.matches('form.act, header form')) return;
        e.preventDefault();
        const data = new FormData(form);
        if (e.submitter && e.submitter.name) data.set(e.submitter.name, e.submitter.value);
        const button = e.submitter || form.querySelector('button');
        if (button) button.disabled = true;
        try {
          const response = await fetch(form.getAttribute('action'), { method: 'POST', body: new URLSearchParams(data), credentials: 'same-origin' });
          const url = new URL(response.url);
          if (url.pathname === '/pair') return location.assign(url);
          const html = await response.text();
          const layer = form.closest('.layer');
          if (layer && url.pathname !== '/' && fill(layer, url.pathname + url.search, html)) return;
          if (!onList) return location.replace(response.url);
          const recorded = data.get('cmd') === 'recordRollout' && response.ok &&
            url.searchParams.has('rollout') && !url.searchParams.has('stale');
          swap(html, recorded ? data : null);
        } catch (error) {
          if (form.closest('.watch') && data.has('action')) {
            const action = document.createElement('input');
            action.type = 'hidden';
            action.name = 'action';
            action.value = data.get('action');
            form.append(action);
          }
          form.submit();
        }
      });
    })();
    """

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
        for entry in item.menu {
            if entry.command == .batchForRollout || entry.command == .unbatchForRollout {
                menu.append("<li>\(batchButton(key, entry.command.rawValue, escape(entry.title), "", row.batchOptions))</li>")
                continue
            }
            switch entry.opens {
            case .agent? where item.run != nil, .test? where item.test != nil:
                menu.append("<li><a href=\"/item?key=\(query(key))&amp;pane=\(entry.opens?.rawValue ?? "agent")\">\(escape(entry.title.replacingOccurrences(of: "…", with: "")))<span>›</span></a></li>")
            case .chat?:
                if item.chat.map({ !$0.messages.isEmpty }) == true {
                    menu.append("<li><a href=\"/item?key=\(query(key))&amp;pane=chat\">Ask Copilot conversation<span>›</span></a></li>")
                }
                forms.append("<h3>Ask Copilot</h3>" + (item.chatText
                    ? "<form class=\"act text\" method=\"post\" action=\"/panel\"><input type=\"hidden\" name=\"key\" value=\"\(escape(key))\"><textarea name=\"text\" placeholder=\"Ask anything about this \(item.row.isIssue ? "issue" : "pull request")\" required></textarea><button type=\"submit\" name=\"cmd\" value=\"send\"\(item.chat?.isRunning == true ? " disabled" : "")>Send</button></form>"
                    : macNote))
            case .notes? where !item.notesEditable:
                forms.append("<h3>Autofix notes</h3>" + (item.notes.isEmpty ? "<p class=\"detail\">None.</p>" : "<p class=\"detail\">\(escape(item.notes))</p>") + macNote)
            case .askAutofix? where !item.askAutofix:
                forms.append("<h3>Ask Autofix</h3>" + macNote)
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
        return """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover"><meta name="apple-mobile-web-app-status-bar-style" content="black-translucent"><meta name="theme-color" content="Canvas"><link rel="icon" type="image/svg+xml" href="/logo.svg">\(WebLogo.touchIconLink)<title>#\(row.number) · Pull List</title>\(style)</head><body>
        <header><a class="back" href="/">‹ Pull List</a></header>
        <main class="item page"><div class="top"><span class="emoji">\(escape(row.emoji))</span><h2>#\(row.number) \(escape(row.title))</h2></div>
        \(pillStyle)
        <div class="meta">\(escape(row.repo))</div>
        <div class="pillcell">\(row.pill.map { pillCell($0, key: key, url: row.url, batches: row.batchOptions) } ?? "")</div>
        <h3>Actions</h3><ul class="menu"><li><a href="\(escape(row.url))" target="_blank" rel="noopener noreferrer">Open on GitHub<span>↗</span></a></li>\(menu.joined())</ul>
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

    private static func progressControls(_ group: BatchPulls, flag: String? = nil, redacted: Bool) -> String {
        guard let progress = group.progress else { return "" }
        let account = "<input type=\"hidden\" name=\"batchAccount\" value=\"\(escape(group.account))\">"
        guard let flag else {
            if let date = progress.confirmedAt { return "Full rollout confirmed \(escape(date.formatted()))" }
            return batchForm(progress.revision, "confirmRollout", key: group.batch.uuidString,
                             controls: account + "<button>Confirm full rollout</button>")
        }
        let name = escape(Redactor.text(flag, redacted))
        let status = progress.percentages[flag].map { "Last reported: \($0)%" } ?? "Not reported"
        let form = batchForm(progress.revision, "recordRollout", key: group.batch.uuidString, controls: """
        \(account)
        <input type="hidden" name="flag" value="\(escape(flag))">
        <span>\(status)</span>
        <label><input name="percentage" type="number" inputmode="decimal" min="0" max="100" step="any" required aria-label="Percentage for \(name)"> %</label>
        <button aria-label="Save percentage for \(name)">Save</button>
        """)
        return "<div class=\"progress\">\(form)</div>"
    }

    static func batchForm(_ revision: UUID, _ command: String, key: String = "", batch: UUID? = nil,
                                  controls: String) -> String {
        """
        <form class="act" method="post" action="/menu">
        <input type="hidden" name="revision" value="\(revision)">
        <input type="hidden" name="key" value="\(escape(key))">
        <input type="hidden" name="cmd" value="\(command)">
        \(batch.map { "<input type=\"hidden\" name=\"batch\" value=\"\($0)\">" } ?? "")
        \(controls)</form>
        """
    }

    private static func batchName(_ redacted: Bool, value: String = "") -> String {
        """
        <input type="\(redacted ? "password" : "text")" name="name" aria-label="Batch name" placeholder="Batch name" required maxlength="120" value="\(redacted ? "" : escape(value))">
        """
    }

    private static func batchButton(_ key: String, _ command: String, _ label: String, _ classes: String,
                                    _ options: WebBatchOptions?) -> String {
        guard let options else { return "<span class=\"\(classes)\">\(label)</span>" }
        let adding = command == "batchForRollout"
        if !adding || options.choices.count == 1 {
            return batchForm(options.revision, command, key: key, batch: adding ? options.choices.first?.id : nil,
                             controls: "<button class=\"\(classes)\">\(label)</button>")
        }
        let choices = options.choices.map { "<option value=\"\($0.id)\">\(escape($0.name))</option>" }.joined()
        let picker = choices.isEmpty ? "" : batchForm(options.revision, command, key: key, controls:
            "<select name=\"batch\" aria-label=\"Batch\">\(choices)</select><button>Add to Batch</button>")
        return """
        <button type="button" class="\(classes)" data-batch-picker aria-haspopup="dialog">\(label)</button>
        <dialog class="batch-picker" aria-label="Batch for Rollout">
        <h2>Batch \(escape(Redactor.text(key, options.redacted))) for Rollout</h2>
        \(picker)
        \(batchForm(options.revision, command, key: key, controls: batchName(options.redacted) + "<button>Create Batch</button>"))
        <form method="dialog"><button>Cancel</button></form></dialog>
        """
    }

    private static func watchHeader(_ batch: RolloutSection, redacted: Bool) -> String {
        guard !batch.watchControls.isEmpty else { return "" }
        let controls = batch.watchControls.map { action in
            "<button type=\"submit\" name=\"action\" value=\"\(action.rawValue)\">\(action.buttonTitle)</button>"
        }.joined()
        let attention = batch.watch?.needsAttention == true ? " attention" : ""
        var html = """
        <section class="watch\(attention)"><form class="act" method="post" action="/watch">
        <h3>Watch</h3>
        <input type="hidden" name="batchAccount" value="\(escape(batch.group.account))">
        <input type="hidden" name="batchID" value="\(batch.id)">\(controls)</form>
        """
        if let watch = batch.watch {
            html += "<p>\(escape(watch.coverage))</p>"
            if let failure = watch.failure {
                html += "<p class=\"gap\">Watch check failed: \(escape(Redactor.text(failure, redacted)))</p>"
            }
            for result in watch.report?.findings ?? [] {
                let style = result.quiet ? "quiet" : result.productionProblem ? "problem" : "gap"
                html += "<article class=\"\(style)\"><b>\(result.watchLabel) · \(escape(Redactor.text(result.affected, redacted)))</b>"
                if !redacted {
                    html += "<p>Checked: \(escape(result.checked))</p><p>\(escape(result.detail))</p>"
                    for gap in result.gaps { html += "<p>Gap: \(escape(gap))</p>" }
                    for url in result.evidenceURLs {
                        let link = escape(url.absoluteString)
                        html += "<p><a href=\"\(link)\" target=\"_blank\" rel=\"noopener noreferrer\">\(link)</a></p>"
                    }
                }
                html += "</article>"
            }
        }
        return html + "</section>"
    }

    private static func checklist(_ snapshot: RolloutSnapshot, redacted: Bool) -> String {
        func text(_ value: String) -> String { escape(Redactor.text(value, redacted)) }
        func link(_ key: String, pull: Bool = false) -> String {
            guard let url = RolloutLink(id: key, pull: pull).url else { return text(key) }
            return "<a href=\"\(escape(url.absoluteString))\" target=\"_blank\" rel=\"noopener noreferrer\">\(text(key))</a>"
        }
        let revision = snapshot.revision
        let create = batchForm(revision, "createBatch", controls: batchName(redacted) + "<button>Create Batch</button>")
        let editor = "<details class=\"batch-controls\"><summary>New Batch</summary>\(create)</details>"
        guard !snapshot.sections.isEmpty else {
            return editor + "<p class=\"empty\">No active batches. Choose Batch for Rollout on an issue on the board.</p>"
        }
        let items = snapshot.sections.map { section in
            let rename = batchForm(revision, "renameBatch", batch: section.id,
                                   controls: batchName(redacted, value: section.name) + "<button>Rename Batch</button>")
            let close = batchForm(revision, "closeBatch", batch: section.id, controls: "<button>Close Batch</button>")
            let flags = section.flags.map { flag in
                let shared = flag.shared.isEmpty ? "" : " <strong>Also in: \(flag.shared.map(text).joined(separator: ", "))</strong>"
                let reports = flag.reports.map { report in
                    let issues = report.issues.map { link($0) }.joined(separator: ", ")
                    return "<p>\(link(report.id, pull: true))\(issues.isEmpty ? "" : " for " + issues)</p>"
                }.joined()
                let editor = progressControls(section.group, flag: flag.id, redacted: redacted)
                return "<h3><code>\(text(flag.id))</code>\(shared)</h3>\(editor)\(reports)"
            }.joined()
            let choices = snapshot.sections.filter { $0.id != section.id }.map {
                "<option value=\"\($0.id)\">\(text($0.name))</option>"
            }.joined()
            let members = section.rows.map { row in
                let status = row.reports.isEmpty ? "<p>No verified merges</p>" : row.exceptions.map {
                    "<p>\(link($0.id, pull: true)): \($0.flags == nil ? "Flags not reported" : "No flags needed")</p>"
                }.joined()
                let move = choices.isEmpty ? "" : batchForm(revision, "moveBatch", key: row.id, batch: section.id, controls:
                    "<select name=\"target\" aria-label=\"Destination for \(text(row.id))\">\(choices)</select><button aria-label=\"Move \(text(row.id))\">Move</button>")
                let remove = batchForm(revision, "unbatchForRollout", key: row.id, batch: section.id, controls:
                    "<button aria-label=\"Remove from Batch: \(text(row.id))\">Remove from Batch</button>")
                return """
                <div class="member">\(link(row.id)) \(escape(Redactor.title(row.title, redacted)))\(status)
                \(row.verified ? "" : "<p class=\"notice\">Couldn't verify issue</p>")
                \(move)\(remove)</div>
                """
            }.joined()
            return """
            <li><section><h2>\(text(section.name))</h2>
            \(watchHeader(section, redacted: redacted))
            <details><summary>Manage \(text(section.name))</summary>\(rename)
            <p>Closing releases the issues without closing them on GitHub.</p>\(close)</details>
            \(progressControls(section.group, redacted: redacted))
            \(flags)\(pullControls(section.group, revision: revision, redacted: redacted))
            \(section.rows.isEmpty ? "<p>No issues batched</p>" : members)</section></li>
            """
        }.joined()
        return editor + "<ul class=\"rollout\" role=\"list\">\(items)</ul>"
    }

    private static let showAll = """
    <form class="act" method="post" action="/repositories"><input type="hidden" name="show" value="all"><button>Show All</button></form>
    """

    private static func repositoryMenu(_ repositories: [BoardRepository], tab: BoardTab?, redacted: Bool) -> String {
        let settings = tab.map { tab in
            """
            <form method="post" action="/tabs"><input type="hidden" name="op" value="include">
            <input type="hidden" name="include" value="\(tab.includeNew ? "0" : "1")">
            <button aria-pressed="\(tab.includeNew)">Include new repositories</button></form>
            <form class="tab-editor" method="post" action="/tabs"><input type="hidden" name="op" value="rename">
            <input type="\(redacted ? "password" : "text")" name="name" aria-label="Tab name" value="\(redacted ? "" : escape(tab.name))" required maxlength="120">
            <button>Rename Tab</button></form>
            <form method="post" action="/tabs"><input type="hidden" name="op" value="remove"><button>Remove Tab</button></form>
            """
        } ?? ""
        let filtered = repositories.contains { !$0.visible }
        let options = repositories.map { repo in
            """
            <form method="post" action="/repositories">
            <input type="hidden" name="repo" value="\(escape(repo.name))">
            <input type="hidden" name="visible" value="\(repo.visible ? "0" : "1")">
            <button aria-pressed="\(repo.visible)">\(escape(repo.name))</button></form>
            """
        }.joined()
        return """
        <details class="repos\(filtered ? " filtered" : "")"><summary>\(filtered ? "Repos (filtered)" : "Repos")</summary>
        <div><p>Hiding repositories doesn’t pause Auto.</p>\(settings)\(showAll)\(options)</div></details>
        """
    }

    static func list(_ rows: [BoardEntry<WebRow>], repositories: [BoardRepository], auto: Bool = false, autoOnAllowed: Bool = true, pool: (inUse: Int, total: Int, queued: Int)? = nil, notice: String? = nil,
                     rollout: RolloutSnapshot? = nil, showingRollout: Bool = false, boardTabs: [BoardTab] = [],
                     tabID: UUID? = nil, unreadOnly: Bool = false, hideRequested: Bool = false, redacted: Bool = false) -> String {
        let selected = showingRollout && rollout != nil
        let current = " aria-current=\"page\""
        let active = boardTabs.first { $0.id == tabID }
        let custom = boardTabs.map { tab in
            "<a href=\"/?tab=\(tab.id)\"\(!selected && active?.id == tab.id ? current : "")>\(escape(Redactor.text(tab.name, redacted)))</a>"
        }.joined()
        let batch = rollout == nil ? "" : "<a href=\"\(escape(tabPath("/?rollout=1", active?.id)))\"\(selected ? current : "")>Rollout</a>"
        let tabs = """
        <nav class="tabs" aria-label="View"><section><a href="/"\(!selected && active == nil ? current : "")>Board</a>\(custom)\(batch)</section>
        <details><summary aria-label="New Board Tab">+</summary>
        <form class="tab-editor" method="post" action="\(tabPath("/tabs", active?.id))">
        <input type="hidden" name="op" value="create">
        <input type="\(redacted ? "password" : "text")" name="name" aria-label="Tab name" placeholder="Tab name" required maxlength="120">
        <label><input type="checkbox" name="include" value="1"\((active?.includeNew ?? true) ? " checked" : "")> Include new repositories</label>
        <button>Create Tab</button></form></details></nav>
        """
        let filters = [("unread", "Unread only", unreadOnly), ("hideRequested", "Hide Requested", hideRequested)]
        func filterControls(turnOff: Bool) -> String {
            filters.map { field, label, enabled in
                if turnOff && !enabled { return "" }
                let button = turnOff ? "<button>Turn off \(label)</button>"
                    : "<button class=\"\(field)\" aria-pressed=\"\(enabled)\">\(label)</button>"
                return """
                <form class="act" method="post" action="/repositories">
                <input type="hidden" name="\(field)" value="\(enabled ? "0" : "1")">
                \(button)</form>
                """
            }.joined()
        }
        let controls = selected ? "" : autoControl(auto: auto, onAllowed: autoOnAllowed) + poolHTML(pool)
            + "<div class=\"board-filters\">" + repositoryMenu(repositories, tab: active, redacted: redacted)
            + filterControls(turnOff: false) + "</div>"
        let empty: String
        if repositories.isEmpty {
            empty = "<p>Nothing open</p>"
        } else if (unreadOnly || hideRequested) && repositories.contains(where: \.visible) {
            let message = hideRequested ? "No items match these filters" : "No unread items in visible repositories"
            empty = "<p>\(message)</p>" + filterControls(turnOff: true)
        } else {
            empty = "<p>All repositories hidden</p>\(showAll)"
        }
        let focusedRow = rows.first {
            if case .item(let row, _) = $0.content { return row.focused }
            return false
        }
        let ancestors = focusedRow.map { BoardEntry<WebRow>.ancestors(of: $0.id, in: rows) } ?? []
        let items = rows.map { entry -> String in
            let containsFocus = ancestors.contains(entry.id)
            let hint = containsFocus ? ", contains Copilot Focus" : ""
            let dot = containsFocus ? #"<span class="focus-inside" title="Contains Copilot Focus"></span>"# : ""
            let depth = "data-depth=\"\(entry.depth)\" style=\"--depth:\(entry.depth)\""
            let row: WebRow
            let childCount: Int
            switch entry.content {
            case .heading(let title):
                return """
                <li class="group-heading" \(depth)><button type="button" class="disclosure" data-group="collapsed:\(escape(entry.id))" aria-expanded="true" aria-label="\(escape(title))\(hint)">\(dot)</button>\
                <span role="heading" aria-level="\(entry.depth + 2)">\(escape(title))</span></li>
                """
            case .item(let item, let count):
                row = item
                childCount = count
            }
            let dimClass = row.pill?.tint.rgb == nil ? "dim" : "dim-content"
            let classes = [row.needsYou ? "you" : nil, row.focused ? "focus" : nil, row.priority == "blocked" ? dimClass : nil].compactMap { $0 }.joined(separator: " ")
            let lanes = row.lanes.map { " · \(escape($0))" }.joined()
            let shipping = row.mergeOffer.map(mergeButton)
                ?? row.queueLabel.map { "<span class=\"pill queue\">\(escape($0))</span>" } ?? ""
            let disclosure = childCount == 0 ? "" : """
            <button type="button" class="disclosure" data-group="collapsed:\(escape(row.key))" aria-expanded="true" aria-label="\(childCount) items under #\(row.number)\(hint)">\(dot)</button>
            """
            return """
            <li id="\(anchor(row.key))" class="\(classes)" \(depth)><div class="emoji">\(escape(row.emoji))\(disclosure)</div><div class="main">\
            <a class="title" href="\(escape(row.url))" target="_blank" rel="noopener noreferrer"><span class="num \(row.isIssue ? "issue" : "pr")">#\(row.number)</span>\(escape(row.title))</a>\
            <div class="meta">\(row.focused ? "Copilot Focus · " : "")\(escape(row.repo))\(row.isIssue ? " · issue" : "")\(row.priority == "normal" ? "" : " · \(escape(row.priority))")\(lanes)</div></div>\
            <div class="pillcell">\(shipping)\(row.pill.map { pillCell($0, key: row.key, url: row.url, batches: row.batchOptions) } ?? "")</div>\
            <a class="more" href="/actions?key=\(query(row.key))" aria-label="More for #\(row.number)">⋯</a></li>
            """
        }.joined(separator: "\n")
        let board = """
        \(rows.isEmpty ? "<div class=\"board-empty\">\(empty)</div>" : "")
        <ul class="board">\(items)</ul>
        """
        // Open tabs replace only the body on refresh, including after an app update.
        return """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover"><meta name="apple-mobile-web-app-capable" content="yes"><meta name="apple-mobile-web-app-status-bar-style" content="black-translucent"><meta name="apple-mobile-web-app-title" content="Pull List"><meta name="theme-color" content="Canvas"><noscript><meta http-equiv="refresh" content="\(AppState.boardRefreshSeconds)"></noscript><link rel="icon" type="image/svg+xml" href="/logo.svg">\(WebLogo.touchIconLink)<title>Pull List</title></head><body>
        \(style)\(pillStyle)
        <header class="board-header"><h1><img class="logo" src="/logo.svg" alt="">Pull List</h1>\(inTab(controls, active?.id))</header>\(tabs)
        <div id="ptr" aria-live="polite"></div>
        \(notice.map { "<p class=\"notice\">\(escape($0))</p>" } ?? "")<main>
        \(inTab(selected ? rollout.map { checklist($0, redacted: redacted) } ?? "" : board, active?.id))</main><script src="/app.js"></script></body></html>
        """
    }
}
