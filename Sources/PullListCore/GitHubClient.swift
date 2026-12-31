import Foundation

/// GraphQL null is a valid answer for some fields. An omitted field isn't.
@propertyWrapper
struct Reported<Value: Decodable>: Decodable {
    let wrappedValue: Value?
    let projectedValue: Bool

    init(from decoder: Decoder) throws {
        wrappedValue = try decoder.singleValueContainer().decode(Value?.self)
        projectedValue = true
    }

    init(_ value: Value?, present: Bool) {
        wrappedValue = value
        projectedValue = present
    }
}

extension KeyedDecodingContainer {
    func decode<T>(_ type: Reported<T>.Type, forKey key: Key) throws -> Reported<T> {
        try Reported(decodeIfPresent(T.self, forKey: key), present: contains(key))
    }
}

struct GitHubError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum GitHubClient {
    private static let issueQuery = """
    query($q: String!, $first: Int!, $after: String) {
      viewer { id login }
      results: search(query: $q, type: ISSUE, first: $first, after: $after) {
        issueCount
        pageInfo { hasNextPage endCursor }
        nodes { ...issueFields }
      }
    }
    """ + issueFragment

    private static let childIssueQuery = """
    query($ids: [ID!]!) {
      results: nodes(ids: $ids) { ...issueFields }
    }
    """ + issueFragment

    private static let issueFragment = """
    fragment issueFields on Issue {
      id
      number
      state
      title
      url
      updatedAt
      body
      issueType { name }
      repository { nameWithOwner defaultBranchRef { name } }
      subIssuesSummary { total completed }
      parent { id parent { id parent { id } } }
      subIssues(first: 30) { nodes {
        id number title state stateReason updatedAt
        assignees(first: 10) { nodes { login } }
        comments { totalCount }
      } }
      comments(last: 25) { nodes { createdAt author { login __typename } } }
      timelineItems(last: 40, itemTypes: [CONNECTED_EVENT, CROSS_REFERENCED_EVENT]) {
        nodes {
          __typename
          ... on ConnectedEvent { subject { __typename ... on PullRequest { id state } } }
          ... on CrossReferencedEvent { source { __typename ... on PullRequest { id state } } }
        }
      }
    }
    """

    private static let query = """
    query($q: String!, $first: Int!, $after: String) {
      viewer { id login }
      results: search(query: $q, type: ISSUE, first: $first, after: $after) {
        issueCount
        pageInfo { hasNextPage endCursor }
        nodes { ...prFields }
      }
    }
    """ + pullFragment

    private static let pullFragment = """
    fragment prFields on PullRequest {
      id
      author { login }
      state
      number
      title
      url
      isDraft
      updatedAt
      repository {
        nameWithOwner viewerPermission viewerDefaultMergeMethod
        mergeCommitAllowed squashMergeAllowed rebaseMergeAllowed
      }
      isMergeQueueEnabled
      reviewDecision
      mergeable
      mergeStateStatus
      headRefOid
      baseRefOid
      headRefName
      isCrossRepository
      mergeQueueEntry { state position }
      baseRef {
        name
        branchProtectionRule { requiresApprovingReviews requiresStatusChecks requiredStatusCheckContexts requiresLinearHistory }
        refUpdateRule { requiredApprovingReviewCount requiresCodeOwnerReviews requiredStatusCheckContexts requiresLinearHistory }
        rules(first: 100) {
          pageInfo { hasNextPage }
          nodes { type parameters { ... on PullRequestParameters { allowedMergeMethods } } }
        }
      }
      reviewRequests(first: 25) {
        nodes { requestedReviewer { __typename ... on User { login } ... on Bot { login } } }
      }
      reviewThreads(first: 50) { ...reviewThreadPage }
      reviews(last: 25) {
        nodes { state submittedAt body author { login __typename } }
      }
      comments(last: 25) {
        nodes { createdAt author { login __typename } }
      }
      recent: commits(last: 30) {
        nodes { commit { committedDate messageHeadline parents { totalCount } } }
      }
      commits(last: 1) {
        nodes { commit {
          committedDate
          status { contexts { id context state targetUrl } }
          statusCheckRollup { state
            head: contexts(first: 100) { totalCount nodes {
              __typename
              ... on CheckRun { id name status conclusion }
              ... on StatusContext { id context state }
            } }
            tail: contexts(last: 100) { nodes {
              __typename
              ... on CheckRun { id name status conclusion }
              ... on StatusContext { id context state }
            } }
          } } }
      }
    }
    """ + reviewThreadFragment

    private static let reviewThreadsQuery = """
    query($id: ID!, $after: String!) {
      node(id: $id) { ... on PullRequest {
        reviewThreads(first: 50, after: $after) { ...reviewThreadPage }
      } }
    }
    """ + reviewThreadFragment

    private static let reviewThreadFragment = """
    fragment reviewThreadPage on PullRequestReviewThreadConnection {
      pageInfo { hasNextPage endCursor }
      nodes {
        id isResolved
        comments(first: 10) {
          pageInfo { hasNextPage endCursor }
          nodes { id createdAt lastEditedAt body author { login __typename } }
        }
      }
    }
    """

    struct Fetched {
        let account: String?
        let items: [WorkItem]
        let details: [String: IssueDetail]
        let warnings: [String]
    }

    private static func absorb(_ nodes: [Response.Node?], as relation: Relation?, viewer: String?, lanes: [LaneSpec],
                               into byID: inout [String: Partial], completeAt: (Int) -> Bool) {
        for (index, result) in nodes.enumerated() {
            guard let node = result else { continue }
            guard let id = node.id, let number = node.number else { continue }
            if byID[id] != nil {
                if let relation { byID[id]?.relations.insert(relation) }
                continue
            }
            let rollup = node.commits?.nodes.first?.commit.statusCheckRollup
            let contextNodes = (rollup?.head?.nodes ?? []) + (rollup?.tail?.nodes ?? [])
            let contexts = contextNodes.compactMap { raw -> CheckContext? in
                guard let name = raw.name ?? raw.context else { return nil }
                return CheckContext(
                    name: name,
                    status: raw.status,
                    conclusion: raw.conclusion ?? raw.state,
                    url: nil, runID: raw.id
                )
            }
            let complete = completeAt(index)
            let statusContexts = (node.commits?.nodes.first?.commit.status?.contexts ?? [])
                .compactMap { raw -> CheckContext? in
                    guard let name = raw.context else { return nil }
                    return CheckContext(name: name, status: nil, conclusion: raw.state, url: raw.targetUrl, runID: raw.id)
                }
            var seenNames = Set<String>()
            let allContexts = (statusContexts + contexts).filter { seenNames.insert($0.name).inserted }
            var laneResults: [String: LaneResult] = [:]
            for spec in lanes {
                laneResults[spec.id] = ChecksSummary.lane(spec, allContexts)
            }
            let reviews = (node.reviews?.nodes ?? []).reversed().map {
                (login: $0.author?.login, state: $0.state, body: $0.body)
            }
            let pending = (node.reviewRequests?.nodes ?? []).map { $0.requestedReviewer?.login }
            let repo = node.repository?.nameWithOwner ?? ""

            byID[id] = Partial(
                id: id,
                number: number,
                title: node.title ?? "",
                repo: repo,
                url: node.url ?? "",
                isDraft: node.isDraft ?? true,
                updatedAt: node.updatedAt ?? .distantPast,
                review: node.reviewState(complete: complete),
                copilot: CopilotReview.classify(
                    submittedReviews: reviews,
                    pendingReviewers: pending,
                    threads: (node.reviewThreads?.nodes ?? []).map {
                        (login: $0.comments?.nodes.first?.author?.login, resolved: $0.isResolved ?? false)
                    }
                ),
                lastFeedbackAt: lastFeedback(on: node, viewer: viewer),
                humanFeedback: Set((node.reviewThreads?.nodes ?? []).compactMap(\.feedbackVersion)),
                reviewFeedback: Set((node.reviewThreads?.nodes ?? []).flatMap(\.feedbackVersions)),
                reviewThreadContext: node.reviewThreads?.context,
                mergeable: node.mergeable,
                mergeStateStatus: complete ? node.mergeStateStatus : nil,
                mergeOptions: complete ? node.mergeOptions : nil,
                lanes: laneResults,
                queueState: node.mergeQueueEntry?.state,
                queuePosition: node.mergeQueueEntry?.position,
                githubCheckState: rollup?.state,
                contextsTruncated: !complete || !node.hasCompleteChecks,
                headOid: node.headRefOid,
                baseOid: node.baseRefOid,
                headCommittedAt: lastCodeChange(on: node),
                copilotReviewedAt: (node.reviews?.nodes ?? [])
                    .filter { CopilotReview.isCopilot($0.author?.login) }
                    .compactMap(\.submittedAt).max(),
                contexts: allContexts,
                required: node.baseRef?.requiredChecks ?? [],
                branch: node.baseRef?.name,
                headRef: node.headRefName,
                isCrossRepository: node.isCrossRepository,
                relations: relation.map { [$0] } ?? []
            )
        }
    }

