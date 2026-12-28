import Foundation

/// Settings apply to one repository, its owner, or everyone, in that order.
struct RepositoryScope: RawRepresentable, Hashable, Codable, Sendable {
    let rawValue: String

    init?(rawValue: String) {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard value == "*" || value.wholeMatch(of: /[a-z0-9][a-z0-9-]*(?:\/[a-z0-9_.-]+)?/) != nil else { return nil }
        guard !value.hasSuffix("/."), !value.hasSuffix("/..") else { return nil }
        self.rawValue = value
    }

    init?(repository: String) {
        self.init(rawValue: repository)
        guard rawValue.contains("/"), !rawValue.hasSuffix("/.git"), rawValue == repository.lowercased() else { return nil }
    }

    var repositoryOwner: String? {
        guard let separator = rawValue.firstIndex(of: "/") else { return nil }
        return String(rawValue[..<separator])
    }

    static func bestMatch<T>(for repo: String, in rules: [T], scope: KeyPath<T, RepositoryScope>) -> T? {
        guard let target = RepositoryScope(rawValue: repo), target.repositoryOwner != nil else { return nil }
        return target.bestMatch(in: rules, scope: scope)
    }

    func bestMatch<T>(in rules: [T], scope: KeyPath<T, RepositoryScope>) -> T? {
        for key in [rawValue, repositoryOwner, "*"].compactMap({ $0 }) {
            if let rule = rules.first(where: { $0[keyPath: scope].rawValue == key }) { return rule }
        }
        return nil
    }
}
