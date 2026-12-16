import Testing
@testable import PullListCore

@Test func mostSpecificScopeWinsRegardlessOfOrder() throws {
    let scopes = try ["*", "Team", "team/api"].map { try #require(RepositoryScope(rawValue: $0)) }
    #expect(RepositoryScope.bestMatch(for: "TEAM/API", in: scopes, scope: \.self) == scopes[2])
    #expect(RepositoryScope.bestMatch(for: "team/docs", in: scopes, scope: \.self) == scopes[1])
    #expect(RepositoryScope.bestMatch(for: "other/api", in: scopes, scope: \.self) == scopes[0])
    #expect(RepositoryScope.bestMatch(for: "other/api", in: Array(scopes.dropFirst()), scope: \.self) == nil)
}

@Test func invalidScopeDoesNotFallBackToAllRepositories() throws {
    let all = try #require(RepositoryScope(rawValue: "*"))
    for malformed in ["", "team/", "team/..", "team/repo/subdir", "team name/repo"] {
        #expect(RepositoryScope(rawValue: malformed) == nil)
        #expect(RepositoryScope.bestMatch(for: malformed, in: [all], scope: \.self) == nil)
    }
}
