import Foundation
import Testing
@testable import PullListCore

@MainActor
@Test func extraReposUseTheMostSpecificListForEachAgent() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("global/docs", forKey: "agent.plan.extraRepos")
    defaults.set(["team": "team/docs", "team/api": "other/api", "team/web": ""], forKey: AgentDispatch.repoOverridesKey(.plan))
    defaults.set("build/tools", forKey: AgentDispatch.reposKey(.build))
    defaults.set(["team": "design/docs"], forKey: AgentDispatch.repoOverridesKey(.adr))
    defaults.set("global/docs", forKey: AgentDispatch.reposKey(.chat))

    #expect(AgentDispatch.extraRepos(for: .plan, repo: "Team/API", defaults: defaults) == ["other/api"])
    #expect(AgentDispatch.extraRepos(for: .plan, repo: "TEAM/db", defaults: defaults) == ["team/docs"])
    #expect(AgentDispatch.extraRepos(for: .plan, repo: "team/web", defaults: defaults).isEmpty)
    #expect(AgentDispatch.extraRepos(for: .plan, repo: "other/api", defaults: defaults) == ["global/docs"])
    #expect(AgentDispatch.extraRepos(for: .build, repo: "team/api", defaults: defaults) == ["build/tools"])
    #expect(AgentDispatch.extraRepos(for: .adr, repo: "team/api", defaults: defaults) == ["design/docs"])
    #expect(AgentDispatch.extraRepos(for: .chat, repo: "team/api", defaults: defaults).isEmpty)
}

@MainActor
@Test func extraReposKeepDistinctOwnersAndSkipInvalidAndDuplicateEntries() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let text = "Team/API, Other/api other/API\nteam/docs, nope, team/.. team/api/sub"
    defaults.set(text, forKey: AgentDispatch.reposKey(.plan))
    #expect(AgentDispatch.extraRepos(for: .plan, repo: "team/api", defaults: defaults) == ["Other/api", "team/docs"])
    #expect(ExtraRepositories(text).invalid == ["nope", "team/..", "team/api/sub"])
    #expect(AgentDispatch.extraRepos(for: .plan, repo: "team", defaults: defaults).isEmpty)
}