    static func mergeOffer(id: String, lanes: [LaneSpec]) async throws -> MergeOffer? {
        struct Result: Decodable {
            struct Payload: Decodable { let node: Response.Node? }
            let data: Payload
        }
        let result = try await API.graphql("query($id: ID!) { node(id: $id) { ...prFields } }" + pullFragment,
                                           variables: ["id": id])
        if let error = result.warnings.first { throw GitHubError(message: error) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard var node = try decoder.decode(Result.self, from: result.data).data.node,
              node.id == id, node.mergeOptions != nil else { return nil }
        let warnings = try await node.loadReviewThreads(request: API.graphql)
        if let error = warnings.first { throw GitHubError(message: error) }
        var pulls: [String: Partial] = [:]
        absorb([node], as: .authored, viewer: nil, lanes: lanes, into: &pulls) { _ in true }
        return await resolve(pulls, lanes: lanes, parents: [:]).first?.mergeOffer
    }

    static func mergeRecorded(_ offer: MergeOffer, action: MergeAction) async throws -> Bool {
        struct Result: Decodable {
            struct Pull: Decodable {
                let merged: Bool
                let isInMergeQueue: Bool
                let headRefOid: String
                let baseRefName: String
            }
            struct Payload: Decodable { let node: Pull? }
            let data: Payload
        }
        let reply = try await API.graphql("""
        query($id: ID!) {
          node(id: $id) { ... on PullRequest { merged isInMergeQueue headRefOid baseRefName } }
        }
        """, variables: ["id": offer.id])
        if let error = reply.warnings.first { throw GitHubError(message: error) }
        guard let pr = try JSONDecoder().decode(Result.self, from: reply.data).data.node,
              pr.headRefOid == offer.head, pr.baseRefName == offer.base else { return false }
        return pr.merged || (action == .queue && pr.isInMergeQueue)
    }

    static func submitMerge(_ offer: MergeOffer, action: MergeAction,
                            send: (String, [String: String]) async throws -> Data = {
                                try await API.rest("POST", "graphql", json: ["query": $0, "variables": ["input": $1]])
                            }) async throws {
        guard offer.actions.contains(action) else { throw GitHubError(message: "Merge method no longer available.") }
        var input = ["pullRequestId": offer.id, "expectedHeadOid": offer.head]
        let mutation: String
        if action == .queue {
            mutation = """
            mutation($input: EnqueuePullRequestInput!) {
              result: enqueuePullRequest(input: $input) { mergeQueueEntry { id pullRequest { id } } }
            }
            """
        } else {
            input["mergeMethod"] = action.rawValue
            mutation = """
            mutation($input: MergePullRequestInput!) {
              result: mergePullRequest(input: $input) { pullRequest { id merged } }
            }
            """
        }
        struct Reply: Decodable {
            struct Failure: Decodable { let message: String }
            struct Pull: Decodable { let id: String; let merged: Bool? }
            struct Entry: Decodable { let id: String; let pullRequest: Pull }
            struct Result: Decodable { let mergeQueueEntry: Entry?; let pullRequest: Pull? }
            struct Payload: Decodable { let result: Result? }
            let errors: [Failure]?
            let data: Payload?
        }
        // Writes must not use the empty-response retry in API.graphql.
        let data = try await send(mutation, input)
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        if let error = reply.errors?.first { throw GitHubError(message: error.message) }
        let result = reply.data?.result
        if action == .queue {
            if let entry = result?.mergeQueueEntry, !entry.id.isEmpty, entry.pullRequest.id == offer.id { return }
        } else if let pull = result?.pullRequest, pull.id == offer.id, pull.merged == true { return }
        throw GitHubError(message: "GitHub didn't confirm the merge request.")
    }

    typealias SearchRequest = (String, [String: Any]) async throws -> (data: Data, warnings: [String])

    private static let directQuery = """
    query($q: String!, $first: Int!, $after: String) {
      viewer { id login }
      results: search(query: $q, type: ISSUE, first: $first, after: $after) {
        issueCount
        pageInfo { hasNextPage endCursor }
        nodes { ... on PullRequest { id } }
      }
    }
    """

    static func incomingReviews(account: String?, manual: Set<String>, lanes: [LaneSpec],
                                request: SearchRequest = { try await graphqlWithRetry($0, variables: $1) }) async throws -> ReviewSnapshot {
        let filter = "is:open is:pr archived:false -author:@me "
        let incoming = try await search(filter: filter + "review-requested:@me", request: request)
        let direct = try await search(filter: filter + "user-review-requested:@me", query: directQuery,
                                      pageSize: 100, results: \Response.data.results, request: request)
        if let warning = (incoming.warnings + direct.warnings).first { throw GitHubError(message: warning) }
        let incomplete = GitHubError(message: "GitHub returned an incomplete review list. Try refreshing again.")
        guard let viewer = incoming.pages.first?.data.viewer, let id = viewer.id, let login = viewer.login,
              account == nil || account == id else { throw incomplete }
        func verified(_ pages: [Response]) throws -> [String: Response.Node] {
            var nodes: [String: Response.Node] = [:]
            for page in pages {
                guard page.data.viewer?.id == id, page.errors?.isEmpty != false else { throw incomplete }
                for node in page.data.results.nodes {
                    guard let node, let key = node.id else { throw incomplete }
                    nodes[key] = node
                }
            }
            guard pages.allSatisfy({ $0.data.results.issueCount == nodes.count }) else { throw incomplete }
            return nodes
        }
        var nodes = try verified(incoming.pages)
        let requested = Set(nodes.keys)
        let personal = Set(try verified(direct.pages).keys)
        guard personal.isSubset(of: requested) else { throw incomplete }
        var closed = Set<String>()
        for key in manual.subtracting(requested) {
            guard let node = try await reviewNode(account: id, variables: ["id": key], request: request) else { continue }
            guard node.id == key else { throw incomplete }
            if node.state == "CLOSED" || node.state == "MERGED" { closed.insert(key) }
            else { nodes[key] = node }
        }
        var pulls: [String: Partial] = [:]
        for node in nodes.values {
            guard node.state == "OPEN", node.number != nil, node.repository != nil, node.url != nil,
                  node.isDraft != nil, node.title != nil else { throw incomplete }
            if node.author?.login?.lowercased() == login.lowercased() { continue }
            absorb([node], as: nil, viewer: login, lanes: lanes, into: &pulls) { _ in true }
        }
        let items = await resolve(pulls, lanes: lanes, parents: [:], reviewAccount: id)
        return ReviewSnapshot(account: id, items: items, requested: requested, direct: personal, closed: closed)
    }

    private static func reviewNode(account: String, variables: [String: Any], request: SearchRequest) async throws -> Response.Node? {
        struct Result: Decodable {
            struct Payload: Decodable {
                struct Repo: Decodable { let pullRequest: Response.Node? }
                let viewer: Response.Viewer
                let repository: Repo?
                let node: Response.Node?
            }
            let data: Payload
            let errors: [Response.FieldError]?
        }
        let query = variables["id"] != nil
            ? "query($id: ID!) { viewer { id login } node(id: $id) { ...prFields } }"
            : """
              query($owner: String!, $name: String!, $number: Int!) {
                viewer { id login }
                repository(owner: $owner, name: $name) { pullRequest(number: $number) { ...prFields } }
              }
              """
        let response = try await request(query + pullFragment, variables)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let result = try decoder.decode(Result.self, from: response.data)
        let data = result.data
        guard data.viewer.id == account, let login = data.viewer.login else {
            throw GitHubError(message: "Couldn't verify the review account.")
        }
        let errors = result.errors ?? []
        if variables["id"] != nil, data.node == nil, !errors.isEmpty || response.warnings.isEmpty,
           errors.allSatisfy(\.unavailableNode) {
            return nil
        }
        if let warning = response.warnings.first { throw GitHubError(message: warning) }
        guard errors.isEmpty, var node = data.node ?? data.repository?.pullRequest,
              node.author?.login?.lowercased() != login.lowercased() else {
            throw GitHubError(message: "Couldn't verify another author's PR for this account.")
        }
        if node.state == "OPEN", let warning = try await node.loadReviewThreads(request: request).first {
            throw GitHubError(message: warning)
        }
        return node
    }

    static func reviewByURL(_ url: String, account: String, lanes: [LaneSpec],
                            request: SearchRequest = { try await graphqlWithRetry($0, variables: $1) }) async throws -> WorkItem {
        guard let link = PullLink(url.trimmingCharacters(in: .whitespacesAndNewlines)),
              let number = Int32(link.number) else {
            throw GitHubError(message: "Enter a GitHub PR URL like https://github.com/owner/repo/pull/123.")
        }
        guard let node = try await reviewNode(account: account, variables: [
            "owner": link.owner, "name": link.name, "number": Int(number)
        ], request: request) else { throw GitHubError(message: "Couldn't load that pull request.") }
        var pulls: [String: Partial] = [:]
        guard node.state == "OPEN", node.number == Int(number), node.id != nil, node.title != nil, node.isDraft != nil,
              let url = node.url, PullLink(url)?.key.lowercased() == link.key.lowercased(),
              node.repository?.nameWithOwner.lowercased() == "\(link.owner)/\(link.name)".lowercased() else {
            throw GitHubError(message: "Couldn't verify an open pull request at that URL.")
        }
        absorb([node], as: nil, viewer: nil, lanes: lanes, into: &pulls) { _ in true }
        guard let item = await resolve(pulls, lanes: lanes, parents: [:], reviewAccount: account).first else {
            throw GitHubError(message: "Couldn't load that pull request.")
        }
        return item
    }

    static func fetch(
        lanes: [LaneSpec] = [], hiddenIssueTypes: Set<String> = [],
        request: @Sendable (String, [String: Any]) async throws -> (data: Data, warnings: [String]) = {
            try await graphqlWithRetry($0, variables: $1)
        }
    ) async throws -> Fetched {
        async let authoredTask = search(filter: "is:open is:pr archived:false author:@me", request: request)
        async let assignedTask = search(filter: "is:open is:pr archived:false assignee:@me", request: request)
        async let issueTask = search(
            filter: "is:open is:issue archived:false assignee:@me", query: issueQuery,
            pageSize: 30, results: \IssueResponse.data.results, request: request
        )

        let authored = try await authoredTask
        let assigned = try await assignedTask
        let issueResponse = try await issueTask

        let viewer = authored.pages.first?.data.viewer?.login ?? issueResponse.pages.first?.data.viewer?.login
        let pages = authored.pages.map { ($0, Relation.authored) } + assigned.pages.map { ($0, Relation.assigned) }
        var byID: [String: Partial] = [:]
        for (page, relation) in pages {
            absorb(page.data.results.nodes, as: relation, viewer: viewer, lanes: lanes, into: &byID, completeAt: page.isComplete)
        }

        var seenIssues = Set<String>()
        let assignedNodes = issueResponse.pages.flatMap(\.data.results.nodes).compactMap { node -> Response.IssueNode? in
            guard let node, node.isOpen, let id = node.id, seenIssues.insert(id).inserted else { return nil }
            return node
        }
        let childNodes = try await childIssues(ids: childIDs(assignedNodes, viewer: viewer), request: request)
        // Expand assigned issues before filtering so their eligible children stay on the board.
        let issueRows = (assignedNodes.map { ($0, Relation.assigned) } + childNodes.map { ($0, Relation.subIssue) })
            .filter { $0.0.isOpen && !hiddenIssueTypes.contains($0.0.issueType?.name.lowercased() ?? "") }
        let issueNodes = issueRows.map(\.0)
        let issueIDs = Set(issueNodes.compactMap(\.id))
        let issues = issueRows
            .compactMap { node, relation -> WorkItem? in
                guard let id = node.id, let number = node.number else { return nil }
                let commentDates = (node.comments?.nodes ?? [])
                    .filter { entry in
                        guard let author = entry.author, let login = author.login else { return false }
                        if CopilotReview.isCopilot(login) { return true }
                        return author.__typename == "User" && login.lowercased() != (viewer ?? "").lowercased()
                    }
                    .compactMap(\.createdAt)

                var item = WorkItem(
                    id: id, kind: .issue, number: number, title: node.title ?? "",
                    repo: node.repository?.nameWithOwner ?? "", url: node.url ?? "",
                    isDraft: false, updatedAt: node.updatedAt ?? .distantPast,
                    checks: .none, review: .none, copilot: .absent,
                    lastFeedbackAt: commentDates.max(), mergeable: nil,
                    lanes: [:],
                    queueState: nil, queuePosition: nil, headOid: nil, checksDeferred: false,
                    headCommittedAt: nil, copilotReviewedAt: nil,
                    relations: [relation]
                )
                item.baseRef = node.repository?.defaultBranchRef?.name
                item.parentID = node.ancestorIDs.first(where: issueIDs.contains)
                item.hasMergedPullRequest = node.timelineItems?.nodes.contains { $0.pullRequest?.state == "MERGED" }
                item.hasOpenPullRequest = node.timelineItems?.nodes.contains { $0.pullRequest?.state == "OPEN" }
                return item
            }

        // A PR can mention the whole stack. Prefer the deepest issue, independent of board sorting.
        var issueForPull: [String: String] = [:]
        let depths = Dictionary(uniqueKeysWithValues: BoardRow.rows(issues).map { ($0.id, $0.depth) })
        for node in issueNodes {
            guard let id = node.id, let depth = depths[id] else { continue }
            for entry in node.timelineItems?.nodes ?? [] {
                guard let target = entry.pullRequest, target.state == "OPEN",
                      let pullID = target.id else { continue }
                if let other = issueForPull[pullID], let previous = depths[other],
                   previous > depth || (previous == depth && other < id) { continue }
                issueForPull[pullID] = id
            }
        }

        let details = Dictionary(uniqueKeysWithValues: issueNodes.compactMap { node -> (String, IssueDetail)? in
            guard let id = node.id else { return nil }
            return (id, IssueDetail(
                fingerprint: node.fingerprint,
                body: node.body ?? "",
                subTasks: node.subTaskLines
            ))
        })
        var warnings: [String] = []
        for message in authored.warnings + assigned.warnings + issueResponse.warnings where !warnings.contains(message) {
            warnings.append(message)
        }
        let pulls = await resolve(byID, lanes: lanes, parents: issueForPull)
        let account = authored.pages.first?.data.viewer?.id ?? issueResponse.pages.first?.data.viewer?.id
        return Fetched(account: account, items: pulls + issues, details: details, warnings: warnings)
    }

    private static func resolve(_ byID: [String: Partial], lanes: [LaneSpec], parents: [String: String],
                                reviewAccount: String? = nil) async -> [WorkItem] {
        let ruleset = await rulesetChecks(for: Set(byID.values.compactMap(\.rulesetKey)))
        var requiredByID: [String: Set<String>] = [:]
        var wanted: [CheckRunKey] = []
        for partial in byID.values {
            requiredByID[partial.id] = partial.required.isEmpty ? partial.rulesetKey.flatMap { ruleset[$0] } : partial.required
            let required = requiredByID[partial.id] ?? []
            guard let sha = partial.headOid, !sha.isEmpty else { continue }
            let visible = Dictionary(partial.contexts.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
            let names = required.isEmpty
                ? Set(partial.contexts.filter { $0.outcome == .failure || $0.outcome == .error }.map(\.name))
                : required
            for name in names where !lanes.contains(where: { $0.matches(name) }) {
                let outcome = visible[name]?.outcome
                guard outcome == nil || outcome == .failure || outcome == .error else { continue }
                wanted.append(CheckRunKey(repo: partial.repo, sha: sha, name: name))
            }
        }
        let looked = await CheckRunCache.shared.lookup(wanted)

        let pulls = byID.values.map { partial in
            var required = requiredByID[partial.id] ?? []
            var contexts = partial.contexts
            let githubGreen = (partial.githubCheckState ?? "").uppercased() == "SUCCESS"
            if let sha = partial.headOid {
                let names = required.isEmpty ? Set(contexts.map(\.name)) : required
                for name in names {
                    guard let found = looked[CheckRunKey(repo: partial.repo, sha: sha, name: name)] else { continue }
                    if let visible = contexts.first(where: { $0.name == name })?.runID,
                       let cached = found.runID, visible != cached { continue }
                    if found.runs == 0 {
                        if githubGreen { required.remove(name) }
                        continue
                    }
                    contexts.removeAll { $0.name == name }
                    contexts.append(found)
                }
            }
            let verdict = ChecksSummary.rollup(
                contexts,
                required: required,
                githubState: partial.githubCheckState,
                truncated: partial.contextsTruncated,
                confirmedEmpty: requiredByID[partial.id]?.isEmpty == true,
                excluding: lanes
            )
            var item = partial.build(checks: verdict.state, deferred: verdict.deferred)
            if verdict.state == .failure || verdict.state == .error {
                let failures = ChecksSummary.requiredFailures(
                    contexts, required: required.isEmpty ? Set(contexts.map(\.name)) : required, excluding: lanes
                )
                item.failingChecks = Set(failures.map(\.name))
                item.checkIDs = Dictionary(uniqueKeysWithValues: failures.compactMap { check in
                    check.runID.map { (check.name, $0) }
                })
                if !partial.contextsTruncated { item.requiredChecks = requiredByID[partial.id] }
                let plan = ChecksSummary.rerunPlan(failures)
                item.rerunTargets = plan.targets
                item.checksRetried = plan.retried
            }
            if verdict.state == .success {
                item.optionalChecksFailing = ChecksSummary.optionalFailing(
                    contexts, required: required, githubState: partial.githubCheckState, excluding: lanes
                )
            }
            return item
        }

        if let reviewAccount {
            return pulls.map { pull in
                var item = pull
                item.reviewAccount = reviewAccount
                item.mergeOptions = nil
                item.rerunTargets = nil
                return item
            }
        }
        let waiting = await workflowsAwaitingApproval(repos: Set(pulls.map(\.repo)).subtracting([""]))
        return pulls.map { pull -> WorkItem in
            var item = pull
            item.parentID = parents[item.id]
            if let sha = item.headOid { item.pendingWorkflowRuns = waiting.runs["\(item.repo)#\(sha)"] }
            if !waiting.complete.contains(item.repo) { item.mergeOptions = nil }
            return item
        }
    }

    private static func rulesetChecks(for keys: Set<String>) async -> [String: Set<String>] {
        guard !keys.isEmpty else { return [:] }

        return await withTaskGroup(of: (String, Set<String>?).self) { group in
            for key in keys {
                group.addTask {
                    let parts = key.split(separator: "#", maxSplits: 1).map(String.init)
                    guard parts.count == 2,
                          let branch = parts[1].addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))),
                          let data = try? await API.rest("GET", "repos/\(parts[0])/rules/branches/\(branch)?per_page=100")
                    else { return (key, nil) }
                    return (key, rulesetChecks(from: data))
                }
            }

            var merged: [String: Set<String>] = [:]
            for await (key, names) in group {
                merged[key] = names
            }
            return merged
        }
    }

    static func rulesetChecks(from data: Data) -> Set<String>? {
        guard let rules = try? JSONDecoder().decode([RuleEntry].self, from: data), rules.count < 100 else { return nil }
        var names = Set<String>()
        for rule in rules where rule.type == "required_status_checks" {
            guard let checks = rule.parameters?.required_status_checks, !checks.isEmpty else { return nil }
            for check in checks {
                guard let name = check.context, !name.isEmpty else { return nil }
                names.insert(name)
            }
        }
        return names
    }

    private struct RuleEntry: Decodable {
        struct Parameters: Decodable {
            struct Check: Decodable { let context: String? }
            let required_status_checks: [Check]?
        }
        let type: String
        let parameters: Parameters?
    }

    private struct Partial {
        let id: String
        let number: Int
        let title: String
        let repo: String
        let url: String
        let isDraft: Bool
        let updatedAt: Date
        let review: ReviewState
        let copilot: CopilotReview
        let lastFeedbackAt: Date?
        let humanFeedback: Set<String>
        let reviewFeedback: Set<String>
        let reviewThreadContext: String?
        let mergeable: String?
        let mergeStateStatus: String?
        let mergeOptions: [MergeAction]?
        let lanes: [String: LaneResult]
        let queueState: String?
        let queuePosition: Int?
        let githubCheckState: String?
        let contextsTruncated: Bool
        let headOid: String?
        let baseOid: String?
        let headCommittedAt: Date?
        let copilotReviewedAt: Date?
        let contexts: [CheckContext]
        let required: Set<String>
        let branch: String?
        let headRef: String?
        let isCrossRepository: Bool?
        var relations: Set<Relation>

        var rulesetKey: String? {
            guard required.isEmpty, !repo.isEmpty, let branch, !branch.isEmpty else { return nil }
            return "\(repo)#\(branch)"
        }

        func build(checks: CheckState, deferred: Bool) -> WorkItem {
            var item = WorkItem(
                id: id, kind: .pullRequest, number: number, title: title, repo: repo, url: url,
                isDraft: isDraft, updatedAt: updatedAt, checks: checks, review: review,
                copilot: copilot, lastFeedbackAt: lastFeedbackAt, mergeable: mergeable,
                lanes: lanes,
                queueState: queueState, queuePosition: queuePosition, headOid: headOid,
                checksDeferred: deferred,
                headCommittedAt: headCommittedAt, copilotReviewedAt: copilotReviewedAt,
                relations: relations
            )
            item.baseRef = branch
            item.baseOid = baseOid
            item.headRef = headRef
            item.isCrossRepository = isCrossRepository
            item.mergeStateStatus = mergeStateStatus
            item.mergeOptions = mergeOptions
            item.humanFeedback = humanFeedback
            item.reviewFeedback = reviewFeedback
            item.reviewThreadContext = reviewThreadContext
            return item
        }
    }

    static func search(filter: String, request: SearchRequest) async throws -> (pages: [Response], warnings: [String]) {
        // Fetching checks and review threads for a full board can exceed GitHub's query timeout.
        var (pages, warnings) = try await search(filter: filter, query: query, pageSize: 5, results: \Response.data.results, request: request)
        for page in pages.indices {
            for index in pages[page].data.results.nodes.indices {
                warnings += try await pages[page].data.results.nodes[index]?.loadReviewThreads(request: request) ?? []
            }
        }
        return (pages, warnings)
    }

    private static func search<Page: Decodable, Item: Decodable>(
        filter: String, query: String, pageSize: Int, results: KeyPath<Page, Response.Search<Item>>,
        request: SearchRequest
    ) async throws -> (pages: [Page], warnings: [String]) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var pages: [Page] = []
        var warnings: [String] = []
        var remaining = 1_000
        var cursors = Set<String>()
        var after: String?
        while remaining > 0 {
            var variables: [String: Any] = ["q": filter, "first": min(pageSize, remaining)]
            variables["after"] = after
            let result = try await request(query, variables)
            let page = try decoder.decode(Page.self, from: result.data)
            pages.append(page)
            warnings += result.warnings
            let connection = page[keyPath: results]
            remaining -= connection.nodes.count
            if remaining <= 0 {
                if connection.issueCount > 1_000 || connection.pageInfo.hasNextPage {
                    warnings.append("GitHub limits searches to the first 1,000 results for \(filter)")
                }
                break
            }
            guard connection.pageInfo.hasNextPage else { break }
            guard !connection.nodes.isEmpty, let cursor = connection.pageInfo.endCursor,
                  !cursor.isEmpty, cursors.insert(cursor).inserted else {
                throw GitHubError(message: "github couldn't load the next page for \(filter)")
            }
            after = cursor
        }
        return (pages, warnings)
    }

    private static let reviewCommentsQuery = """
    query($id: ID!, $after: String!) {
      node(id: $id) { ... on PullRequestReviewThread {
        comments(first: 100, after: $after) {
          pageInfo { hasNextPage endCursor }
          nodes { id createdAt lastEditedAt body author { login __typename } }
        }
      } }
    }
    """

    private struct ReviewThreadsPage: Decodable {
        struct Payload: Decodable {
            struct Pull: Decodable { let reviewThreads: Response.ReviewThreads }
            let node: Pull
        }
        let data: Payload
    }

    private struct ReviewCommentsPage: Decodable {
        struct Payload: Decodable {
            struct Thread: Decodable { let comments: Response.ReviewThreads.Entry.Comments }
            let node: Thread
        }
        let data: Payload
    }

    private static func childIDs(_ assigned: [Response.IssueNode], viewer: String?) -> [String] {
        let mine = Set(assigned.compactMap(\.id))
        let me = (viewer ?? "").lowercased()
        var childIDs: [String] = []
        for node in assigned {
            for child in node.subIssues?.nodes ?? [] {
                guard child.state == "OPEN", let id = child.id, !mine.contains(id), !childIDs.contains(id) else { continue }
                let assignees = (child.assignees?.nodes ?? []).compactMap { $0.login?.lowercased() }
                if assignees.isEmpty || assignees.contains(me) { childIDs.append(id) }
            }
        }
        return childIDs
    }

    private static func childIssues(ids: [String], request: SearchRequest) async throws -> [Response.IssueNode] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let batchSize = 100
        var children: [Response.IssueNode] = []
        for start in stride(from: 0, to: ids.count, by: batchSize) {
            let batch = Array(ids[start...].prefix(batchSize))
            let result = try await request(childIssueQuery, ["ids": batch])
            let response = try decoder.decode(ChildIssueResponse.self, from: result.data)
            children += response.data.results.compactMap { $0 }
        }
        return children
    }

    private static func workflowsAwaitingApproval(repos: Set<String>) async -> (runs: [String: [Int]], complete: Set<String>) {
        await withTaskGroup(of: (String?, [String: [Int]]).self) { group in
            for repo in repos {
                group.addTask {
                    guard let data = try? await API.rest("GET", "repos/\(repo)/actions/runs?status=action_required&per_page=100"),
                          let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                          let runs = json["workflow_runs"] as? [[String: Any]]
                    else { return (nil, [:]) }
                    var complete = (json["total_count"] as? Int) == runs.count
                    var found: [String: [Int]] = [:]
                    for run in runs {
                        guard let sha = run["head_sha"] as? String, let id = run["id"] as? Int else {
                            complete = false
                            continue
                        }
                        found["\(repo)#\(sha)", default: []].append(id)
                    }
                    return (complete ? repo : nil, found)
                }
            }
            var merged: [String: [Int]] = [:]
            var complete = Set<String>()
            for await (repo, part) in group {
                if let repo { complete.insert(repo) }
                merged.merge(part) { $0 + $1 }
            }
            return (merged, complete)
        }
    }

    static func approveWorkflowRuns(repo: String, ids: [Int]) async -> Bool {
        var allApproved = true
        for id in ids {
            if (try? await API.rest("POST", "repos/\(repo)/actions/runs/\(id)/approve")) == nil { allApproved = false }
        }
        return allApproved
    }

    static func resolveBotThreads(repo: String, number: Int, refs: [String]) async throws -> (resolved: Int, skipped: Int) {
        guard !refs.isEmpty else { return (0, 0) }
        let parts = repo.split(separator: "/").map(String.init)
        guard parts.count == 2 else { return (0, refs.count) }
        let query = """
        query($owner: String!, $name: String!, $number: Int!) {
          repository(owner: $owner, name: $name) { pullRequest(number: $number) {
            reviewThreads(first: 100) { nodes { id isResolved
              comments(first: 50) { nodes { databaseId author { __typename } } }
            } }
          } }
        }
        """
        let result = try await API.graphql(query, variables: ["owner": parts[0], "name": parts[1], "number": number])
        struct Payload: Decodable {
            struct Data: Decodable { let repository: Repo? }
            struct Repo: Decodable { let pullRequest: PR? }
            struct PR: Decodable { let reviewThreads: Threads }
            struct Threads: Decodable { let nodes: [Thread] }
            struct Thread: Decodable {
                let id: String
                let isResolved: Bool
                let comments: Comments
            }
            struct Comments: Decodable { let nodes: [Comment] }
            struct Comment: Decodable {
                struct Author: Decodable { let __typename: String? }
                let databaseId: Int?
                let author: Author?
            }
            let data: Data
        }
        let threads = try JSONDecoder().decode(Payload.self, from: result.data).data.repository?.pullRequest?.reviewThreads.nodes ?? []
        var targets = Set<String>()
        var skipped = 0
        for ref in refs {
            let digits = ref.range(of: #"\d+$"#, options: .regularExpression).map { Int(ref[$0]) } ?? nil
            let thread = threads.first { thread in
                thread.id == ref || (digits != nil && thread.comments.nodes.contains { $0.databaseId == digits })
            }
            guard let thread, thread.comments.nodes.first?.author?.__typename == "Bot" else {
                skipped += 1
                continue
            }
            if !thread.isResolved { targets.insert(thread.id) }
        }
        var resolved = 0
        for id in targets {
            let mutation = "mutation($id: ID!) { resolveReviewThread(input: {threadId: $id}) { thread { isResolved } } }"
            if (try? await API.graphql(mutation, variables: ["id": id])) != nil { resolved += 1 } else { skipped += 1 }
        }
        return (resolved, skipped)
    }

    private static func graphqlWithRetry(
        _ query: String,
        variables: [String: Any],
        attempts: Int = 3
    ) async throws -> (data: Data, warnings: [String]) {
        var lastError: Error = GitHubError(message: "request failed")
        for attempt in 0..<attempts {
            do {
                return try await API.graphql(query, variables: variables)
            } catch {
                lastError = error
                guard attempt < attempts - 1, isTransient(error) else { throw error }
                try? await Task.sleep(for: .seconds(pow(2.0, Double(attempt))))
            }
        }
        throw lastError
    }

    private static func isTransient(_ error: Error) -> Bool {
        let text = error.localizedDescription.lowercased()
        return ["502", "503", "504", "timeout", "timed out", "end of json", "connection reset", "bad gateway"]
            .contains { text.contains($0) }
    }

    static func friendlyMessage(_ error: Error) -> String {
        let raw = error.localizedDescription
        guard isTransient(error) else { return raw }
        let code = ["504", "503", "502"].first { raw.contains($0) }
        return code.map { "github was slow to respond (\($0)). retrying on the next refresh" }
            ?? "github request timed out. retrying on the next refresh"
    }

    static func rerun(repo: String, targets: [RerunTarget]) async throws {
        for target in targets {
            let path: String
            switch target.kind {
            case .workflowRun: path = "repos/\(repo)/actions/runs/\(target.id)/rerun-failed-jobs"
            case .checkRun: path = "repos/\(repo)/check-runs/\(target.id)/rerequest"
            }
            _ = try await API.rest("POST", path)
        }
    }

    private static func matchingRuns(repo: String, sha: String, name: String) async throws -> [CheckRunPage.Run] {
        var components = URLComponents()
        components.queryItems = [
            URLQueryItem(name: "check_name", value: name),
            URLQueryItem(name: "filter", value: "all"),
            URLQueryItem(name: "per_page", value: "20"),
        ]
        let query = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B") ?? ""
        let data = try await API.rest("GET", "repos/\(repo)/commits/\(sha)/check-runs?\(query)")
        let page = try JSONDecoder().decode(CheckRunPage.self, from: data)
        return page.check_runs.filter { $0.name == name }.sorted { ($0.started_at ?? "") > ($1.started_at ?? "") }
    }

    static func checkRuns(repo: String, sha: String, name: String) async -> CheckContext? {
        guard let runs = try? await matchingRuns(repo: repo, sha: sha, name: name) else { return nil }
        guard let latest = runs.first else {
            return CheckContext(name: name, status: nil, conclusion: nil, url: nil, runs: 0)
        }
        let target = latest.rerunTarget
        let attempts = target?.kind == .workflowRun
            ? runs.filter { $0.rerunTarget == target }.count
            : runs.count
        var context = latest.context
        context.runs = attempts
        context.rerun = target
        return context
    }

    struct CheckRunPage: Decodable {
        struct Run: Decodable {
            struct App: Decodable { let slug: String? }
            struct Output: Decodable {
                let title: String?
                let summary: String?
                let text: String?
            }
            let id: Int
            let node_id: String?
            let name: String
            let status: String
            let conclusion: String?
            let started_at: String?
            let html_url: String?
            let details_url: String?
            let app: App?
            let output: Output?

            var context: CheckContext {
                CheckContext(name: name, status: status.uppercased(), conclusion: conclusion?.uppercased(), url: html_url, runID: node_id)
            }

            var rerunTarget: RerunTarget? {
                if let started = started_at.flatMap({ ISO8601DateFormatter().date(from: $0) }),
                   Date().timeIntervalSince(started) > 30 * 24 * 60 * 60 {
                    return nil
                }
                if app?.slug == "github-actions" {
                    guard let url = details_url ?? html_url,
                          let range = url.range(of: #"/actions/runs/(\d+)"#, options: .regularExpression),
                          let id = Int(url[range].filter(\.isNumber))
                    else { return nil }
                    return RerunTarget(kind: .workflowRun, id: id)
                }
                return RerunTarget(kind: .checkRun, id: id)
            }
        }
        let check_runs: [Run]
    }

    static func failureLogs(for pr: WorkItem) async -> [String: String] {
        guard let sha = pr.headOid, !sha.isEmpty else { return [:] }
        // Bound downloads per launch. The prompt still lists every failing check.
        let names = pr.checksToInvestigate.sorted().prefix(4)
        return await withTaskGroup(of: (String, String).self) { group in
            for name in names {
                group.addTask {
                    do {
                        let run = try await matchingRuns(repo: pr.repo, sha: sha, name: name).first
                        guard let run else { return (name, "No matching check run found.") }
                        if let expected = pr.checkIDs?[name], run.node_id != expected {
                            return (name, "Check run changed. Verify the latest result before acting.")
                        }
                        let detail = await failureDetail(run) { job in
                            try await API.jobLogTail(repo: pr.repo, job: job)
                        }
                        return (name, detail)
                    } catch {
                        return (name, "Check lookup failed. Logs unavailable.")
                    }
                }
            }
            var results: [String: String] = [:]
            for await (name, detail) in group { results[name] = detail }
            return results
        }
    }

    static func failureDetail(_ run: CheckRunPage.Run, log: (Int) async throws -> Data) async -> String {
        let outcome = run.context.outcome
        guard outcome == .failure || outcome == .error else {
            return "Latest check is \(run.conclusion ?? run.status); ignoring the earlier failure."
        }
        var details = [run.html_url].compactMap { $0 }
        var output = [run.output?.title, run.output?.summary, run.output?.text].compactMap { $0 }.joined(separator: "\n")
        if run.app?.slug == "github-actions" {
            do {
                let data = try await log(run.id)
                let text = String(decoding: data, as: UTF8.self)
                    .replacingOccurrences(of: #"\x1B\[[0-9;?]*[A-Za-z]"#, with: "", options: .regularExpression)
                    .replacingOccurrences(of: #"(?m)^\d{4}-\d\d-\d\dT[\d:.]+Z "#, with: "", options: .regularExpression)
                let lines = text.split(whereSeparator: \.isNewline)
                let end = lines.lastIndex(where: { $0.hasPrefix("##[error]") }).map { $0 + 1 } ?? lines.endIndex
                let excerpt = lines[..<end].suffix(60).joined(separator: "\n")
                if !excerpt.isEmpty { output = excerpt }
            } catch {
                details.append("Job log unavailable.")
            }
        }
        details.append(output.isEmpty ? "No check output available." : String(decoding: output.utf8.suffix(4_000), as: UTF8.self))
        return details.joined(separator: "\n")
    }

    struct NewIssue: Sendable {
        let repository: String
        let title: String
        let body: String
        let assignToMe: Bool

        init?(repository: String, title: String, body: String, assignToMe: Bool) {
            let repository = repository.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard RepositoryScope(repository: repository) != nil, !title.isEmpty else { return nil }
            self.repository = repository
            self.title = title
            self.body = body
            self.assignToMe = assignToMe
        }
    }

    struct CreatedIssue: Sendable {
        let reference: String
        let url: URL
        let assignedToMe: Bool

        init(data: Data, repository: String, login: String?) throws {
            struct Response: Decodable {
                struct Assignee: Decodable { let login: String }
                let number: Int
                let html_url: URL
                let assignees: [Assignee]
            }
            guard let response = try? JSONDecoder().decode(Response.self, from: data) else {
                throw GitHubError(message: "GitHub accepted the request but didn't return issue details. Check the repository before trying again.")
            }
            reference = "\(repository)#\(response.number)"
            url = response.html_url
            assignedToMe = response.assignees.contains { $0.login == login }
        }
    }

    static func createIssue(_ issue: NewIssue) async throws -> CreatedIssue {
        guard let token = Auth.token() else { throw SignedOut() }
        var fields: [String: Any] = ["title": issue.title, "body": issue.body]
        let login = issue.assignToMe ? try await Auth.validate(token) : nil
        if let login { fields["assignees"] = [login] }
        do {
            let data = try await API.rest("POST", "repos/\(issue.repository)/issues", json: fields, token: token)
            return try CreatedIssue(data: data, repository: issue.repository, login: login)
        } catch where (error as NSError).domain == NSURLErrorDomain {
            throw GitHubError(message: "\(error.localizedDescription) Check the repository before trying again; GitHub may have created the issue.")
        }
    }

    static func requestCopilotReview(repo: String, number: Int) async throws {
        _ = try await API.rest(
            "POST",
            "repos/\(repo)/pulls/\(number)/requested_reviewers",
            json: ["reviewers": ["copilot-pull-request-reviewer[bot]"]]
        )
    }

    private static func lastCodeChange(on node: Response.Node) -> Date? {
        let head = node.commits?.nodes.first?.commit.committedDate
        guard let recent = node.recent?.nodes, !recent.isEmpty else { return head }
        let real = recent.map(\.commit).filter { !isBranchMerge($0.messageHeadline, parents: $0.parents?.totalCount) }
        return real.compactMap(\.committedDate).max() ?? (recent.count < 30 ? .distantPast : head)
    }

    static func isBranchMerge(_ headline: String?, parents: Int?) -> Bool {
        guard (parents ?? 1) > 1 else { return false }
        let text = headline ?? ""
        return text.hasPrefix("Merge branch") || text.hasPrefix("Merge remote-tracking branch")
    }

    private static func lastFeedback(on node: Response.Node, viewer: String?) -> Date? {
        func counts(_ author: Response.Author?) -> Bool {
            guard let author, let login = author.login else { return false }
            if CopilotReview.isCopilot(login) { return true }
            guard author.__typename == "User" else { return false }
            return login.lowercased() != (viewer ?? "").lowercased()
        }

        let reviewDates = (node.reviews?.nodes ?? [])
            .filter { review in
                guard counts(review.author) else { return false }
                guard CopilotReview.isCopilot(review.author?.login) else { return true }
                let verdict = CopilotVerdict.parse(state: review.state, body: review.body)
                return verdict != .approved && verdict != .complete
            }
            .compactMap(\.submittedAt)
        let commentDates = (node.comments?.nodes ?? [])
            .filter { counts($0.author) }
            .compactMap(\.createdAt)

        return (reviewDates + commentDates).max()
    }

    static func shell(_ launchPath: String, _ args: [String]) async throws -> Data {
        try await run(launchPath, args)
    }

    private static func run(_ launchPath: String, _ args: [String]) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: launchPath)
                process.arguments = args

                let out = Pipe()
                let err = Pipe()
                process.standardOutput = out
                process.standardError = err

                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }

                let stdout = out.fileHandleForReading.readDataToEndOfFile()
                let stderr = err.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()

                if process.terminationStatus != 0 {
                    let message = String(data: stderr, encoding: .utf8) ?? "exited \(process.terminationStatus)"
                    continuation.resume(throwing: GitHubError(message: message.trimmingCharacters(in: .whitespacesAndNewlines)))
                    return
                }
                continuation.resume(returning: stdout)
            }
        }
    }

    private struct ChildIssueResponse: Decodable {
        struct Payload: Decodable {
            let results: [Response.IssueNode?]
        }
        let data: Payload
    }

    private struct IssueResponse: Decodable {
        struct Payload: Decodable {
            let viewer: Response.Viewer?
            let results: Response.Search<Response.IssueNode>
        }
        let data: Payload
    }

    struct Response: Decodable {
        struct FieldError: Decodable {
            let path: [JSONValue]?
            let type: String?

            var unavailableNode: Bool {
                path == [.string("node")] && (type == "NOT_FOUND" || type == "FORBIDDEN")
            }
        }
        let errors: [FieldError]?

        func isComplete(at index: Int) -> Bool {
            !(errors ?? []).contains { error in
                guard let path = error.path, path.count >= 3,
                      path[0] == .string("results"), path[1] == .string("nodes"),
                      case .number(let affected) = path[2] else { return true }
                return affected == Double(index)
            }
        }

        struct Payload: Decodable {
            let viewer: Viewer?
            var results: Search<Node>
        }

        struct IssueNode: Decodable {
            struct IssueType: Decodable { let name: String }
            struct Repo: Decodable {
                struct Ref: Decodable { let name: String? }
                let nameWithOwner: String
                let defaultBranchRef: Ref?
            }
            struct Timeline: Decodable {
                struct Entry: Decodable {
                    struct Target: Decodable {
                        let id: String?
                        let state: String?
                    }
                    let subject: Target?
                    let source: Target?
                    var pullRequest: Target? { subject ?? source }
                }
                let nodes: [Entry]
            }
            let id: String?
            let number: Int?
            let title: String?
            let url: String?
            let updatedAt: Date?
            let body: String?
            let issueType: IssueType?
            let repository: Repo?
            let comments: Comments?
            let timelineItems: Timeline?
            let subIssuesSummary: SubSummary?
            let subIssues: SubIssues?
            let parent: Parent?
            let state: String?

            var isOpen: Bool { (state ?? "OPEN").uppercased() == "OPEN" }
            final class Parent: Decodable {
                let id: String?
                let parent: Parent?
            }

            var ancestorIDs: [String] {
                var ids: [String] = []
                var next = parent
                while let current = next {
                    if let id = current.id { ids.append(id) }
                    next = current.parent
                }
                return ids
            }

            struct SubSummary: Decodable {
                let total: Int?
                let completed: Int?
            }

            struct SubIssues: Decodable {
                struct Entry: Decodable {
                    struct CommentCount: Decodable { let totalCount: Int? }
                    struct Assignees: Decodable {
                        struct Login: Decodable { let login: String? }
                        let nodes: [Login]
                    }
                    let id: String?
                    let number: Int?
                    let title: String?
                    let state: String?
                    let stateReason: String?
                    let assignees: Assignees?
                    let updatedAt: Date?

                    var notPlanned: Bool { (stateReason ?? "").uppercased() == "NOT_PLANNED" }
                    let comments: CommentCount?
                }
                let nodes: [Entry]
            }

            var subTaskLines: String {
                let all = subIssues?.nodes ?? []
                let entries = all.filter { !$0.notPlanned }
                guard !entries.isEmpty else { return "" }
                let rows = entries.map { entry -> String in
                    let state = (entry.state ?? "").uppercased() == "CLOSED" ? "COMPLETE" : "OPEN"
                    return "- \(state) #\(entry.number ?? 0) \(entry.title ?? "")"
                }
                let complete = all.count >= (subIssuesSummary?.total ?? 0)
                let total = complete ? entries.count : subIssuesSummary?.total ?? all.count
                let done = complete
                    ? entries.filter { ($0.state ?? "").uppercased() == "CLOSED" }.count
                    : subIssuesSummary?.completed ?? 0
                return "Sub-tasks (\(done) of \(total) complete):\n" + rows.joined(separator: "\n")
            }

            var fingerprint: String {
                let stamp = Int(updatedAt?.timeIntervalSince1970 ?? 0)
                let done = subIssuesSummary?.completed ?? 0
                let total = subIssuesSummary?.total ?? 0
                let open = (subIssues?.nodes ?? [])
                    .filter { ($0.state ?? "").uppercased() != "CLOSED" }
                    .compactMap { $0.number.map(String.init) }
                    .joined(separator: ",")
                let lastComment = Int((comments?.nodes ?? [])
                    .compactMap(\.createdAt)
                    .max()?.timeIntervalSince1970 ?? 0)
                let subTouched = Int((subIssues?.nodes ?? [])
                    .compactMap(\.updatedAt)
                    .max()?.timeIntervalSince1970 ?? 0)
                let subComments = (subIssues?.nodes ?? [])
                    .compactMap { $0.comments?.totalCount }
                    .reduce(0, +)
                return "\(stamp)|\(done)/\(total)|\(open)|c\(lastComment)|s\(subTouched)|sc\(subComments)"
            }
        }
        struct Viewer: Decodable { let id: String?; let login: String? }
        struct PageInfo: Decodable {
            let hasNextPage: Bool
            let endCursor: String?
        }
        struct Search<Item: Decodable>: Decodable {
            let issueCount: Int
            let pageInfo: PageInfo
            var nodes: [Item?]
        }
        struct Node: Decodable {
            let author: Author?
            struct Repo: Decodable {
                let nameWithOwner: String
                let viewerPermission: String?
                let viewerDefaultMergeMethod: String?
                let mergeCommitAllowed: Bool?
                let squashMergeAllowed: Bool?
                let rebaseMergeAllowed: Bool?
            }
            let state: String?
            let isMergeQueueEnabled: Bool?
            var mergeOptions: [MergeAction]? {
                guard state == "OPEN", let repository,
                      ["WRITE", "MAINTAIN", "ADMIN"].contains(repository.viewerPermission ?? ""),
                      $mergeQueueEntry, mergeQueueEntry == nil, let isMergeQueueEnabled,
                      hasCompleteChecks, reviews != nil, reviewRequests != nil, reviewThreads != nil else { return nil }
                if isMergeQueueEnabled { return [.queue] }
                guard let merge = repository.mergeCommitAllowed, let squash = repository.squashMergeAllowed,
                      let rebase = repository.rebaseMergeAllowed, let baseRef,
                      let rules = baseRef.rules, !rules.pageInfo.hasNextPage else { return nil }
                var allowed: [MergeAction] = [merge ? .merge : nil, squash ? .squash : nil, rebase ? .rebase : nil].compactMap { $0 }
                if baseRef.branchProtectionRule?.requiresLinearHistory == true ||
                    baseRef.refUpdateRule?.requiresLinearHistory == true ||
                    rules.nodes.contains(where: { $0.type == "REQUIRED_LINEAR_HISTORY" }) {
                    allowed.removeAll { $0 == .merge }
                }
                for rule in rules.nodes where rule.type == "PULL_REQUEST" {
                    guard let parameters = rule.parameters else { return nil }
                    if let methods = parameters.allowedMergeMethods {
                        allowed.removeAll { !methods.contains($0.rawValue) }
                    }
                }
                if let preferred = allowed.first(where: { $0.rawValue == repository.viewerDefaultMergeMethod }) {
                    return [preferred]
                }
                return allowed
            }
            struct Commits: Decodable {
                struct Entry: Decodable {
                    struct Commit: Decodable {
                        let committedDate: Date?
                        struct Status: Decodable {
                            struct Entry: Decodable {
                                let id: String?
                                let context: String?
                                let state: String?
                                let targetUrl: String?
                            }
                            let contexts: [Entry]
                        }
                        struct Rollup: Decodable {
                            struct Contexts: Decodable {
                                let totalCount: Int?
                                struct Node: Decodable {
                                    let id: String?
                                    let name: String?
                                    let context: String?
                                    let status: String?
                                    let conclusion: String?
                                    let state: String?

                                }
                                let nodes: [Node]
                            }
                            let state: String
                            let head: Contexts?
                            let tail: Contexts?
                        }
                        @Reported var statusCheckRollup: Rollup?
                        @Reported var status: Status?
                    }
                    let commit: Commit
                }
                let nodes: [Entry]
            }
            let id: String?
            let number: Int?
            let title: String?
            let url: String?
            let isDraft: Bool?
            let updatedAt: Date?
            let repository: Repo?
            @Reported var reviewDecision: String?
            let mergeable: String?
            let mergeStateStatus: String?
            let headRefOid: String?
            let baseRefOid: String?
            let headRefName: String?
            let isCrossRepository: Bool?
            @Reported var mergeQueueEntry: QueueEntry?
            let baseRef: BaseRef?
            let commits: Commits?
            let recent: Recent?
            let reviewRequests: ReviewRequests?
            let reviews: Reviews?
            var reviewThreads: ReviewThreads?
            let comments: Comments?

            mutating func loadReviewThreads(request: SearchRequest) async throws -> [String] {
                guard var threads = reviewThreads else { return [] }
                var warnings: [String] = []
                var seen = Set<String>()
                while threads.pageInfo.hasNextPage {
                    guard let id, let cursor = threads.pageInfo.endCursor,
                          !cursor.isEmpty, seen.insert(cursor).inserted else {
                        throw GitHubError(message: "github couldn't load the next page of review threads")
                    }
                    let next = try await request(reviewThreadsQuery, ["id": id, "after": cursor])
                    warnings += next.warnings
                    let more = try JSONDecoder().decode(ReviewThreadsPage.self, from: next.data).data.node.reviewThreads
                    threads.nodes += more.nodes
                    threads.pageInfo = more.pageInfo
                }
                for i in threads.nodes.indices {
                    warnings += try await threads.nodes[i].loadReplies(request: request)
                }
                reviewThreads = threads
                return warnings
            }

            func reviewState(complete: Bool) -> ReviewState {
                if let reviewDecision {
                    switch reviewDecision {
                    case "APPROVED": return .approved
                    case "CHANGES_REQUESTED": return .changesRequested
                    case "REVIEW_REQUIRED": return .reviewRequired
                    default: return .unknown
                    }
                }
                guard complete, $reviewDecision, let baseRef, baseRef.hasCompleteRules else { return .unknown }
                if baseRef.branchProtectionRule?.requiresApprovingReviews == true ||
                    (baseRef.refUpdateRule?.requiredApprovingReviewCount ?? 0) > 0 ||
                    baseRef.refUpdateRule?.requiresCodeOwnerReviews == true { return .reviewRequired }
                return .none
            }

            var hasCompleteChecks: Bool {
                guard let baseRef, baseRef.hasCompleteRules,
                      let commit = commits?.nodes.first?.commit,
                      commit.$status, commit.$statusCheckRollup else { return false }
                if baseRef.branchProtectionRule?.requiresStatusChecks == true && baseRef.requiredChecks.isEmpty { return false }
                guard let rollup = commit.statusCheckRollup else { return commit.status == nil }
                guard let head = rollup.head, let count = head.totalCount, let tail = rollup.tail,
                      count <= head.nodes.count + tail.nodes.count else { return false }
                return (head.nodes + tail.nodes).allSatisfy {
                    ($0.name ?? $0.context)?.isEmpty == false && ($0.status ?? $0.state) != nil
                }
            }
        }

        struct Recent: Decodable {
            struct Entry: Decodable {
                struct Commit: Decodable {
                    struct Parents: Decodable { let totalCount: Int? }
                    let committedDate: Date?
                    let messageHeadline: String?
                    let parents: Parents?
                }
                let commit: Commit
            }
            let nodes: [Entry]
        }

        struct QueueEntry: Decodable {
            let state: String?
            let position: Int?
        }

        struct BaseRef: Decodable {
            struct Rules: Decodable {
                struct Rule: Decodable {
                    struct Parameters: Decodable { let allowedMergeMethods: [String]? }
                    let type: String
                    let parameters: Parameters?
                }
                let pageInfo: PageInfo
                let nodes: [Rule]
            }
            struct Protection: Decodable {
                let requiresLinearHistory: Bool?
                let requiresApprovingReviews: Bool?
                let requiresStatusChecks: Bool?
                @Reported var requiredApprovingReviewCount: Int?
                let requiresCodeOwnerReviews: Bool?
                @Reported var requiredStatusCheckContexts: [String]?
            }
            let name: String?
            let rules: Rules?
            @Reported var branchProtectionRule: Protection?
            @Reported var refUpdateRule: Protection?

            var hasCompleteRules: Bool {
                guard name?.isEmpty == false, $branchProtectionRule, $refUpdateRule else { return false }
                if let rule = branchProtectionRule,
                   rule.requiresApprovingReviews == nil || rule.requiresStatusChecks == nil || !rule.$requiredStatusCheckContexts { return false }
                if let rule = refUpdateRule,
                   !rule.$requiredApprovingReviewCount || rule.requiresCodeOwnerReviews == nil || !rule.$requiredStatusCheckContexts { return false }
                return true
            }

            var requiredChecks: Set<String> {
                Set(branchProtectionRule?.requiredStatusCheckContexts ?? [])
                    .union(refUpdateRule?.requiredStatusCheckContexts ?? [])
            }
        }

        struct Author: Decodable {
            let login: String?
            let __typename: String?
        }

        struct ReviewRequests: Decodable {
            struct Entry: Decodable {
                struct Reviewer: Decodable { let login: String? }
                let requestedReviewer: Reviewer?
            }
            let nodes: [Entry]
        }

        struct ReviewThreads: Decodable {
            var context: String {
                guard !nodes.isEmpty else { return "No review threads." }
                // Reserve space for every thread's ID and status outside the discussion budget.
                var remaining = 32_000
                return nodes.enumerated().map { index, thread in
                    let status = thread.isResolved.map { $0 ? "resolved" : "open" } ?? "unknown"
                    var lines = ["Thread \(thread.id): \(status)"]
                    guard let comments = thread.comments, !comments.nodes.isEmpty else {
                        return lines[0] + " (discussion unavailable)"
                    }
                    var budget = remaining / (nodes.count - index)
                    var incomplete = comments.pageInfo.hasNextPage
                    for (position, comment) in comments.nodes.enumerated() {
                        guard position == 0 || (comment.human && !comment.agentTagged) else { continue }
                        let label = position == 0 ? "Original" : "Reply"
                        let prefix = "  \(label) by \(comment.author?.login ?? "unknown"): "
                        let body = comment.body ?? ""
                        let limit = min(2_000, budget / 2)
                        let text = String(decoding: body.utf8.prefix(limit), as: UTF8.self)
                        let truncated = body.utf8.count > limit
                        let line = prefix + (comment.body == nil ? "(unavailable)" : text.debugDescription)
                            + (truncated ? " (truncated)" : "")
                        let size = line.utf8.count + 1
                        guard size <= budget else { incomplete = true; break }
                        lines.append(line)
                        budget -= size
                        remaining -= size
                        if comment.body == nil || truncated { incomplete = true }
                    }
                    if incomplete { lines.append("  (discussion incomplete)") }
                    return lines.joined(separator: "\n")
                }.joined(separator: "\n")
            }

            struct Entry: Decodable {
                struct Comments: Decodable {
                    struct Comment: Decodable {
                        let id: String
                        let createdAt: String
                        let lastEditedAt: String?
                        let author: Author?
                        let body: String?

                        var human: Bool {
                            author?.__typename == "User" && !CopilotReview.isCopilot(author?.login)
                        }

                        var agentTagged: Bool {
                            (body ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("(copilot")
                        }
                    }
                    var nodes: [Comment]
                    var pageInfo: PageInfo
                }
                let id: String
                let isResolved: Bool?
                var comments: Comments?

                mutating func loadReplies(request: SearchRequest) async throws -> [String] {
                    guard isResolved != true, var comments, comments.pageInfo.hasNextPage else { return [] }
                    var warnings: [String] = []
                    var seen = Set<String>()
                    while comments.pageInfo.hasNextPage {
                        guard let cursor = comments.pageInfo.endCursor, !cursor.isEmpty, seen.insert(cursor).inserted else {
                            throw GitHubError(message: "github couldn't load the next page of review comments")
                        }
                        let next = try await request(reviewCommentsQuery, ["id": id, "after": cursor])
                        warnings += next.warnings
                        let more = try JSONDecoder().decode(ReviewCommentsPage.self, from: next.data).data.node.comments
                        comments.nodes += more.nodes
                        comments.pageInfo = more.pageInfo
                    }
                    self.comments = comments
                    return warnings
                }

                var feedbackVersions: [String] {
                    guard isResolved != true, let comments else { return [] }
                    return comments.nodes.enumerated().compactMap { index, comment in
                        guard index == 0 || !comment.agentTagged,
                              comment.human || CopilotReview.isCopilot(comment.author?.login) else { return nil }
                        return "\(comment.id):\(comment.lastEditedAt ?? "")"
                    }
                }

                var feedbackVersion: String? {
                    guard isResolved != true, let nodes = comments?.nodes,
                          let root = nodes.first, root.human, let last = nodes.last else { return nil }
                    let agentReplied = !last.human || (last.id != root.id && last.agentTagged)
                    var version = agentReplied ? id : "\(id):\(last.id):\(last.lastEditedAt ?? "")"
                    for comment in nodes.dropLast() where comment.human && (comment.id == root.id || !comment.agentTagged) {
                        guard let edit = comment.lastEditedAt, !agentReplied || edit > last.createdAt else { continue }
                        version += ":\(comment.id):\(edit)"
                    }
                    return version == id ? nil : version
                }
            }
            var pageInfo: PageInfo
            var nodes: [Entry]
        }

        struct Reviews: Decodable {
            struct Entry: Decodable {
                let state: String?
                let submittedAt: Date?
                let body: String?
                let author: Author?
            }
            let nodes: [Entry]
        }

        struct Comments: Decodable {
            struct Entry: Decodable {
                let createdAt: Date?
                let author: Author?
            }
            let nodes: [Entry]
        }
        var data: Payload
    }
}
