import Foundation

extension GitHubClient {
    struct IssueWriter {
        private let token: String

        init(account: String) async throws {
            guard let token = Auth.token() else { throw SignedOut() }
            struct Viewer: Decodable { let node_id: String }
            let data = try await API.rest("GET", "user", token: token)
            guard try JSONDecoder().decode(Viewer.self, from: data).node_id == account else {
                throw GitHubError(message: "GitHub account changed. Refresh the rollout.")
            }
            self.token = token
        }

        func lookup(_ key: String) async throws -> BatchIssue {
            let data = try await API.rest("GET", batchIssuePath(key), token: token)
            return try batchIssueResponse(data, key: key)
        }

        func close(_ key: String) async throws {
            guard Auth.token() == token else { throw SignedOut() }
            let data = try await API.rest("PATCH", batchIssuePath(key), json: ["state": "closed"], token: token)
            guard try batchIssueResponse(data, key: key) == .closed else {
                throw GitHubError(message: "GitHub still reports \(key) as open.")
            }
        }
    }
}

struct RolloutIssue: Codable, Equatable, Sendable {
    let key: String
    let title: String

    @MainActor
    func closeIfOpen(lookup: (String) async throws -> GitHubClient.BatchIssue,
                     close: (String) async throws -> Void, stillEligible: () -> Bool) async throws {
        guard case .open(let currentTitle) = try await lookup(key) else { return }
        try Task.checkCancellation()
        guard currentTitle == title, stillEligible() else {
            throw GitHubError(message: "Rollout or issue changed. Preview the issues again.")
        }
        do {
            try await close(key)
        } catch is SignedOut {
            throw SignedOut()
        } catch {
            // GitHub may have applied the write before the connection failed.
            let writeError = error
            guard try await lookup(key) == .closed else { throw writeError }
        }
    }
}
