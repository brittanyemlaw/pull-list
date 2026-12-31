import Foundation
import Security

public enum Auth {
    static let clientID = "Ov23ct5ebFlfpsfHfHaK"
    static let scopes = "repo read:org"
    private static let service = "com.emlawsoftware.pulllist"
    private static let account = "github"

    public static func token() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8), !value.isEmpty
        else { return nil }
        return value
    }

    static func store(_ token: String) throws {
        signOut()
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrLabel as String: "Pull List GitHub sign-in",
            kSecValueData as String: Data(token.utf8),
        ]
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw GitHubError(message: "couldn't save your sign-in to the keychain (\(status))")
        }
    }

    static func signOut() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    struct DeviceCode: Decodable, Sendable {
        let device_code: String
        let user_code: String
        let verification_uri: String
        let expires_in: Int
        let interval: Int
    }

    static func startDeviceFlow() async throws -> DeviceCode {
        let data = try await post("https://github.com/login/device/code", ["client_id": clientID, "scope": scopes])
        if let code = try? JSONDecoder().decode(DeviceCode.self, from: data) { return code }
        throw GitHubError(message: oauthError(data) ?? "github didn't start sign-in")
    }

    static func waitForToken(_ code: DeviceCode) async throws -> String {
        var interval = max(code.interval, 5)
        let deadline = Date().addingTimeInterval(TimeInterval(code.expires_in))
        while Date() < deadline {
            try await Task.sleep(for: .seconds(interval))
            let data = try await post("https://github.com/login/oauth/access_token", [
                "client_id": clientID,
                "device_code": code.device_code,
                "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
            ])
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            if let token = json["access_token"] as? String, !token.isEmpty { return token }
            switch json["error"] as? String {
            case "authorization_pending": continue
            case "slow_down": interval += 5
            case "access_denied": throw GitHubError(message: "sign-in was cancelled on github")
            case "expired_token": throw GitHubError(message: "the sign-in code expired. try again")
            default: throw GitHubError(message: oauthError(data) ?? "sign-in failed")
            }
        }
        throw GitHubError(message: "the sign-in code expired. try again")
    }

    static let tokenURL = URL(string: "https://github.com/settings/tokens/new?scopes=repo,read:org&description=Pull%20List")!

    static func validate(_ token: String) async throws -> String {
        let data: Data
        do {
            data = try await API.rest("GET", "user", token: token)
        } catch is SignedOut {
            throw GitHubError(message: "github didn't accept that token")
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard let login = json?["login"] as? String else { throw GitHubError(message: "github didn't accept that token") }
        return login
    }

    private static func post(_ url: String, _ fields: [String: String]) async throws -> Data {
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var components = URLComponents()
        components.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
        request.httpBody = components.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B")
            .data(using: .utf8)
        let (data, _) = try await URLSession.shared.data(for: request)
        return data
    }

    private static func oauthError(_ data: Data) -> String? {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return (json?["error_description"] as? String) ?? (json?["error"] as? String)
    }
}

struct SignedOut: LocalizedError {
    var errorDescription: String? { "you're signed out of github" }
}

final class RateBudget: @unchecked Sendable {
    static let shared = RateBudget()
    private let lock = NSLock()
    private var buckets: [String: (remaining: Int, limit: Int, reset: Date)] = [:]

    func record(_ response: HTTPURLResponse) {
        guard let resource = response.value(forHTTPHeaderField: "X-RateLimit-Resource"),
              let remaining = response.value(forHTTPHeaderField: "X-RateLimit-Remaining").flatMap(Int.init),
              let limit = response.value(forHTTPHeaderField: "X-RateLimit-Limit").flatMap(Int.init),
              let reset = response.value(forHTTPHeaderField: "X-RateLimit-Reset").flatMap(TimeInterval.init)
        else { return }
        lock.lock(); defer { lock.unlock() }
        buckets[resource] = (remaining, limit, Date(timeIntervalSince1970: reset))
    }

    func nextRefreshDelay(normal: TimeInterval) -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        var delay = normal
        for bucket in buckets.values where bucket.reset > now {
            if bucket.remaining < 200 {
                delay = max(delay, bucket.reset.timeIntervalSince(now) + 5)
            } else if bucket.remaining < 1000 {
                delay = max(delay, 300)
            }
        }
        return delay
    }
}

enum API {
    private static let base = "https://api.github.com"

    static func graphql(_ query: String, variables: [String: Any]) async throws -> (data: Data, warnings: [String]) {
        let body = try JSONSerialization.data(withJSONObject: ["query": query, "variables": variables])
        for attempt in 1...2 {
            let data = try await send("POST", "/graphql", body: body)
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            let messages = (json["errors"] as? [[String: Any]] ?? []).compactMap { $0["message"] as? String }
            if json["data"] != nil, !(json["data"] is NSNull) { return (data, messages) }
            if let message = messages.first { throw GitHubError(message: message) }
            // An empty or non-JSON reply is usually a gateway hiccup; try once more before reporting it.
            if attempt == 2 {
                let snippet = String(decoding: data.prefix(120), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                throw GitHubError(message: "github returned an empty reply twice" + (snippet.isEmpty ? "" : ": \(snippet)"))
            }
            try? await Task.sleep(for: .seconds(2))
        }
        throw GitHubError(message: "github returned no data")
    }

    static func rest(
        _ method: String,
        _ path: String,
        json: [String: Any]? = nil,
        token: String? = nil,
        version: String = "2022-11-28"
    ) async throws -> Data {
        let body = try json.map { try JSONSerialization.data(withJSONObject: $0) }
        return try await send(method, path, body: body, token: token, version: version)
    }

    private static func request(
        _ method: String,
        _ path: String,
        body: Data?,
        token override: String? = nil,
        version: String = "2022-11-28"
    ) throws -> URLRequest {
        guard let token = override ?? Auth.token() else { throw SignedOut() }
        var request = URLRequest(url: URL(string: base + (path.hasPrefix("/") ? path : "/" + path))!)
        request.httpMethod = method
        request.timeoutInterval = 60
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue(version, forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("PullList", forHTTPHeaderField: "User-Agent")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    static func jobLogTail(repo: String, job: Int) async throws -> Data {
        var request = try request("GET", "repos/\(repo)/actions/jobs/\(job)/logs", body: nil)
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        // Job logs can be hundreds of MB. Keep only the end in memory.
        let (url, response) = try await URLSession.shared.download(for: request)
        defer { try? FileManager.default.removeItem(at: url) }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw GitHubError(message: "job log unavailable (HTTP \(status))") }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        try file.seek(toOffset: size - min(size, 65_536))
        return try file.readToEnd() ?? Data()
    }

    private static func send(
        _ method: String,
        _ path: String,
        body: Data?,
        token: String? = nil,
        version: String = "2022-11-28"
    ) async throws -> Data {
        let request = try request(method, path, body: body, token: token, version: version)
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse { RateBudget.shared.record(http) }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 { throw SignedOut() }
        guard (200..<300).contains(status) else {
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let message = (json?["message"] as? String) ?? HTTPURLResponse.localizedString(forStatusCode: status)
            throw GitHubError(message: "\(message) (HTTP \(status))")
        }
        return data
    }
}
