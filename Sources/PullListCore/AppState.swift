import Foundation
import Observation
import AppKit

struct CodespaceSnapshot: Sendable {
    let probedAt: Date
    let checkouts: [CLIRunner.CodespaceCheckout]
}

@MainActor
@Observable
public final class AppState {
    let focus = Focus()
    var watchReservations: Set<String> = []
    let watches: WatchSchedule
    private var focusSettingsRevision = 0
    var pullRequests: [WorkItem] = [] {
        didSet { rememberRepositories() }
    }
    var annotations: [String: Annotation] = [:]
    var rolloutAccount: String? {
        didSet {
            if oldValue != rolloutAccount {
                watches.cancel()
                cancelMergeCheck()
                cancelBatchCheck()
                verifiedBatch.removeAll()
                batchRevision = UUID()
                batchEditor = nil
            }
        }
    }
    var batches: [String: [RolloutBatch]] = [:]
    var mergeCheck: (account: String, pending: [String: Set<PullMembership>], task: Task<Void, Never>)?
    var mergeStatuses: [String: String] = [:]
    var mergeLookup: MergeLookup = GitHubClient.rolloutPull
    var batchRevision = UUID()
    var batchEditor: BatchEditor?
    private(set) var verifiedBatch: Set<String> = []
    private var batchCheck: (account: String, members: [String: UUID], task: Task<Void, Never>)?
    // Keep unverified reports across relaunches, but never carry them into another sign-in.
    private var pendingAccount = "pending:\(UUID())"
    private let rolloutDefaults: UserDefaults?
    private let boardDefaults: UserDefaults?
    private var boardUnreadOnly: Bool {
        didSet { boardDefaults?.set(boardUnreadOnly, forKey: "boardUnreadOnly") }
    }
    private var boardHideRequested: Bool {
        didSet { boardDefaults?.set(boardHideRequested, forKey: "boardHideRequested") }
    }
    private var hiddenRepositories: Set<String> {
        didSet { boardDefaults?.set(hiddenRepositories.sorted(), forKey: "hiddenRepositories") }
    }
    private var knownRepositories: Set<String> = [] {
        didSet { boardDefaults?.set(knownRepositories.sorted(), forKey: "knownRepositories") }
    }
    private(set) var boardTabs: [BoardTab] = [] {
        didSet {
            guard let boardDefaults else { return }
            do {
                boardDefaults.set(try JSONEncoder().encode(boardTabs), forKey: "boardTabs")
            } catch {
                errorMessage = "Couldn't save board tabs: \(error.localizedDescription)"
            }
        }
    }
    var sortMode: SortMode = .custom {
        didSet { UserDefaults.standard.set(sortMode.rawValue, forKey: "sortMode") }
    }
    var boardColorScheme: BoardColorScheme = .interactionBased {
        didSet { boardDefaults?.set(boardColorScheme.rawValue, forKey: BoardColorScheme.key) }
    }
    public var redacted = false {
        didSet { UserDefaults.standard.set(redacted, forKey: "redacted") }
    }
    var workflow: WorkflowPreferences {
        didSet {
            if !isPreview { workflow.save(to: .standard) }
            if !workflow.rolloutBatching {
                watches.cancel()
                cancelMergeCheck()
                batchEditor = nil
                batchRevision = UUID()
                cancelBatchCheck()
                verifiedBatch.removeAll()
            }
        }
    }
    var autoMode = false {
        didSet {
            UserDefaults.standard.set(autoMode, forKey: "autoMode")
            if autoMode { runAuto() }
        }
    }
    private var autoFired: [String: String] = [:]
    private var autoAutofixRuns: [String: Int] = [:]
    var lastAuto: [String: String] = [:]

    public private(set) var isLoading = false
    public var errorMessage: String?
    var lastRefreshed: Date?
    var recentEmoji: [String] = []
    var requestingCopilot: Set<String> = []
    var rerunningChecks: Set<String> = []
    private(set) var merging: Set<String> = []
    private var refreshAfterMerge = false
    var signedIn: Bool {
        didSet {
            if !signedIn {
                showAllRepositories()
                boardUnreadOnly = false
                boardHideRequested = false
                boardTabs = []
                knownRepositories = []
            }
            isLoading = false
            cancelBatchCheck()
            verifiedBatch.removeAll()
            rolloutAccount = nil
            pendingBuildReports.removeAll()
            pendingAccount = "pending:\(UUID())"
            rolloutDefaults?.set(pendingAccount, forKey: "pendingRolloutAccount")
        }
    }
    var agentRuns: [String: AgentRun] = [:]
    private(set) var pendingBuildReports: [String: AgentClient.AgentTask] = [:]
    var codespaceTests: [String: CodespaceTest] = [:]
    var chats: [String: ChatThread] = [:]
    var sheet: SheetRequest?
    let codespaces: CodespacePools
    private var testedOn: [String: String] = [:]
    private var copilotRequestedAt: [String: Date] = [:]
    private var remoteSyncedAt: [String: Date] = [:]
    let commands: CLIRunner.Commands
    private let chatStore: ChatStore
    private let testStore: CodespaceTestStore
    private let isPreview: Bool
    private(set) var agentDisabled: Set<String> = []
    private(set) var buildDisabled: Set<String> = []
    private(set) var testsDisabledRepos: Set<String> = []
    private let agentStore: AgentStore
    private var agentPoller: Task<Void, Never>?
    var signIn: SignInProgress?
    private var signInTask: Task<Void, Never>?
    public static let shared = AppState()
    private(set) var installed: [any PullListPlugin] = []
    private var disabledPlugins: Set<String> = [] {
        didSet { UserDefaults.standard.set(Array(disabledPlugins).sorted(), forKey: "disabledPlugins") }
    }
    private var userLanes: [LaneSpec] = []
    private var hasSyncedThisLaunch = false

    private let storeURL: URL
    private let cacheURL: URL
    private let lanesURL: URL

    init(previewItems: [WorkItem]? = nil, previewDefaults: UserDefaults? = nil,
         ssh: @escaping CodespaceRunner.SSH = CodespaceRunner.ssh) {
        let base = previewItems == nil ? Storage.directory
            : FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        isPreview = previewItems != nil
        watches = WatchSchedule(defaults: previewItems == nil ? .standard : previewDefaults)
        commands = CLIRunner.Commands(ssh: ssh)
        chatStore = ChatStore(directory: base)
        testStore = CodespaceTestStore(directory: previewItems == nil ? base : nil)
        storeURL = base.appendingPathComponent("annotations.json")
        agentStore = AgentStore(directory: base)
        cacheURL = base.appendingPathComponent("pull-requests.json")
        lanesURL = base.appendingPathComponent("lanes.json")
        rolloutDefaults = previewItems == nil ? .standard : nil
        let defaults = previewItems == nil ? UserDefaults.standard : previewDefaults
        boardDefaults = defaults
        boardUnreadOnly = defaults?.bool(forKey: "boardUnreadOnly") ?? false
        boardHideRequested = defaults?.bool(forKey: "boardHideRequested") ?? false
        if let defaults { boardColorScheme = .load(from: defaults) }
        let hidden = Set((defaults?.stringArray(forKey: "hiddenRepositories") ?? []).map { $0.lowercased() })
        hiddenRepositories = hidden
        knownRepositories = Set(defaults?.stringArray(forKey: "knownRepositories") ?? []).union(hidden)
        if let data = defaults?.data(forKey: "boardTabs") {
            do {
                boardTabs = try JSONDecoder().decode([BoardTab].self, from: data)
            } catch {
                errorMessage = "Couldn't load board tabs: \(error.localizedDescription)"
            }
        }

        if let previewItems {
            rolloutAccount = "preview"
            signedIn = true
            workflow = WorkflowPreferences()
            codespaces = CodespacePools(defaults: previewDefaults ?? .standard, loadSaved: false)
            pullRequests = previewItems
            rememberRepositories()
            return
        }

        signedIn = Auth.token() != nil
        codespaces = CodespacePools()
        testedOn = UserDefaults.standard.dictionary(forKey: "testedOn") as? [String: String] ?? [:]
        workflow = WorkflowPreferences.load(defaults: .standard, directory: base)
        if signedIn, let pending = rolloutDefaults?.string(forKey: "pendingRolloutAccount") {
            pendingAccount = pending
        } else {
            rolloutDefaults?.set(pendingAccount, forKey: "pendingRolloutAccount")
        }
        AgentDispatch.migrate()

        if let raw = UserDefaults.standard.string(forKey: "sortMode"),
           let mode = SortMode(rawValue: raw) {
            sortMode = mode
        }
        recentEmoji = UserDefaults.standard.stringArray(forKey: "recentEmoji") ?? defaultEmoji
        agentDisabled = Set(UserDefaults.standard.stringArray(forKey: "agentDisabled") ?? [])
        buildDisabled = Set(UserDefaults.standard.stringArray(forKey: "buildDisabled") ?? [])
        testsDisabledRepos = Set(UserDefaults.standard.stringArray(forKey: "testsDisabledRepos") ?? [])
        redacted = UserDefaults.standard.bool(forKey: "redacted")
        autoMode = UserDefaults.standard.bool(forKey: "autoMode")
        autoFired = UserDefaults.standard.dictionary(forKey: "autoFired") as? [String: String] ?? [:]
        autoAutofixRuns = UserDefaults.standard.dictionary(forKey: "autoAutofixRuns") as? [String: Int] ?? [:]
        disabledPlugins = Set(UserDefaults.standard.stringArray(forKey: "disabledPlugins") ?? [])
        load()
        loadLanes()
        if let data = try? Data(contentsOf: cacheURL) { loadCache(data) }
        agentRuns = agentStore.load().filter { $0.value.error != "the agent cancelled" }
        bindRolloutRuns(from: nil, to: rolloutAccount ?? pendingAccount)
        sweepInterruptedCLIRuns()
        codespaceTests = testStore.load()
        chats = chatStore.load()
        for (key, test) in codespaceTests where test.status == .running && test.base == nil {
            codespaceTests[key]?.status = .interrupted
            codespaceTests[key]?.summary = CLIRunner.interrupted
        }
        for (key, chat) in chats where chat.base != nil && !CLIRunner.isAlive(chat.base!) && CLIRunner.outcome(chat.base!) == nil {
            chats[key]?.base = nil
            chats[key]?.messages.append(.init(role: .error, text: CLIRunner.interrupted, date: Date()))
        }
        observeFocus()
        do { try watches.restore() }
        catch { errorMessage = "Couldn't restore Watch coverage: \(error.localizedDescription)" }
        Task { [weak self] in
            while self != nil && !Task.isCancelled {
                self?.updateWatches()
                try await Task.sleep(for: .seconds(10))
            }
        }
    }

    func updateWatches() {
        guard !isPreview else { return }
        watches.tick(state: self, synced: hasSyncedThisLaunch) { try await self.runWatch($0) }
    }

    public func install(_ plugins: [any PullListPlugin]) {
        installed = plugins
        for plugin in plugins { plugin.attach(to: self) }
        let cached = pullRequests
        let enabled = self.plugins
        Task {
            for plugin in enabled { await plugin.refreshed(cached, details: [:]) }
        }
    }

    var plugins: [any PullListPlugin] {
        installed.filter { !disabledPlugins.contains($0.id) }
    }

    func isEnabled(_ plugin: any PullListPlugin) -> Bool {
        !disabledPlugins.contains(plugin.id)
    }

    func setEnabled(_ plugin: any PullListPlugin, _ enabled: Bool) {
        guard isEnabled(plugin) != enabled else { return }
        if enabled { disabledPlugins.remove(plugin.id) } else { disabledPlugins.insert(plugin.id) }
        Task { await refresh() }
    }

    var lanes: [LaneSpec] {
        let overridden = Set(userLanes.map(\.id))
        return plugins.flatMap(\.lanes).filter { !overridden.contains($0.id) } + userLanes
    }

    var visibleLanes: [LaneSpec] {
        lanes.filter { $0.hidden != true }
    }

    var redactionTerms: [String] {
        plugins.flatMap(\.redactionTerms) + lanes.flatMap { $0.redact ?? [] }
    }

    var isShowingCache: Bool {
        lastRefreshed != nil && !pullRequests.isEmpty && !hasSyncedThisLaunch
    }

    var issueRepositorySuggestions: [String] {
        var counts: [String: Int] = [:]
        var seen = Set<String>()
        for item in pullRequests {
            guard let scope = RepositoryScope(repository: item.repo), seen.insert(item.id).inserted else { continue }
            counts[scope.rawValue, default: 0] += 1
        }
        return counts.sorted {
            $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
        }.prefix(10).map(\.key)
    }

    func rememberEmoji(_ emoji: String) {
        guard !emoji.isEmpty else { return }
        var updated = recentEmoji.filter { $0 != emoji }
        updated.insert(emoji, at: 0)
        recentEmoji = Array(updated.prefix(20))
        UserDefaults.standard.set(recentEmoji, forKey: "recentEmoji")
    }

    private func rememberRepositories() {
        guard signedIn else { return }
        let added = Set(pullRequests.map { $0.repo.lowercased() }).subtracting(knownRepositories)
        guard !added.isEmpty else { return }
        for index in boardTabs.indices where boardTabs[index].includeNew {
            boardTabs[index].visible.formUnion(added)
        }
        knownRepositories.formUnion(added)
    }

    func boardTab(_ id: UUID?) -> BoardTab? {
        boardTabs.first { $0.id == id }
    }

    func createTab(_ name: String, copying source: UUID?, includeNew: Bool) -> UUID? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard signedIn, !name.isEmpty, source == nil || boardTab(source) != nil else { return nil }
        let visible = boardTab(source)?.visible ?? knownRepositories.subtracting(hiddenRepositories)
        let id = UUID()
        boardTabs.append(BoardTab(id: id, name: name, includeNew: includeNew, visible: visible,
                                  unreadOnly: unreadOnly(in: source), hideRequested: hideRequested(in: source)))
        return id
    }

    @discardableResult
    func renameTab(_ id: UUID, to name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let index = boardTabs.firstIndex(where: { $0.id == id }) else { return false }
        boardTabs[index].name = name
        return true
    }

    func removeTab(_ id: UUID) {
        boardTabs.removeAll { $0.id == id }
    }

    @discardableResult
    func setIncludeNew(_ include: Bool, in id: UUID) -> Bool {
        guard let index = boardTabs.firstIndex(where: { $0.id == id }) else { return false }
        boardTabs[index].includeNew = include
        return true
    }

    var boardRepositories: [BoardRepository] { repositories(in: nil) }

    func repositories(in id: UUID?) -> [BoardRepository] {
        let tab = boardTab(id)
        var seen = Set<String>()
        return pullRequests.compactMap { item -> BoardRepository? in
            let key = item.repo.lowercased()
            guard seen.insert(key).inserted else { return nil }
            return BoardRepository(name: item.repo, visible: isRepositoryVisible(item.repo, in: tab))
        }.sorted { $0.name.caseInsensitiveCompare($1.name) == .orderedAscending }
    }

    @discardableResult
    func setRepository(_ name: String, visible: Bool, in id: UUID? = nil) -> Bool {
        let key = name.lowercased()
        guard pullRequests.contains(where: { $0.repo.lowercased() == key }) else { return false }
        if let id {
            guard let index = boardTabs.firstIndex(where: { $0.id == id }) else { return false }
            if visible { boardTabs[index].visible.insert(key) } else { boardTabs[index].visible.remove(key) }
        } else if visible { hiddenRepositories.remove(key) } else { hiddenRepositories.insert(key) }
        return true
    }

    func showAllRepositories(in id: UUID? = nil) {
        if let id {
            guard let index = boardTabs.firstIndex(where: { $0.id == id }) else { return }
            boardTabs[index].visible = knownRepositories
        } else {
            hiddenRepositories.removeAll()
        }
    }

    func isRepositoryVisible(_ name: String, in tab: BoardTab? = nil) -> Bool {
        let key = name.lowercased()
        return tab?.visible.contains(key) ?? !hiddenRepositories.contains(key)
    }

    func unreadOnly(in id: UUID?) -> Bool {
        guard let tab = boardTab(id) else { return boardUnreadOnly }
        return tab.unreadOnly ?? false
    }

    @discardableResult
    func setUnreadOnly(_ enabled: Bool, in id: UUID?) -> Bool {
        guard signedIn else { return false }
        if let id {
            guard let index = boardTabs.firstIndex(where: { $0.id == id }) else { return false }
            boardTabs[index].unreadOnly = enabled
        } else {
            boardUnreadOnly = enabled
        }
        return true
    }

    func hideRequested(in id: UUID?) -> Bool {
        guard let tab = boardTab(id) else { return boardHideRequested }
        return tab.hideRequested ?? false
    }

    @discardableResult
    func setHideRequested(_ enabled: Bool, in id: UUID?) -> Bool {
        guard signedIn else { return false }
        if let id {
            guard let index = boardTabs.firstIndex(where: { $0.id == id }) else { return false }
            boardTabs[index].hideRequested = enabled
        } else {
            boardHideRequested = enabled
        }
        return true
    }

    func boardRows(collapsed: Set<String> = [], search: String = "", in id: UUID? = nil) -> [BoardRow] {
        let tab = boardTab(id)
        let unread = unreadOnly(in: id)
        let hide = hideRequested(in: id)
        let visible = sorted.filter {
            isRepositoryVisible($0.repo, in: tab) && (!unread || isUnread($0)) &&
                (!hide || $0.isIssue || mainPill(for: $0)?.isRequested != true)
        }
        return BoardRow.rows(visible, collapsed: collapsed, search: search, annotations: annotations)
    }

    var sorted: [WorkItem] {
        switch sortMode {
        case .custom:
            return pullRequests.sorted {
                let a = annotation(for: $0).order
                let b = annotation(for: $1).order
                return a == b ? $0.key < $1.key : a < b
            }
        case .priority:
            return pullRequests.sorted {
                let a = annotation(for: $0).priority
                let b = annotation(for: $1).priority
                return a == b ? $0.updatedAt > $1.updatedAt : a == .normal
            }
        case .repository:
            return pullRequests.sorted {
                $0.repo == $1.repo ? $0.number < $1.number : $0.repo < $1.repo
            }
        case .updated:
            return pullRequests.sorted { $0.updatedAt > $1.updatedAt }
        }
    }

    public func annotation(for pr: WorkItem) -> Annotation {
        annotations[pr.key] ?? Annotation(order: Int.max / 2)
    }

    public func update(_ pr: WorkItem, _ mutate: (inout Annotation) -> Void) {
        var current = annotation(for: pr)
        mutate(&current)
        annotations[pr.key] = current
        save()
    }

    func reviewDisplay(for pr: WorkItem) -> ReviewDisplay {
        if pr.isDraft { return .draft }
        if reviewRequested(for: pr) != nil { return .requested }
        return .state(pr.review)
    }

    func canRequestReview(_ pr: WorkItem) -> Bool {
        !pr.isDraft && pr.review == .reviewRequired
    }

    func reviewRequested(for pr: WorkItem) -> Date? {
        guard !pr.isDraft, pr.review == .reviewRequired else { return nil }
        return annotation(for: pr).reviewRequestedAt
    }

    func toggleReviewRequested(_ pr: WorkItem) {
        guard canRequestReview(pr) else { return }
        update(pr) { $0.reviewRequestedAt = $0.reviewRequestedAt == nil ? Date() : nil }
    }

    func move(_ rows: [BoardRow], from offsets: IndexSet, to destination: Int) {
        guard let first = offsets.first, case .item = rows[first].content else { return }
        var items = sorted
        BoardRow.move(&items, visible: rows, from: offsets, to: destination)
        for (index, pr) in items.enumerated() {
            var current = annotation(for: pr)
            current.order = index
            annotations[pr.key] = current
        }
        sortMode = .custom
        save()
    }

    private func saveBatches() {
        batchRevision = UUID()
        batchEditor = nil
        if let account = rolloutAccount { reconcileRollout(account: account) }
        if !isPreview { refreshMerges(lookup: mergeLookup) }
        save()
    }

    @discardableResult
    func createBatch(_ name: String, adding issue: WorkItem? = nil) -> UUID? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard signedIn, workflow.rolloutBatching, let account = rolloutAccount, !name.isEmpty else { return nil }
        var batch = RolloutBatch(name: name)
        if let issue {
            guard issue.isIssue, !isBatched(issue) else { return nil }
            batch.members[issue.key] = .init(title: issue.title)
            markAssigned(issue)
        }
        batches[account, default: []].append(batch)
        saveBatches()
        return batch.id
    }

    private func markAssigned(_ issue: WorkItem) {
        annotations[issue.key]?.batchedForRollout = false
        if !isShowingCache, errorMessage == nil { verifiedBatch.insert(issue.key) }
    }

    @discardableResult
    func renameBatch(_ id: UUID, to name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard signedIn, workflow.rolloutBatching, let account = rolloutAccount, !name.isEmpty,
              let index = batches[account]?.firstIndex(where: { !$0.closed && $0.id == id }) else { return false }
        batches[account]?[index].name = name
        saveBatches()
        return true
    }

    @discardableResult
    func closeBatch(_ id: UUID) -> Bool {
        guard signedIn, workflow.rolloutBatching, let account = rolloutAccount,
              let index = batches[account]?.firstIndex(where: { !$0.closed && $0.id == id }) else { return false }
        verifiedBatch.subtract(batches[account, default: []][index].members.keys)
        batches[account]?[index].closed = true
        watches.close(account: account, id: id.uuidString)
        saveWatches()
        saveBatches()
        return true
    }

    @discardableResult
    func assign(_ key: String, to destination: UUID?, issue: WorkItem? = nil) -> Bool {
        guard signedIn, workflow.rolloutBatching, let account = rolloutAccount else { return false }
        let target = batches[account]?.firstIndex { !$0.closed && $0.id == destination }
        guard destination == nil || target != nil else { return false }
        if let current = membership(key) {
            guard issue == nil, current.batch != destination,
                  let source = batches[account]?.firstIndex(where: { $0.id == current.batch }) else { return false }
            batches[account]?[source].members[current.key] = nil
            if let target {
                batches[account]?[target].members[current.key] = .init(title: current.member.title)
            } else {
                verifiedBatch.remove(current.key)
            }
        } else {
            guard let target, let issue, issue.isIssue, issue.key == key else { return false }
            batches[account]?[target].members[key] = .init(title: issue.title)
            markAssigned(issue)
        }
        saveBatches()
        return true
    }

    private func migrateBatches(account: String) {
        var batch = RolloutBatch(name: "Default")
        var claimed = Set<String>()
        for key in annotations.keys {
            let saved = annotations[key]?.rollouts[account]?.batchTitle
            guard saved != nil || annotations[key]?.batchedForRollout == true else { continue }
            annotations[key]?.batchedForRollout = false
            annotations[key]?.rollouts[account]?.batchTitle = nil
            if membership(key) == nil, claimed.insert(key.lowercased()).inserted {
                batch.members[key] = .init(title: saved ?? "")
            }
        }
        if !batch.members.isEmpty {
            batches[account, default: []].append(batch)
            saveBatches()
        }
    }

    private func cancelBatchCheck() {
        batchCheck?.task.cancel()
        batchCheck = nil
    }

    @discardableResult
    func refreshBatch(lookup: @escaping @MainActor (String) async throws -> GitHubClient.BatchIssue = GitHubClient.batchIssue) -> Task<Void, Never>? {
        guard signedIn, let account = rolloutAccount else { return nil }
        let open = Dictionary(pullRequests.filter(\.isIssue).map { ($0.key.lowercased(), $0.title) },
                              uniquingKeysWith: { first, _ in first })
        migrateBatches(account: account)
        reconcileRollout(account: account)
        guard workflow.rolloutBatching else { return nil }
        var missing: [String: UUID] = [:]
        for batch in activeBatches {
            for (key, member) in batch.members {
                if let title = open[key.lowercased()] {
                    if title != member.title { updateBatchTitle(key, account: account, batch: batch.id, title: title) }
                    verifiedBatch.insert(key)
                } else {
                    missing[key] = member.id
                }
            }
        }
        if let batchCheck, batchCheck.account == account, batchCheck.members == missing {
            return batchCheck.task
        }
        cancelBatchCheck()
        guard !missing.isEmpty else { return nil }
        let task = Task {
            let pending = Array(missing)
            let maxConcurrent = 4
            for start in stride(from: 0, to: pending.count, by: maxConcurrent) {
                guard !Task.isCancelled else { return }
                await withTaskGroup(of: Void.self) { group in
                    for (key, member) in pending[start..<min(start + maxConcurrent, pending.count)] {
                        group.addTask {
                            await self.verifyBatchIssue(key, member: member, account: account, lookup: lookup)
                        }
                    }
                }
            }
            if !Task.isCancelled { batchCheck = nil }
        }
        batchCheck = (account, missing, task)
        return task
    }

    private func updateBatchTitle(_ key: String, account: String, batch: UUID, title: String) {
        if let index = batches[account]?.firstIndex(where: { $0.id == batch }) {
            batches[account]?[index].members[key]?.title = title
        }
    }

    private func verifyBatchIssue(_ key: String, member: UUID, account: String,
                                  lookup: @MainActor (String) async throws -> GitHubClient.BatchIssue) async {
        func current() -> Bool {
            !Task.isCancelled && rolloutAccount == account && membership(key)?.member.id == member &&
                !pullRequests.contains(where: { $0.isIssue && $0.key.lowercased() == key.lowercased() })
        }
        guard current() else { return }
        do {
            let issue = try await lookup(key)
            guard current(), let batch = membership(key)?.batch else { return }
            switch issue {
            case .open(let title):
                updateBatchTitle(key, account: account, batch: batch, title: title)
                verifiedBatch.insert(key)
                save()
            case .closed:
                assign(key, to: nil)
            }
        } catch is SignedOut {
            if current() { signOut() }
        } catch {
            if current() { verifiedBatch.remove(key) }
        }
    }

    public func refresh() async {
        await refresh { try await GitHubClient.fetch(lanes: lanes, hiddenIssueTypes: workflow.hiddenTypeNames) }
    }

    func refresh(fetch: () async throws -> GitHubClient.Fetched) async {
        guard signedIn, !isLoading else { return }
        let session = pendingAccount
        refreshCodespacePool()
        isLoading = true
        defer {
            if session == pendingAccount {
                isLoading = false
                if refreshAfterMerge {
                    refreshAfterMerge = false
                    Task { await refresh() }
                }
            }
        }
        errorMessage = nil
        do {
            let fetched = try await fetch()
            guard session == pendingAccount else { return }
            guard let account = fetched.account else { throw GitHubError(message: "couldn't verify the GitHub account") }
            if rolloutAccount == nil {
                annotations.claimRollouts(from: pendingAccount, for: account)
                bindRolloutRuns(from: pendingAccount, to: account)
            }
            let items = rolloutAccount == account ? retainingCI(on: fetched.items) : fetched.items
            rolloutAccount = account
            if let warning = fetched.warnings.first {
                errorMessage = "github hid some results: \(warning)"
            }
            pullRequests = items
            seedOrdering(for: pullRequests)
            annotations.linkPulls(pullRequests, account: account)
            migrateBatches(account: account)
            reconcileRollout(account: account)
            save()
            for plugin in plugins {
                await plugin.refreshed(pullRequests, details: fetched.details)
                guard session == pendingAccount else { return }
            }
            clearSettledReviewRequests(for: pullRequests)
            lastRefreshed = Date()
            hasSyncedThisLaunch = true
            saveCache()
            retryQueuedReruns()
            refreshBatch()
            updateWatches()
            if !isPreview { refreshMerges(lookup: mergeLookup) }
            save()
            runAuto()
        } catch {
            guard session == pendingAccount else { return }
            if error is SignedOut { return signOut() }
            cancelBatchCheck()
            verifiedBatch.removeAll()
            errorMessage = GitHubClient.friendlyMessage(error)
        }
    }

    func beginSignIn() {
        signInTask?.cancel()
        signIn = .starting
        signInTask = Task { [weak self] in
            do {
                let code = try await Auth.startDeviceFlow()
                guard let self, !Task.isCancelled else { return }
                self.signIn = .waiting(code: code.user_code, url: code.verification_uri)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(code.user_code, forType: .string)
                if let url = URL(string: code.verification_uri) { NSWorkspace.shared.open(url) }

                let token = try await Auth.waitForToken(code)
                guard !Task.isCancelled else { return }
                try Auth.store(token)
                self.signIn = nil
                self.signedIn = true
                await self.refresh()
            } catch is CancellationError {
                self?.signIn = nil
            } catch {
                self?.signIn = .failed(error.localizedDescription)
            }
        }
    }

    func useToken(_ raw: String) async throws {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return }
        cancelSignIn()
        _ = try await Auth.validate(token)
        try Auth.store(token)
        signedIn = true
        await refresh()
    }

    func cancelSignIn() {
        signInTask?.cancel()
        signInTask = nil
        signIn = nil
    }

    func signOut() {
        focus.reset()
        Auth.signOut()
        signedIn = false
        pullRequests = []
        lastRefreshed = nil
        hasSyncedThisLaunch = false
        errorMessage = nil
        try? FileManager.default.removeItem(at: cacheURL)
    }

    func progressInput(for pr: WorkItem) -> ProgressInput {
        let note = annotation(for: pr)
        var input = ProgressInput(pr: withPendingCopilot(pr), review: reviewDisplay(for: pr), workflow: workflow)
        input.run = agentRuns[pr.key]
        input.pendingFeedback = pr.pendingFeedback(in: note)
        input.agentsAllowed = canRunAgent(pr)
        input.buildDisabled = buildDisabled.contains(pr.key)
        input.autofixCapped = (autoAutofixRuns[pr.key] ?? 0) >= Progression.autofixCap
        input.working = plugins.contains { $0.isWorking(on: pr) }
        input.elsewhere = note.workingElsewhere
        input.blocked = note.priority == .blocked
        input.batchedForRollout = isBatched(pr)
        input.test = codespaceTests[pr.key]
        input.chat = chats[pr.key]
        input.testable = canTest(pr) || input.test?.status == .running
        if let latest = pr.lastFeedbackAt {
            input.unseenFeedback = latest > (note.lastSeenFeedbackAt ?? .distantFuture)
        }
        input.extra = plugins.lazy.compactMap { $0.attention(for: pr) }.first
        return input
    }

    func step(for pr: WorkItem) -> Step? {
        Progression.current(progressInput(for: pr))
    }

    func step(for pill: Step.Pill, of pr: WorkItem) -> Step? {
        Progression.step(for: pill, progressInput(for: pr))
    }

    func attention(for pr: WorkItem) -> String? {
        guard let step = step(for: pr), step.engage else { return nil }
        return step.reason
    }

    func isUnread(_ item: WorkItem) -> Bool {
        focus.key != item.key && attention(for: item) != nil
    }

    func perform(_ action: Step.Action, on pr: WorkItem, auto: Bool = false) {
        switch action {
        case .rerunChecks: Task { await rerunChecks(pr) }
        case .autofix: startAgent(pr, auto: auto)
        case .requestCopilot:
            Task { await requestCopilotReview(pr) }
        case .openPR: open(pr)
        case .markReviewRequested: toggleReviewRequested(pr)
        case .batchForRollout, .unbatchForRollout:
            guard !auto, signedIn, pr.isIssue, workflow.rolloutBatching, rolloutAccount != nil else { return }
            if action == .batchForRollout {
                guard !isBatched(pr) else { return }
                if activeBatches.count == 1, let batch = activeBatches.first {
                    assign(pr.key, to: batch.id, issue: pr)
                } else {
                    batchEditor = BatchEditor(revision: batchRevision, issue: pr)
                }
            } else {
                assign(pr.key, to: nil)
            }
        case .plan: startAgent(pr, auto: auto)
        case .build: startBuild(pr)
        case .approveWorkflows: Task { await approveWorkflows(pr) }
        case .testCodespace: startTest(pr)
        case .fixTest: fixTest(pr, auto: auto)
        case .skipTest: skipTest(pr)
        }
    }

    func canAutoRun(_ step: Step, on pr: WorkItem) -> Bool {
        guard autoMode, step.auto, let action = step.action,
              action != .testCodespace || canTest(pr) else { return false }
        if step.pill == .checks && investigatingSameCI(as: pr) { return false }
        return autoFired[pr.key] != step.autoStamp(for: pr)
    }

    func runAuto() {
        guard autoMode, signedIn else { return }
        var changed = false
        for pr in pullRequests {
            guard let step = step(for: pr), canAutoRun(step, on: pr), let action = step.action else { continue }
            autoFired[pr.key] = step.autoStamp(for: pr)
            lastAuto[pr.key] = "auto: \(step.reason)"
            changed = true
            perform(action, on: pr, auto: true)
        }
        if changed { UserDefaults.standard.set(autoFired, forKey: "autoFired") }
    }

    private func resetAutoCount(_ pr: WorkItem) {
        guard autoAutofixRuns[pr.key] != nil else { return }
        autoAutofixRuns[pr.key] = nil
        UserDefaults.standard.set(autoAutofixRuns, forKey: "autoAutofixRuns")
    }

    func markSeen(_ pr: WorkItem) {
        guard let latest = pr.lastFeedbackAt else { return }
        guard annotation(for: pr).lastSeenFeedbackAt ?? .distantPast < latest else { return }
        update(pr) { $0.lastSeenFeedbackAt = latest }
    }

    func open(_ pr: WorkItem) {
        markSeen(pr)
        if let url = URL(string: pr.url) { NSWorkspace.shared.open(url) }
    }

    func mergeFromWeb(_ form: [String: String]) async -> String? {
        guard let key = form["key"], let offer = pullRequests.first(where: { $0.key == key })?.mergeOffer,
              let action = offer.confirmedAction(form) else { return Self.mergeChanged }
        return await merge(offer, action: action)
    }

    private static let mergeChanged = "This pull request changed. Check the board and confirm again."

    func merge(_ offer: MergeOffer, action: MergeAction,
               recheck: (String, [LaneSpec]) async throws -> MergeOffer? = GitHubClient.mergeOffer,
               submit: (MergeOffer, MergeAction) async throws -> Void = { try await GitHubClient.submitMerge($0, action: $1) },
               recorded: (MergeOffer, MergeAction) async throws -> Bool = GitHubClient.mergeRecorded
    ) async -> String? {
        guard signedIn, offer.actions.contains(action),
              pullRequests.first(where: { $0.id == offer.id })?.mergeOffer == offer else { return Self.mergeChanged }
        guard merging.insert(offer.id).inserted else { return "A merge request is already in progress." }
        defer { merging.remove(offer.id) }
        let session = pendingAccount
        var failure: String?
        var submitted = false
        do {
            let latest = try await recheck(offer.id, lanes)
            guard session == pendingAccount else { return Self.mergeChanged }
            if latest == offer, pullRequests.first(where: { $0.id == offer.id })?.mergeOffer == offer {
                submitted = true
                try await submit(offer, action)
            } else {
                failure = Self.mergeChanged
            }
        } catch where submitted {
            guard session == pendingAccount else { return Self.mergeChanged }
            let message = "Couldn't confirm \(offer.key). Check GitHub before trying again. \(error.localizedDescription)"
            do {
                if try await !recorded(offer, action) { failure = message }
            } catch {
                failure = "\(message) \(error.localizedDescription)"
            }
        } catch {
            failure = "Couldn't recheck \(offer.key). Nothing submitted. \(error.localizedDescription)"
        }
        guard session == pendingAccount else { return Self.mergeChanged }
        if !isPreview {
            if isLoading { refreshAfterMerge = true }
            else { await refresh() }
        }
        return failure
    }

    func approveWorkflows(_ pr: WorkItem) async {
        guard let ids = pr.pendingWorkflowRuns, !ids.isEmpty, !rerunningChecks.contains(pr.id) else { return }
        rerunningChecks.insert(pr.id)
        defer { rerunningChecks.remove(pr.id) }
        if await !GitHubClient.approveWorkflowRuns(repo: pr.repo, ids: ids) {
            open(pr)
        }
        try? await Task.sleep(for: .seconds(3))
        await refresh()
    }

    struct QueuedRerun {
        let targets: [RerunTarget]
        let headOid: String?
        let since: Date
    }

    var queuedReruns: [String: QueuedRerun] = [:]

    func rerunChecks(_ pr: WorkItem) async {
        guard let current = pullRequests.first(where: { $0.id == pr.id }), current.headOid == pr.headOid,
              current.canRerunChecks, let targets = current.rerunTargets, targets == pr.rerunTargets,
              !rerunningChecks.contains(pr.id) else { return }
        rerunningChecks.insert(pr.id)
        defer { rerunningChecks.remove(pr.id) }
        do {
            try await GitHubClient.rerun(repo: pr.repo, targets: targets)
            queuedReruns[pr.key] = nil
            try? await Task.sleep(for: .seconds(4))
            await refresh()
        } catch {
            if queuedReruns[pr.key] == nil {
                queuedReruns[pr.key] = QueuedRerun(targets: targets, headOid: pr.headOid, since: Date())
            }
            WebServer.log("rerun on \(pr.key) queued: \(GitHubClient.friendlyMessage(error))")
        }
    }

    private func retryQueuedReruns() {
        for (key, queued) in queuedReruns {
            guard let pr = pullRequests.first(where: { $0.key == key }), pr.headOid == queued.headOid,
                  Date().timeIntervalSince(queued.since) < 1800, pr.canRerunChecks, pr.rerunTargets == queued.targets
            else {
                queuedReruns[key] = nil
                continue
            }
            guard agentRuns[key]?.blocked(on: pr) != true, !rerunningChecks.contains(pr.id) else { continue }
            rerunningChecks.insert(pr.id)
            Task {
                defer { self.rerunningChecks.remove(pr.id) }
                do {
                    try await GitHubClient.rerun(repo: pr.repo, targets: queued.targets)
                    self.queuedReruns[key] = nil
                    WebServer.log("queued rerun on \(key) started")
                } catch {
                    if Date().timeIntervalSince(queued.since) >= 1780 {
                        self.errorMessage = "couldn't rerun \(key): \(GitHubClient.friendlyMessage(error))"
                    }
                }
            }
        }
    }

    func requestCopilotReview(_ pr: WorkItem) async {
        guard workflow.requestsCopilot, withPendingCopilot(pr).canRequestCopilot,
              !requestingCopilot.contains(pr.id) else { return }
        requestingCopilot.insert(pr.id)
        copilotRequestedAt[pr.key] = Date()
        defer { requestingCopilot.remove(pr.id) }
        do {
            try await GitHubClient.requestCopilotReview(repo: pr.repo, number: pr.number)
            try? await Task.sleep(for: .seconds(2))
            await refresh()
        } catch {
            copilotRequestedAt[pr.key] = nil
            errorMessage = error.localizedDescription
        }
    }

    /// GitHub takes a while to list a new Copilot request, so a request made here counts as a pending review until Copilot's next review lands (or 10 minutes pass).
    func withPendingCopilot(_ pr: WorkItem) -> WorkItem {
        guard pr.copilot != .running, let asked = copilotRequestedAt[pr.key], Date().timeIntervalSince(asked) < 600,
              (pr.copilotReviewedAt ?? .distantPast) < asked
        else { return pr }
        var shown = pr
        shown.copilot = .running
        return shown
    }

    func testsDisabled(in repo: String) -> Bool {
        testsDisabledRepos.contains(repo.lowercased())
    }

    func setTestsDisabled(in repo: String, _ disabled: Bool) {
        if disabled { testsDisabledRepos.insert(repo.lowercased()) } else { testsDisabledRepos.remove(repo.lowercased()) }
        UserDefaults.standard.set(testsDisabledRepos.sorted(), forKey: "testsDisabledRepos")
    }

    func isAgentDisabled(_ pr: WorkItem) -> Bool {
        agentDisabled.contains(pr.key)
    }

    func setAgentDisabled(_ pr: WorkItem, _ disabled: Bool) {
        if disabled {
            clearAgentRun(pr)
            agentDisabled.insert(pr.key)
        } else {
            agentDisabled.remove(pr.key)
        }
        UserDefaults.standard.set(agentDisabled.sorted(), forKey: "agentDisabled")
    }

    func canRunAgent(_ pr: WorkItem) -> Bool {
        guard !isAgentDisabled(pr) else { return false }
        return pr.baseRef != nil && (pr.isIssue || pr.originHead != nil)
    }

    func startAgent(_ pr: WorkItem, auto: Bool = false) {
        if auto, !pr.isIssue {
            autoAutofixRuns[pr.key, default: 0] += 1
            UserDefaults.standard.set(autoAutofixRuns, forKey: "autoAutofixRuns")
        } else if !auto {
            resetAutoCount(pr)
        }
        launchAgent(pr, lastRound: nil, humanInput: nil, round: 1, previous: nil)
    }

    func continuePlan(_ pr: WorkItem, input: String) {
        guard let run = agentRuns[pr.key], run.kind == .plan, run.phase == .done, let state = run.planState else { return }
        launchAgent(pr, lastRound: state, humanInput: input, round: (run.round ?? 1) + 1, previous: snapshot(run))
    }

    func askAutofix(_ pr: WorkItem, request: String) {
        resetAutoCount(pr)
        let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, canRunAgent(pr), agentRuns[pr.key]?.isActive != true else { return }
        if let run = agentRuns[pr.key], run.kind != .plan, run.phase == .done, let issues = run.issues {
            launchAgent(pr, lastRound: AgentPrompt.autofixState(issues), humanInput: text, round: (run.round ?? 1) + 1, previous: nil, kind: .autofix)
        } else {
            launchAgent(pr, lastRound: nil, humanInput: text, round: 1, previous: nil, kind: .autofix)
        }
    }

    func continueAutofix(_ pr: WorkItem, input: String) {
        resetAutoCount(pr)
        guard let run = agentRuns[pr.key], run.kind != .plan, run.phase == .done, let issues = run.issues else { return }
        launchAgent(pr, lastRound: AgentPrompt.autofixState(issues), humanInput: input, round: (run.round ?? 1) + 1, previous: nil)
    }

    func retryPlan(_ pr: WorkItem) {
        guard let run = agentRuns[pr.key], run.kind == .plan, !run.isActive || run.resultPath != nil || run.cliBase != nil else { return }
        if let path = run.resultPath {
            LocalPlan.cleanUp(path)
            agentRuns[pr.key]?.phase = .failed
        }
        if let base = run.cliBase {
            commands.cleanUp(base, stopping: true)
            agentRuns[pr.key]?.cliBase = nil
            agentRuns[pr.key]?.phase = .failed
        }
        launchAgent(pr, lastRound: run.lastRoundInput, humanInput: run.humanInput, round: run.round ?? 1, previous: run.previous)
    }

    func setBuildDisabled(_ pr: WorkItem, _ disabled: Bool) {
        guard pr.isIssue else { return }
        if disabled { buildDisabled.insert(pr.key) } else { buildDisabled.remove(pr.key) }
        UserDefaults.standard.set(buildDisabled.sorted(), forKey: "buildDisabled")
    }

    func canBuild(_ pr: WorkItem) -> Bool {
        guard !buildDisabled.contains(pr.key), let run = agentRuns[pr.key],
              run.kind == .plan, run.phase == .done, run.path.kind != nil else { return false }
        return run.planStatus == .complete && run.planApproved == true && run.planState != nil && pr.baseRef != nil
    }

    func showsBuild(_ pr: WorkItem) -> Bool {
        guard let run = agentRuns[pr.key], run.kind == .plan, run.phase == .done else { return false }
        return canBuild(pr) || (run.buildStartedAt != nil && run.buildError == nil)
    }

    func setPlanApproved(_ pr: WorkItem, _ approved: Bool) {
        guard let run = agentRuns[pr.key], run.kind == .plan, run.phase == .done else { return }
        guard !approved || run.planStatus == .complete else { return }
        updateRun(pr.key) { $0.planApproved = approved ? true : nil }
    }

    func canSwitchPath(_ pr: WorkItem) -> Bool {
        guard !buildDisabled.contains(pr.key), let run = agentRuns[pr.key] else { return false }
        return run.kind == .plan && run.phase == .done && run.planState != nil && run.buildStartedAt == nil
    }

    func switchPath(_ pr: WorkItem, to next: PlanPath) {
        guard canSwitchPath(pr) else { return }
        updateRun(pr.key) { $0.pathOverride = next == $0.plannedPath ? nil : next }
    }

    func startBuild(_ pr: WorkItem) {
        guard canBuild(pr), let run = agentRuns[pr.key], (run.buildTaskURL == nil && run.buildStartedAt == nil) || run.buildError != nil,
              let base = pr.baseRef, let kind = run.path.kind
        else { return }
        let prompt = AgentPrompt.render(for: pr, kind: kind, plan: run.planState)
        let job = AgentDispatch.job(kind, for: pr.repo, pools: codespaces.pools)
        let model = job.model
        let key = pr.key
        updateRun(key) {
            $0.rolloutAccount = rolloutAccount ?? pendingAccount
            $0.buildTaskURL = nil
            $0.buildTaskState = nil
            $0.buildProgress = nil
            $0.buildOnMac = nil
            $0.buildInApp = nil
        }
        switch job.environment {
        case .cli:
            updateRun(key) {
                $0.buildStartedAt = Date()
                $0.buildError = nil
                $0.buildInApp = nil
                $0.buildOnMac = true
            }
            launchCLIBuild(pr, prompt: prompt, job: job)
            return
        case .app:
            let path = LocalPlan.launchBuild(for: pr, prompt: prompt, extraRepos: job.extraRepos, report: kind == .build)
            updateRun(key) {
                $0.buildStartedAt = Date()
                $0.buildResultPath = kind == .build ? path : nil
                $0.buildInApp = path != nil ? true : nil
                $0.buildError = path != nil ? nil : "couldn't open the Copilot app"
            }
            pollAgents()
            return
        case .codespace:
            updateRun(key) {
                $0.buildStartedAt = Date()
                $0.buildError = nil
                $0.buildInApp = nil
                $0.buildOnMac = true
            }
            launchCodespaceBuild(pr, prompt: prompt, job: job)
            return
        case .cloud:
            break
        }
        let startedAt = Date()
        updateRun(key) {
            $0.buildStartedAt = startedAt
            $0.buildError = nil
        }
        Task {
            let result: Result<AgentClient.AgentTask, Error>
            do {
                result = .success(try await AgentClient.start(repo: pr.repo, prompt: prompt, head: nil, base: base, model: model, createPullRequest: true))
            } catch {
                result = .failure(error)
            }
            finishCloudLaunch(key: key, startedAt: startedAt, result: result)
            pollAgents()
        }
    }

    func finishCloudLaunch(key: String, startedAt: Date, result: Result<AgentClient.AgentTask, Error>) {
        guard agentRuns[key]?.buildStartedAt == startedAt else { return }
        switch result {
        case .success(let task):
            updateRun(key) {
                $0.buildTaskURL = task.html_url
                $0.buildTaskID = task.id
                $0.buildTaskState = task.state
            }
        case .failure(let error):
            updateRun(key) { $0.buildError = GitHubClient.friendlyMessage(error) }
        }
    }

    private func launchCLIBuild(_ pr: WorkItem, prompt: String, job: AgentJob) {
        let key = pr.key
        let repos = [pr.repo] + job.extraRepos
        let hint = [pr.repo: pr.baseRef ?? ""]
        let model = job.model
        let branch = CLIRunner.buildBranch(for: pr, kind: job.kind)
        Task.detached {
            let setup = CLIRunner.buildCheckouts(repos: repos, baseHint: hint, branch: branch)
            guard let home = setup.checkouts.first(where: { $0.repo == pr.repo }) ?? setup.checkouts.first else {
                await MainActor.run { self.updateRun(key) { $0.buildError = "no usable local checkout of \(pr.repo) under \(CLIRunner.clonesFolder.path)" + (CLIRunner.lastError.map { ": \($0)" } ?? "") } }
                return
            }
            let text = LocalPlan.unattended + "\n\n" + prompt + "\n\n" + CLIRunner.describe(setup.checkouts, missing: setup.missing)
                + AgentPrompt.checkoutInstructions(branch: branch, kind: job.kind)
            do {
                let base = try CLIRunner.start(prompt: text, directory: home.path, extraDirs: setup.checkouts.map(\.path).filter { $0 != home.path }, model: model, denied: [])
                await MainActor.run {
                    self.updateRun(key) { $0.buildCLIBase = base }
                    self.pollAgents()
                }
            } catch {
                await MainActor.run { self.updateRun(key) { $0.buildError = (error as? CLIRunner.Failure)?.message ?? error.localizedDescription } }
            }
        }
    }

    func buildTaskURL(for run: AgentRun) -> URL? {
        let link = run.buildTaskID.flatMap { pendingBuildReports[$0]?.html_url } ?? run.buildTaskURL
        return link.flatMap { URL(string: $0) }
    }

    func openBuildTask(_ pr: WorkItem) {
        guard let run = agentRuns[pr.key], let url = buildTaskURL(for: run) else { return }
        NSWorkspace.shared.open(url)
    }

    func cancelBuild(_ pr: WorkItem) {
        guard let run = agentRuns[pr.key] else { return }
        if run.buildCLIBase != nil {
            forgetBuild(pr)
            return
        }
        if let url = buildTaskURL(for: run) {
            NSWorkspace.shared.open(url)
        } else if run.buildInApp == true, let url = URL(string: "ghapp://") {
            NSWorkspace.shared.open(url)
        }
        forgetBuild(pr)
    }

    func forgetBuild(_ pr: WorkItem) {
        if let path = agentRuns[pr.key]?.buildResultPath { LocalPlan.cleanUp(path) }
        if let base = agentRuns[pr.key]?.buildCLIBase {
            commands.cleanUp(base, stopping: true)
            updateRun(pr.key) { $0.buildCLIBase = nil }
        }
        updateRun(pr.key) {
            $0.buildTaskURL = nil
            $0.buildTaskID = nil
            $0.buildTaskState = nil
            $0.buildResultPath = nil
            $0.buildProgress = nil
            $0.buildStartedAt = nil
            $0.buildError = nil
            $0.buildInApp = nil
            $0.buildOnMac = nil
        }
    }

    func revertPlan(_ pr: WorkItem) {
        guard let run = agentRuns[pr.key], !run.isActive, let previous = run.previous else { return }
        var restored = AgentRun(
            phase: .done, kind: .plan, repo: run.repo, headRef: "", baseRef: run.baseRef,
            prompt: "", startedAt: run.startedAt, updatedAt: Date()
        )
        restored.taskURL = previous.taskURL
        restored.model = previous.model
        restored.planState = previous.planState
        restored.planStatus = previous.planStatus
        restored.descriptionAccurate = previous.descriptionAccurate
        restored.lastRoundInput = previous.lastRoundInput
        restored.humanInput = previous.humanInput
        restored.round = previous.round
        agentRuns[pr.key] = restored
        agentStore.save(agentRuns)
    }

    private func snapshot(_ run: AgentRun) -> PlanSnapshot? {
        guard let state = run.planState else { return nil }
        return PlanSnapshot(
            planState: state, planStatus: run.planStatus, descriptionAccurate: run.descriptionAccurate,
            lastRoundInput: run.lastRoundInput, humanInput: run.humanInput, round: run.round,
            taskURL: run.taskURL, model: run.model
        )
    }

    func itemForAgent(_ item: WorkItem) -> WorkItem {
        item.isIssue ? item : pullRequests.first { $0.id == item.id } ?? item
    }

    private func launchAgent(_ item: WorkItem, lastRound: String?, humanInput: String?, round: Int, previous: PlanSnapshot?, kind forced: AgentKind? = nil) {
        let pr = itemForAgent(item)
        guard canRunAgent(pr), let base = pr.baseRef else { return }
        if agentRuns[pr.key]?.isActive == true { return }
        let continuing = lastRound != nil ? agentRuns[pr.key]?.kind : nil
        let kind: AgentKind = forced ?? (pr.isIssue ? .plan : continuing == .fixhelp ? .fixhelp : pr.isDraft ? .autofix : .fixhelp)
        let head = pr.originHead
        let flags = rolloutAccount.flatMap { annotation(for: pr).rollouts[$0]?.flags }
        let blockers = lastRound == nil ? agentRuns[pr.key]?.issues?.filter { $0.status == .blocked } : nil
        let notes = annotation(for: pr).autofixNotes
        let related = kind.isFix ? relatedCI(for: pr) : []
        func render(_ logs: [String: String]) -> String {
            AgentPrompt.render(for: pr, kind: kind, lastRound: lastRound, humanInput: humanInput, notes: notes, flags: flags, blockers: blockers, failureLogs: logs, relatedCI: related)
        }
        let prompt = render([:])
        var run = AgentRun(
            phase: .starting, kind: kind, repo: pr.repo, headRef: head ?? "", baseRef: base, headOid: pr.headOid,
            prompt: prompt, startedAt: Date(), updatedAt: Date(), progress: "\(kind.label) starting"
        )
        if kind.isFix { run.workAtStart = FixWork(pr) }
        run.rolloutAccount = rolloutAccount ?? pendingAccount
        run.lastRoundInput = lastRound
        run.captureFeedback(for: pr, note: annotation(for: pr))
        run.humanInput = humanInput
        run.round = round
        run.previous = previous
        let job = AgentDispatch.job(kind, for: pr.repo, pools: codespaces.pools)
        if kind == .plan, job.environment == .codespace {
            run.phase = .starting
            run.progress = "planning"
            run.model = job.model
            agentRuns[pr.key] = run
            agentStore.save(agentRuns)
            launchCodespacePlan(pr, prompt: prompt, job: job)
            return
        }
        if kind == .plan, job.environment == .cli {
            run.phase = .starting
            run.progress = "planning"
            run.model = job.model
            agentRuns[pr.key] = run
            agentStore.save(agentRuns)
            launchCLIPlan(pr, prompt: prompt, job: job)
            return
        }
        if kind == .plan, job.environment == .app {
            guard let path = LocalPlan.launch(for: pr, prompt: prompt, round: round, extraRepos: job.extraRepos) else {
                run.phase = .failed
                run.error = "couldn't open the Copilot app"
                agentRuns[pr.key] = run
                agentStore.save(agentRuns)
                return
            }
            run.phase = .running
            run.resultPath = path
            run.progress = "planning in app"
            agentRuns[pr.key] = run
            agentStore.save(agentRuns)
            pollAgents()
            return
        }
        run.model = job.model
        agentRuns[pr.key] = run
        agentStore.save(agentRuns)
        let key = pr.key
        Task {
            // Send excerpts to the agent without saving CI logs in the run history.
            var request = prompt
            if run.workAtStart?.failing == true {
                let logs = await GitHubClient.failureLogs(for: pr)
                guard agentRuns[key]?.startedAt == run.startedAt else { return }
                let latest = itemForAgent(pr)
                guard latest.headOid == pr.headOid, latest.ciRevision == pr.ciRevision else {
                    failCLI(key, "PR revisions or checks changed while fetching CI logs. Start a new round.")
                    return
                }
                request = render(logs)
            }
            if kind.isFix, job.environment == .codespace, let head {
                launchCodespaceAutofix(pr, prompt: request, head: head, reviewOnly: run.isFixhelpReview, job: job)
                return
            }
            if kind.isFix, job.environment == .cli, let head {
                launchCLIAutofix(pr, prompt: request, head: head, reviewOnly: run.isFixhelpReview, job: job)
                return
            }
            do {
                let task = try await AgentClient.start(repo: pr.repo, prompt: request, head: head, base: base, model: job.model)
                updateRun(key) {
                    $0.phase = .running
                    $0.updateCloudTask(task)
                }
                pollAgents()
            } catch {
                updateRun(key) {
                    $0.phase = .failed
                    $0.error = GitHubClient.friendlyMessage(error)
                }
            }
        }
    }

    private func launchCodespacePlan(_ pr: WorkItem, prompt: String, job: AgentJob) {
        let key = pr.key
        let repos = [pr.repo] + job.extraRepos
        let hint = [pr.repo: pr.baseRef ?? ""]
        let model = job.model
        updateRun(key) { $0.progress = Self.preparingCodespace }
        let scope = CLIRunner.scope(pr) + "-" + UUID().uuidString
        runInCodespace(for: pr.repo) { codespace in
            let checkouts = try CodespaceRunner.planCheckouts(codespace: codespace, repos: repos, baseHint: hint, scope: scope)
            let home = checkouts.first { $0.repo == pr.repo } ?? checkouts[0]
            let missing = repos.filter { repo in !checkouts.contains { $0.repo == repo } }
            let text = LocalPlan.unattended + "\n\n" + prompt + "\n\n" + CLIRunner.describe(checkouts, missing: missing).replacingOccurrences(of: "Local checkouts:", with: "Checkouts in this codespace:")
                + "\n\nPut anything you'd have asked me in the JSON's questions instead; I'll answer in the next round. End your final reply with the JSON object and nothing after it."
            let base = try CodespaceRunner.start(codespace: codespace, prompt: text, directory: home.path, extraDirs: checkouts.map(\.path).filter { $0 != home.path }, model: model, denied: CLIRunner.planDenied)
            await MainActor.run {
                self.updateRun(key) {
                    $0.cliBase = base
                    $0.phase = .running
                    $0.progress = "planning in the codespace"
                }
                self.pollAgents()
            }
        } onFailure: { self.failCLI(key, $0) }
    }

    private func launchCLIPlan(_ pr: WorkItem, prompt: String, job: AgentJob) {
        let key = pr.key
        let repos = [pr.repo] + job.extraRepos
        let hint = [pr.repo: pr.baseRef ?? ""]
        let model = job.model
        let scope = CLIRunner.scope(pr)
        Task.detached {
            let setup = CLIRunner.planCheckouts(repos: repos, baseHint: hint, scope: scope)
            guard let home = setup.checkouts.first(where: { $0.repo == pr.repo }) ?? setup.checkouts.first else {
                await self.failCLI(key, "no usable local checkout of \(pr.repo) under \(CLIRunner.clonesFolder.path)" + (CLIRunner.lastError.map { ": \($0)" } ?? ""))
                return
            }
            let text = LocalPlan.unattended + "\n\n" + prompt + "\n\n" + CLIRunner.describe(setup.checkouts, missing: setup.missing)
                + "\n\nPut anything you'd have asked me in the JSON's questions instead; I'll answer in the next round. End your final reply with the JSON object and nothing after it."
            do {
                let base = try CLIRunner.start(prompt: text, directory: home.path, extraDirs: setup.checkouts.map(\.path).filter { $0 != home.path }, model: model, denied: CLIRunner.planDenied)
                await MainActor.run {
                    self.updateRun(key) {
                        $0.cliBase = base
                        $0.phase = .running
                    }
                    self.pollAgents()
                }
            } catch {
                await self.failCLI(key, (error as? CLIRunner.Failure)?.message ?? error.localizedDescription)
            }
        }
    }

    func sendChat(_ pr: WorkItem, _ text: String) {
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty, chats[pr.key]?.isRunning != true else { return }
        let key = pr.key
        var chat = chats[key] ?? ChatThread()
        chat.messages.append(.init(role: .me, text: message, date: Date()))
        chat.progress = "starting"
        chat.settled = nil
        chat.base = "pending"
        chats[key] = chat
        chatStore.save(chats)
        let first = chat.sessionID == nil
        let prompt = first ? AgentPrompt.render(for: pr, kind: .chat) + "\n\n" + message : message
        let resume = chat.sessionID
        let existing = chat.codespace == nil ? chat.directory : nil
        let model = AgentDispatch.model(for: .chat)
        let scope = CLIRunner.scope(pr, "chat")
        if !chatOnMac(pr) {
            sendCodespaceChat(pr, prompt: prompt, resume: resume, model: model, scope: scope, existing: chat.sessionID == nil ? nil : chat.directory)
            return
        }
        Task.detached {
            do {
                let folder = try CLIRunner.chatCheckout(pr, scope: scope, existing: existing)
                let base = try CLIRunner.start(prompt: prompt, directory: folder, extraDirs: [], model: model, denied: CLIRunner.chatDenied, resume: resume, readOnly: pr.readOnlyChat)
                await MainActor.run {
                    self.chats[key]?.base = base
                    self.chats[key]?.directory = folder
                    self.chats[key]?.codespace = nil
                    self.chatStore.save(self.chats)
                    self.pollAgents()
                }
            } catch {
                await MainActor.run {
                    self.chats[key]?.base = nil
                    self.chats[key]?.messages.append(.init(role: .error, text: (error as? CLIRunner.Failure)?.message ?? error.localizedDescription, date: Date()))
                    self.chatStore.save(self.chats)
                }
            }
        }
    }

    private func sendCodespaceChat(_ pr: WorkItem, prompt: String, resume: String?, model: String?, scope: String, existing: String?) {
        let key = pr.key
        let pinned = resume == nil ? nil : chats[key]?.codespace
        let scope = scope + "-" + UUID().uuidString
        runInCodespace(for: pr.repo, pinned: pinned) { codespace in
            let existing = pr.readOnlyChat ? nil : existing
            let spec = try CodespaceRunner.chatSpec(pr, scope: scope, existing: existing)
            let folder = try CodespaceRunner.prepare(codespace: codespace, [spec]).checkouts.first?.path
            guard let folder else { throw CLIRunner.Failure(message: "Couldn't check out \(pr.key) in \(codespace). Refresh and try again.") }
            let base = try CodespaceRunner.start(codespace: codespace, prompt: prompt, directory: folder, extraDirs: [], model: model, denied: CLIRunner.chatDenied, resume: resume, readOnly: pr.readOnlyChat)
            await MainActor.run {
                self.chats[key]?.base = base
                self.chats[key]?.directory = folder
                self.chats[key]?.codespace = codespace
                self.chatStore.save(self.chats)
                self.pollAgents()
            }
        } onFailure: { message in
            self.chats[key]?.base = nil
            self.chats[key]?.messages.append(.init(role: .error, text: message, date: Date()))
            self.chatStore.save(self.chats)
        }
    }

    func settleChat(_ pr: WorkItem) {
        chats[pr.key]?.settled = true
        chatStore.save(chats)
    }

    func clearChat(_ pr: WorkItem) {
        if let base = chats[pr.key]?.base, base != "pending" {
            commands.cleanUp(base, stopping: true)
        }
        chats[pr.key] = nil
        chatStore.save(chats)
    }

    func stopChat(_ pr: WorkItem) {
        guard let base = chats[pr.key]?.base, base != "pending" else { return }
        commands.stop(base)
    }

    private func checkChat(key: String, base: String) {
        guard let outcome = CLIRunner.outcome(base) else {
            if !CLIRunner.isAlive(base) {
                chats[key]?.base = nil
                chats[key]?.messages.append(.init(role: .error, text: CLIRunner.interrupted, date: Date()))
                commands.cleanUp(base)
                chatStore.save(chats)
            } else if let step = CLIRunner.latestStep(base), chats[key]?.progress != step {
                chats[key]?.progress = step
            }
            return
        }
        if chats[key]?.sessionID == nil { chats[key]?.sessionID = CLIRunner.sessionID(base) }
        let reply = outcome.message.trimmingCharacters(in: .whitespacesAndNewlines)
        chats[key]?.messages.append(reply.isEmpty
            ? .init(role: .error, text: "the copilot cli exited (\(outcome.exitCode)) without a reply. \(outcome.error)", date: Date())
            : .init(role: .copilot, text: reply, date: Date()))
        chats[key]?.base = nil
        chats[key]?.progress = nil
        chatStore.save(chats)
        commands.cleanUp(base)
    }

    func startTest(_ pr: WorkItem) {
        guard canTest(pr), ![.running, .queued].contains(codespaceTests[pr.key]?.status) else { return }
        let stack = testStack(for: pr).filter {
            $0.key == pr.key || ![.running, .queued, .skipped].contains(codespaceTests[$0.key]?.status)
        }
        let keys = stack.count > 1 ? stack.map(\.key) : nil
        for member in stack {
            var test = CodespaceTest(status: .queued, startedAt: Date(), updatedAt: Date(), headOid: member.headOid, progress: "waiting for a free codespace")
            test.stack = keys
            codespaceTests[member.key] = test
        }
        testStore.save(codespaceTests)
        dispatchTests()
        pollAgents()
    }

    func testStack(for pr: WorkItem) -> [WorkItem] {
        let emoji = annotation(for: pr).emoji
        guard !emoji.isEmpty, let pool = testPool(for: pr.repo) else { return [pr] }
        let others = pullRequests.filter {
            $0.key != pr.key && $0.originHead != nil && testPool(for: $0.repo)?.id == pool.id
                && annotation(for: $0).emoji == emoji && workflow.groupsTests(in: pr.repo, with: $0.repo)
        }
        return [pr] + others
    }

    private var dispatching = false
    private var preparingTestCodespaces: Set<String> = []
    private var failedDiskChecks: [String: (checkedAt: Date, message: String)] = [:]

    // Share failed checks across the current queue, but let a newly requested test check again.
    func testCandidates(_ candidates: [CLIRunner.Codespace], since start: Date) -> [CLIRunner.Codespace] {
        candidates.filter { (failedDiskChecks[$0.name]?.checkedAt ?? .distantPast) < start }
    }

    /// The open pull requests whose head commit a codespace has checked out.
    func prsCheckedOut(in codespace: String) -> [WorkItem] {
        guard let snapshot = codespaces.snapshots[codespace] else { return [] }
        return pullRequests.filter { pr in
            !pr.isIssue && snapshot.checkouts.contains { $0.repo == pr.repo.lowercased() && $0.sha == pr.headOid }
        }
    }

    /// How well a codespace suits testing a pull request: it has the branch checked out, it tested this pull request last, and it has other open pull requests checked out.
    func codespaceScore(_ codespace: String, for pr: WorkItem) -> Int {
        let here = prsCheckedOut(in: codespace)
        var score = here.contains { $0.key == pr.key } ? 4 : 0
        if testedOn[pr.key] == codespace { score += 3 }
        score += here.filter { $0.key != pr.key }.count
        return score
    }

    static let codespaceHold: TimeInterval = 15 * 60
    static let preparingCodespace = "initializing codespace"

    var testCodespacesInUse: Set<String> {
        Set(codespaceTests.values.filter { $0.status == .running }.compactMap(\.codespace)).union(preparingTestCodespaces)
    }

    func dispatchTests() {
        guard !dispatching, codespaceTests.values.contains(where: { $0.status == .queued }) else { return }
        dispatching = true
        Task {
            defer {
                dispatching = false
                testStore.save(codespaceTests)
            }
            let requested = codespaces.pools
            do {
                if requested.contains(where: { $0.enabled && $0.tests }) { try await codespaces.discover() }
            } catch {
                for key in codespaceTests.keys where codespaceTests[key]?.status == .queued {
                    blockTest(key, message: (error as? CLIRunner.Failure)?.message ?? error.localizedDescription)
                }
                return
            }
            guard requested == codespaces.pools else { return }
            let routing = codespaceRouting
            var busy = routing.busy
            let queued = codespaceTests.filter { $0.value.status == .queued }.sorted { $0.value.startedAt < $1.value.startedAt }
            for (key, test) in queued where codespaceTests[key]?.status == .queued {
                guard let pr = pullRequests.first(where: { $0.key == key }), canTest(pr), let pool = testPool(for: pr.repo) else {
                    blockTest(key, message: "This PR needs a matching test group in Settings > Codespaces and Copilot CLI on this Mac.")
                    continue
                }
                let eligible = testStack(for: pr)
                let members = (test.stack ?? [key]).compactMap { member in
                    codespaceTests[member]?.status == .queued ? eligible.first { $0.key == member } : nil
                }
                codespaceTests[key]?.stack = members.count > 1 ? members.map(\.key) : nil
                let testers = routing.tests(in: pool)
                guard !testers.isEmpty else {
                    blockTest(key, message: pool.missing(in: routing.list) ?? "All matching Codespaces are reserved for agents. Add another Codespace for tests in Settings > Codespaces.")
                    continue
                }
                let candidates = testCandidates(testers, since: test.startedAt)
                guard !candidates.isEmpty else {
                    blockTest(key, message: testers.compactMap { failedDiskChecks[$0.name]?.message }.joined(separator: "\n"))
                    continue
                }
                let score = { (item: CLIRunner.Codespace) in members.reduce(0) { $0 + self.codespaceScore(item.name, for: $1) } }
                let ranked = candidates.sorted { a, b in
                    if a.shuttingDown != b.shuttingDown { return !a.shuttingDown }
                    let (sa, sb) = (score(a), score(b))
                    if sa != sb { return sa > sb }
                    return (a.lastUsedAt ?? .distantPast) < (b.lastUsedAt ?? .distantPast)
                }
                guard let free = ranked.first(where: { !busy.contains($0.name) }) else { continue }
                if let best = ranked.first, !best.shuttingDown, score(best) >= 3, score(best) > score(free),
                   Date().timeIntervalSince(test.startedAt) < Self.codespaceHold {
                    for member in members { codespaceTests[member.key]?.progress = "waiting for \(best.name), which already has this branch" }
                    continue
                }
                busy.insert(free.name)
                launchTest(members.isEmpty ? [pr] : members, codespace: free, hasAlternative: candidates.count > 1)
            }
        }
    }

    private func blockTest(_ key: String, message: String) {
        codespaceTests[key]?.status = .blocked
        codespaceTests[key]?.progress = nil
        codespaceTests[key]?.summary = message
        codespaceTests[key]?.stack = nil
    }

    @discardableResult
    func launchTest(_ members: [WorkItem], codespace item: CLIRunner.Codespace, hasAlternative: Bool = false,
                    inventory: @escaping @MainActor () async throws -> [CLIRunner.Codespace] = CodespaceRotation.accountInventory,
                    ssh: @escaping @Sendable (String, String, TimeInterval) throws -> Data? = CodespaceRunner.ssh,
                    start: @escaping @MainActor (String, String) throws -> String = { prompt, repo in
                        try CLIRunner.start(prompt: prompt, directory: CLIRunner.testDirectory(for: repo), extraDirs: [], model: AgentDispatch.model(for: .test), denied: CLIRunner.testDenied)
                    }) -> Task<Void, Never>? {
        guard let pr = members.first else { return nil }
        let codespace = item.name
        let runningSince = Date()
        preparingTestCodespaces.insert(codespace)
        for member in members {
            codespaceTests[member.key]?.stack = members.count > 1 ? members.map(\.key) : nil
            codespaceTests[member.key]?.status = .running
            codespaceTests[member.key]?.runningSince = runningSince
            codespaceTests[member.key]?.codespace = codespace
            codespaceTests[member.key]?.progress = item.shuttingDown
                ? "waiting for \(codespace) to shut down" : "preparing \(codespace)"
        }
        testStore.save(codespaceTests)
        return Task {
            var dispatchAgain = true
            defer {
                preparingTestCodespaces.remove(codespace)
                testStore.save(codespaceTests)
                if dispatchAgain && !isPreview { dispatchTests() }
            }
            @MainActor func isCurrent(_ member: WorkItem) -> Bool {
                codespaceTests[member.key]?.status == .running && codespaceTests[member.key]?.runningSince == runningSince
            }
            var started = false
            do {
                started = try await codespaces.prepare(codespace, forTests: true, busy: { self.codespaceRouting.busy },
                                                       isCurrent: { members.allSatisfy { isCurrent($0) } }, inventory: inventory)
                guard members.allSatisfy({ isCurrent($0) }) else { throw CancellationError() }
                for member in members {
                    codespaceTests[member.key]?.progress = "checking disk space in \(codespace)"
                }
                try await Task.detached { try CodespaceRunner.ensureDiskSpace(in: codespace, forTests: true, ssh: ssh) }.value
                guard members.allSatisfy({ isCurrent($0) }) else { throw CancellationError() }
                let prompt = AgentPrompt.renderTest(for: pr, codespace: codespace, stack: members, alreadyRunning: !started, startedByPullList: started)
                let base = try start(prompt, pr.repo)
                for member in members {
                    codespaceTests[member.key]?.base = base
                    codespaceTests[member.key]?.progress = "starting \(codespace)"
                    testedOn[member.key] = codespace
                }
                if !isPreview {
                    UserDefaults.standard.set(testedOn, forKey: "testedOn")
                    pollAgents()
                }
            } catch {
                var message = (error as? CLIRunner.Failure)?.message ?? error.localizedDescription
                let diskCheckFailed = error is CodespaceRunner.DiskCheckFailure
                if diskCheckFailed { failedDiskChecks[codespace] = (Date(), message) }
                let atCapacity = error is CodespaceRotation.Full
                if atCapacity { dispatchAgain = false }
                var retry = atCapacity || (diskCheckFailed && hasAlternative)
                if started {
                    do {
                        try await Task.detached { try CodespaceRunner.stopAfterFailedTestSetup(codespace) }.value
                    } catch {
                        retry = false
                        let stopFailure = (error as? CLIRunner.Failure)?.message ?? error.localizedDescription
                        message += " " + stopFailure
                        NSLog("%@", stopFailure)
                    }
                }
                if retry, members.allSatisfy({ isCurrent($0) }) {
                    for member in members {
                        codespaceTests[member.key]?.status = .queued
                        codespaceTests[member.key]?.runningSince = nil
                        codespaceTests[member.key]?.codespace = nil
                        codespaceTests[member.key]?.progress = atCapacity ? message : "disk check failed on \(codespace); waiting for another codespace"
                    }
                    if !isPreview { pollAgents() }
                    return
                }
                for member in members where isCurrent(member) {
                    blockTest(member.key, message: message)
                }
            }
        }
    }

    func fixTest(_ pr: WorkItem, auto: Bool) {
        guard let test = codespaceTests[pr.key], test.needsFix || test.couldNotRun, agentRuns[pr.key]?.isActive != true else { return }
        let problems = (test.problems ?? []).map { "- \($0.title): \($0.detail)" }.joined(separator: "\n")
        let request = test.couldNotRun
            ? "A test of this pull request in a codespace couldn't run. If what stopped it comes from this branch (for example a build, boot or migration failure), fix it and push. If it's outside the branch (the codespace, auth or tooling), change nothing and report it as an item needing human input.\n\nSummary: \(test.summary ?? "none")\n\nDetails:\n\(test.details ?? "none")"
            : "A test of this pull request in a codespace \(test.status == .failed ? "failed" : "found problems"). Fix what it found, then push. Report each problem as an item in your JSON.\n\nSummary: \(test.summary ?? "none")"
            + (problems.isEmpty ? "" : "\n\nProblems:\n\(problems)")
            + "\n\nDetails:\n\(test.details ?? "none")"
        if auto {
            autoAutofixRuns[pr.key, default: 0] += 1
            UserDefaults.standard.set(autoAutofixRuns, forKey: "autoAutofixRuns")
        } else {
            resetAutoCount(pr)
        }
        codespaceTests[pr.key] = nil
        testStore.save(codespaceTests)
        launchAgent(pr, lastRound: nil, humanInput: request, round: 1, previous: nil)
    }

    func clearTest(_ pr: WorkItem) {
        if let base = codespaceTests[pr.key]?.base {
            commands.cleanUp(base, stopping: true)
            for key in codespaceTests.keys where key != pr.key && codespaceTests[key]?.base == base {
                codespaceTests[key] = nil
            }
        }
        if let test = codespaceTests[pr.key], test.status == .running, test.base == nil, let runningSince = test.runningSince {
            for key in test.stack ?? [] where codespaceTests[key]?.runningSince == runningSince {
                codespaceTests[key] = nil
            }
        }
        if let stack = codespaceTests[pr.key]?.stack, codespaceTests[pr.key]?.status == .queued {
            let eligible = Set(testStack(for: pr).map(\.key))
            for key in stack where eligible.contains(key) && key != pr.key && codespaceTests[key]?.status == .queued { codespaceTests[key] = nil }
        }
        codespaceTests[pr.key] = nil
        testStore.save(codespaceTests)
        dispatchTests()
    }

    func skipTest(_ pr: WorkItem) {
        clearTest(pr)
        codespaceTests[pr.key] = CodespaceTest(status: .skipped, startedAt: Date(), updatedAt: Date(), headOid: pr.headOid, summary: "skipped by you")
        testStore.save(codespaceTests)
    }

    func retest(_ pr: WorkItem) {
        guard canTest(pr) else { return }
        clearTest(pr)
        startTest(pr)
    }

    private func checkTest(keys: [String], base: String) {
        guard let outcome = CLIRunner.outcome(base) else {
            let dead = !CLIRunner.isAlive(base) && CLIRunner.outcome(base) == nil
            let step = dead ? nil : CLIRunner.latestStep(base)
            for key in keys {
                if dead {
                    codespaceTests[key]?.status = .interrupted
                    codespaceTests[key]?.summary = CLIRunner.interrupted
                    codespaceTests[key]?.base = nil
                } else if let step {
                    codespaceTests[key]?.progress = step
                }
                codespaceTests[key]?.updatedAt = Date()
            }
            if dead { commands.cleanUp(base) }
            testStore.save(codespaceTests)
            return
        }
        let overall = CodespaceTest.parse(outcome.message)
        let perPR = CodespaceTest.parseStack(outcome.message)
        let lead = keys.count > 1 ? codespaceTests[keys[0]]?.stack?.first.flatMap { keys.contains($0) ? $0 : nil } ?? keys[0] : keys[0]
        for key in keys {
            if let result = overall {
                let own = perPR[key.lowercased()]
                codespaceTests[key]?.status = own?.status ?? result.status
                codespaceTests[key]?.summary = own?.summary ?? result.summary
                codespaceTests[key]?.details = result.details
                codespaceTests[key]?.codespace = result.codespace
                codespaceTests[key]?.previewURL = result.previewURL
                codespaceTests[key]?.problems = own?.problems ?? (key == lead || keys.count == 1 ? result.problems : [])
                codespaceTests[key]?.screenshots = result.screenshots
            } else {
                codespaceTests[key]?.status = .blocked
                codespaceTests[key]?.summary = outcome.message.isEmpty
                    ? "the copilot cli exited (\(outcome.exitCode)) without a reply. \(outcome.error)"
                    : "the test reply wasn't in the expected format"
                codespaceTests[key]?.details = outcome.message
            }
            codespaceTests[key]?.base = nil
            codespaceTests[key]?.progress = nil
            codespaceTests[key]?.updatedAt = Date()
        }
        testStore.save(codespaceTests)
        commands.cleanUp(base)
        dispatchTests()
    }

    private func sweepInterruptedCLIRuns() {
        var changed = false
        for (key, run) in agentRuns {
            if run.phase == .starting, run.progress == "planning" || run.progress == "autofix starting" || run.progress == "fixhelp starting" || run.progress == Self.preparingCodespace || run.progress == "preparing the codespace" || run.progress == "preparing the agents codespace", run.cliBase == nil, run.taskID == nil {
                agentRuns[key]?.phase = .failed
                agentRuns[key]?.progress = nil
                agentRuns[key]?.error = CLIRunner.interrupted
                changed = true
            }
            if run.buildOnMac == true, run.buildCLIBase == nil, run.buildTaskURL == nil, run.buildError == nil, run.buildStartedAt != nil {
                agentRuns[key]?.buildError = CLIRunner.interrupted
                changed = true
            }
        }
        if changed { agentStore.save(agentRuns) }
    }

    private func launchCodespaceAutofix(_ pr: WorkItem, prompt: String, head: String, reviewOnly: Bool, job: AgentJob) {
        let key = pr.key
        updateRun(key) { $0.progress = Self.preparingCodespace }
        let model = job.model
        let path = CodespaceRunner.worktree("autofix", CLIRunner.scope(pr) + "-" + UUID().uuidString)
        runInCodespace(for: pr.repo) { codespace in
            let setup = try CodespaceRunner.prepare(codespace: codespace, [.init(repo: pr.repo, path: path, mode: .branch(head: head), needsWrite: !reviewOnly)])
            guard let checkout = setup.checkouts.first else { throw CLIRunner.Failure(message: "couldn't check out \(head) of \(pr.repo) in the codespace") }
            if setup.readOnly.contains(pr.repo) {
                await MainActor.run {
                    self.updateRun(key) { $0.locationNote = "Ran on this Mac: the codespace can't push to \(pr.repo)." }
                    self.launchCLIAutofix(pr, prompt: prompt, head: head, reviewOnly: reviewOnly, job: job)
                }
                return
            }
            let text = LocalPlan.unattended + "\n\n" + prompt + "\n\n" + AgentPrompt.localAutofix(head: head, checkout: checkout.path, reviewOnly: reviewOnly)
            let base = try CodespaceRunner.start(codespace: codespace, prompt: text, directory: checkout.path, extraDirs: [], model: model, denied: reviewOnly ? CLIRunner.fixhelpReviewDenied : CLIRunner.autofixDenied)
            await MainActor.run {
                self.updateRun(key) {
                    $0.cliBase = base
                    $0.phase = .running
                    $0.progress = "\(($0.kind ?? .autofix).label) running"
                }
                self.pollAgents()
            }
        } onFailure: { self.failCLI(key, $0) }
    }

    private func launchCodespaceBuild(_ pr: WorkItem, prompt: String, job: AgentJob) {
        let key = pr.key
        let repos = [pr.repo] + job.extraRepos
        let model = job.model
        let branch = CLIRunner.buildBranch(for: pr, kind: job.kind)
        let folder = branch.replacingOccurrences(of: "/", with: "-")
        let specs = repos.map { CodespaceRunner.Spec(repo: $0, path: CodespaceRunner.worktree("build", folder, repo: $0), mode: .newBranch(hint: $0 == pr.repo ? pr.baseRef ?? "" : "", branch: branch), needsWrite: true) }
        runInCodespace(for: pr.repo) { codespace in
            let setup = try CodespaceRunner.prepare(codespace: codespace, specs)
            guard let home = setup.checkouts.first(where: { $0.repo == pr.repo }) else { throw CLIRunner.Failure(message: "couldn't check out \(pr.repo) in the codespace") }
            if setup.readOnly.contains(pr.repo) {
                await MainActor.run {
                    self.updateRun(key) { $0.locationNote = "Built on this Mac: the codespace can't push to \(pr.repo)." }
                    self.launchCLIBuild(pr, prompt: prompt, job: job)
                }
                return
            }
            var text = LocalPlan.unattended + "\n\n" + prompt + "\n\n" + CLIRunner.describe(setup.checkouts, missing: setup.missing).replacingOccurrences(of: "Local checkouts:", with: "Checkouts in this codespace:")
                + AgentPrompt.checkoutInstructions(branch: branch, kind: job.kind)
            if !setup.readOnly.isEmpty {
                text += "\n\nYou can read but not push to \(setup.readOnly.joined(separator: ", ")). If the plan needs changes there, don't commit them; describe them in the pull request description instead."
            }
            let base = try CodespaceRunner.start(codespace: codespace, prompt: text, directory: home.path, extraDirs: setup.checkouts.map(\.path).filter { $0 != home.path }, model: model, denied: [])
            await MainActor.run {
                self.updateRun(key) { $0.buildCLIBase = base }
                self.pollAgents()
            }
        } onFailure: { message in
            self.updateRun(key) { $0.buildError = message }
        }
    }

    private func launchCLIAutofix(_ pr: WorkItem, prompt: String, head: String, reviewOnly: Bool, job: AgentJob) {
        let key = pr.key
        let model = job.model
        Task.detached {
            guard let checkout = CLIRunner.branchCheckout(repo: pr.repo, number: pr.number, head: head) else {
                await self.failCLI(key, "no usable local checkout of \(pr.repo) under \(CLIRunner.clonesFolder.path)" + (CLIRunner.lastError.map { ": \($0)" } ?? ""))
                return
            }
            let text = LocalPlan.unattended + "\n\n" + prompt + "\n\n" + AgentPrompt.localAutofix(head: head, checkout: checkout, reviewOnly: reviewOnly)
            do {
                let base = try CLIRunner.start(prompt: text, directory: checkout, extraDirs: [], model: model, denied: reviewOnly ? CLIRunner.fixhelpReviewDenied : CLIRunner.autofixDenied)
                await MainActor.run {
                    self.updateRun(key) {
                        $0.cliBase = base
                        $0.phase = .running
                        $0.progress = "\(($0.kind ?? .autofix).label) running"
                    }
                    self.pollAgents()
                }
            } catch {
                await self.failCLI(key, (error as? CLIRunner.Failure)?.message ?? error.localizedDescription)
            }
        }
    }

    private func failCLI(_ key: String, _ message: String) {
        updateRun(key) {
            $0.phase = .failed
            $0.progress = nil
            $0.error = message
        }
    }

    func checkCLIPlan(key: String, base: String) {
        guard agentRuns[key]?.cliBase == base else { return }
        guard let outcome = CLIRunner.outcome(base) else {
            if !CLIRunner.isAlive(base), CLIRunner.outcome(base) == nil {
                updateRun(key) { $0.cliBase = nil }
                failCLI(key, CLIRunner.interrupted)
                commands.cleanUp(base)
            } else if let step = CLIRunner.latestStep(base), agentRuns[key]?.progress != step {
                updateRun(key) { $0.progress = step }
            }
            return
        }
        if let run = agentRuns[key], run.kind != .plan {
            updateRun(key) { $0.cliBase = nil }
            if outcome.message.isEmpty || outcome.exitCode != 0 {
                failCLI(key, "the copilot cli exited (\(outcome.exitCode)). \(outcome.error)")
            } else {
                Task { await self.finish(key: key, run: run, content: outcome.message) }
            }
            commands.cleanUp(base)
            return
        }
        let plan = AgentPrompt.parsePlan(outcome.message)
        updateRun(key) {
            $0.finalMessage = outcome.message
            $0.progress = nil
            $0.cliBase = nil
            if let plan {
                $0.planStatus = plan.status
                $0.descriptionAccurate = plan.accurate
                $0.planState = plan.state
                $0.phase = .done
            } else {
                $0.phase = .failed
                $0.error = outcome.message.isEmpty
                    ? "the copilot cli exited (\(outcome.exitCode)) without a reply. \(outcome.error)"
                    : "the plan reply wasn't in the expected format"
            }
        }
        commands.cleanUp(base)
    }

    func checkCLIBuild(key: String, base: String) {
        guard agentRuns[key]?.buildCLIBase == base else { return }
        guard let outcome = CLIRunner.outcome(base) else {
            if !CLIRunner.isAlive(base), CLIRunner.outcome(base) == nil {
                updateRun(key) {
                    $0.buildCLIBase = nil
                    $0.buildError = CLIRunner.interrupted
                }
                commands.cleanUp(base)
            } else if let step = CLIRunner.latestStep(base), agentRuns[key]?.buildProgress != step {
                updateRun(key) { $0.buildProgress = step }
            }
            return
        }
        finishBuild(key: key, message: outcome.message, failure: outcome.exitCode == 0 ? nil : "the build exited (\(outcome.exitCode)). \(outcome.error)")
        commands.cleanUp(base)
    }

    private func bindRolloutRuns(from previous: String?, to account: String) {
        var changed = false
        for (key, run) in agentRuns where run.rolloutAccount == previous {
            guard previous != nil || run.needsPolling else { continue }
            agentRuns[key]?.rolloutAccount = account
            changed = true
        }
        if changed { agentStore.save(agentRuns) }
    }

    func finishBuild(key: String, message: String, failure: String? = nil, taskURL: String? = nil) {
        guard let run = agentRuns[key] else { return }
        let pulls = run.path == .build && failure == nil ? AgentPrompt.buildPulls(message) : []
        let link = pulls.first?.url ?? message.firstMatch(of: /https:\/\/github\.com\/[\w.-]+\/[\w.-]+\/pull\/\d+/).map { String($0.0) }
        if !pulls.isEmpty {
            let account = run.rolloutAccount ?? rolloutAccount ?? pendingAccount
            annotations.record(pulls, issue: key, account: account)
            reconcileRollout(account: account)
            if !isPreview { refreshMerges(lookup: mergeLookup) }
            save()
        }
        updateRun(key) {
            $0.buildCLIBase = nil
            $0.buildTaskID = nil
            $0.buildTaskState = nil
            $0.buildResultPath = nil
            $0.buildProgress = nil
            if let taskURL { $0.buildTaskURL = taskURL }
            if failure == nil, let link { $0.buildTaskURL = link }
            $0.buildError = failure ?? (link == nil ? "the build didn't report a pull request" : nil)
        }
    }

    func checkBuild(key: String, run: AgentRun,
                    task: (String, String) async throws -> AgentClient.AgentTask = AgentClient.task,
                    reply: (String) async throws -> String? = { try await AgentClient.latestMessage(session: $0, wantContent: true)?.content }) async {
        if let path = run.buildResultPath, let message = LocalPlan.read(path) {
            finishBuild(key: key, message: message)
            LocalPlan.cleanUp(path)
        }
        guard let id = run.buildTaskID else { return }
        let session = pendingAccount
        var pendingReport: AgentClient.AgentTask?
        do {
            let result = try await task(run.repo, id)
            guard session == pendingAccount, agentRuns[key]?.buildTaskID == id else { return }
            if !AgentClient.terminal.contains(result.state) {
                let url = result.html_url ?? run.buildTaskURL
                if url != run.buildTaskURL || result.state != run.buildTaskState || run.buildProgress != nil {
                    updateRun(key) {
                        $0.buildTaskURL = url
                        $0.buildTaskState = result.state
                        $0.buildProgress = nil
                    }
                }
                return
            }
            if ["failed", "timed_out", "cancelled"].contains(result.state) {
                finishBuild(key: key, message: "", failure: "the build \(result.state)", taskURL: result.html_url)
                return
            }
            if run.path == .adr {
                updateRun(key) {
                    $0.buildTaskID = nil
                    $0.buildTaskState = nil
                    $0.buildProgress = nil
                    if let url = result.html_url { $0.buildTaskURL = url }
                }
                return
            }
            guard let buildSession = result.sessions?.max(by: { ($0.created_at ?? "") < ($1.created_at ?? "") }) else {
                finishBuild(key: key, message: "", failure: "the build finished without a session", taskURL: result.html_url)
                return
            }
            pendingReport = result
            pendingBuildReports[id] = result
            defer { if session == pendingAccount { pendingBuildReports[id] = nil } }
            let message = try await reply(buildSession.id)
            guard session == pendingAccount, agentRuns[key]?.buildTaskID == id else { return }
            finishBuild(key: key, message: message ?? "", taskURL: result.html_url)
        } catch {
            guard session == pendingAccount, agentRuns[key]?.buildTaskID == id else { return }
            if error is SignedOut { return signOut() }
            updateRun(key) {
                if let pendingReport {
                    $0.buildTaskState = pendingReport.state
                    if let url = pendingReport.html_url { $0.buildTaskURL = url }
                }
                $0.buildProgress = "couldn't check build: \(GitHubClient.friendlyMessage(error))"
            }
        }
    }

    func clearAgentRun(_ pr: WorkItem) {
        resetAutoCount(pr)
        if let index = pullRequests.firstIndex(where: { $0.key == pr.key }), pullRequests[index].ciFindings != nil {
            pullRequests[index].ciFindings = nil
            autoFired[pr.key] = nil
            if !isPreview { UserDefaults.standard.set(autoFired, forKey: "autoFired") }
            saveCache()
        }
        if let path = agentRuns[pr.key]?.resultPath { LocalPlan.cleanUp(path) }
        if let path = agentRuns[pr.key]?.buildResultPath { LocalPlan.cleanUp(path) }
        for base in [agentRuns[pr.key]?.cliBase, agentRuns[pr.key]?.buildCLIBase].compactMap({ $0 }) {
            commands.cleanUp(base, stopping: true)
        }
        agentRuns[pr.key] = nil
        agentStore.save(agentRuns)
    }

    func openAgentTask(_ pr: WorkItem) {
        guard let link = agentRuns[pr.key]?.taskURL, let url = URL(string: link) else { return }
        NSWorkspace.shared.open(url)
    }

    private func updateRun(_ key: String, _ mutate: (inout AgentRun) -> Void) {
        guard var run = agentRuns[key] else { return }
        mutate(&run)
        run.updatedAt = Date()
        agentRuns[key] = run
        agentStore.save(agentRuns)
    }

    func pollAgents() {
        let pending: (AgentRun) -> Bool = \.needsPolling
        let testing = { self.codespaceTests.values.contains { $0.base != nil || $0.status == .queued } || self.chats.values.contains { $0.isRunning } }
        guard agentPoller == nil, agentRuns.values.contains(where: pending) || testing() else { return }
        agentPoller = Task { [weak self] in
            while let self, !Task.isCancelled {
                let active = self.agentRuns.filter { $0.value.phase == .running && ($0.value.taskID != nil || $0.value.resultPath != nil || $0.value.cliBase != nil) }
                let builds = self.agentRuns.compactMap { key, run in run.buildCLIBase.map { (key, $0) } }
                let tests = Dictionary(grouping: self.codespaceTests.compactMap { key, test in test.base.map { (key, $0) } }, by: \.1).map { base, pairs in (pairs.map(\.0), base) }
                let talks = self.chats.compactMap { key, chat in chat.base.flatMap { $0 == "pending" ? nil : (key, $0) } }
                let waiting = self.chats.values.contains { $0.base == "pending" }
                for (key, base) in talks {
                    self.checkChat(key: key, base: base)
                }
                let queuedTests = self.codespaceTests.values.contains { $0.status == .queued }
                if active.isEmpty, builds.isEmpty, tests.isEmpty, talks.isEmpty, !waiting, !queuedTests, !self.agentRuns.values.contains(where: pending) { break }
                for (keys, base) in tests {
                    self.checkTest(keys: keys, base: base)
                }
                self.dispatchTests()
                let chatBases = Set(talks.compactMap { key, base in self.chats[key]?.base == base ? base : nil })
                let remote = (active.values.compactMap(\.cliBase) + builds.map(\.1) + Array(chatBases)).filter {
                    CodespaceRunner.remote($0) != nil && Date().timeIntervalSince(self.remoteSyncedAt[$0] ?? .distantPast) >= (chatBases.contains($0) ? 3 : 10)
                }
                for base in remote {
                    self.remoteSyncedAt[base] = Date()
                    await self.commands.sync(base)
                }
                for (key, run) in active {
                    await self.checkAgent(key: key, run: run)
                }
                for (key, base) in builds {
                    self.checkCLIBuild(key: key, base: base)
                }
                for (key, run) in self.agentRuns where run.buildResultPath != nil || run.buildTaskID != nil {
                    guard self.agentRuns[key] == run else { continue }
                    await self.checkBuild(key: key, run: run)
                }
                try? await Task.sleep(for: .seconds(self.chats.values.contains { $0.isRunning } ? 3 : 15))
            }
            self?.agentPoller = nil
        }
    }

    private func checkLocalPlan(key: String, path: String) {
        guard let content = LocalPlan.read(path) else { return }
        guard let plan = AgentPrompt.parsePlan(content) else {
            updateRun(key) { $0.progress = "plan reply isn't valid JSON yet" }
            return
        }
        updateRun(key) {
            $0.finalMessage = content
            $0.progress = nil
            $0.planStatus = plan.status
            $0.descriptionAccurate = plan.accurate
            $0.planState = plan.state
            $0.resultPath = nil
            $0.phase = .done
        }
        LocalPlan.cleanUp(path)
    }

    func checkAgent(key: String, run: AgentRun,
                    task: (String, String) async throws -> AgentClient.AgentTask = AgentClient.task) async {
        if let path = run.resultPath {
            checkLocalPlan(key: key, path: path)
            return
        }
        if let base = run.cliBase {
            checkCLIPlan(key: key, base: base)
            return
        }
        guard let taskID = run.taskID else { return }
        let sessionKey = pendingAccount
        do {
            let task = try await task(run.repo, taskID)
            guard sessionKey == pendingAccount, agentRuns[key]?.taskID == taskID else { return }
            updateRun(key) { $0.updateCloudTask(task) }
            guard let sessionID = agentRuns[key]?.sessionID else { return }

            if !AgentClient.terminal.contains(task.state) {
                if task.state == "queued" { return }
                let message = try? await AgentClient.latestMessage(session: sessionID, wantContent: false, limit: 12)
                guard sessionKey == pendingAccount, agentRuns[key]?.taskID == taskID else { return }
                if let intent = message?.intent { updateRun(key) { $0.progress = intent } }
                return
            }

            if task.state == "cancelled" {
                agentRuns[key] = nil
                agentStore.save(agentRuns)
                return
            }

            if task.state == "failed" || task.state == "timed_out" {
                updateRun(key) {
                    $0.phase = .failed
                    $0.error = "the agent \(task.state.replacingOccurrences(of: "_", with: " "))"
                }
                return
            }

            let message = try await AgentClient.latestMessage(session: sessionID, wantContent: true)
            guard sessionKey == pendingAccount, agentRuns[key]?.taskID == taskID else { return }
            await finish(key: key, run: run, content: message?.content ?? "")
        } catch {
            guard sessionKey == pendingAccount, agentRuns[key]?.taskID == taskID else { return }
            if error is SignedOut { return signOut() }
            updateRun(key) { $0.progress = "couldn't check progress: \(GitHubClient.friendlyMessage(error))" }
        }
    }

    func finish(key: String, run: AgentRun, content: String) async {
            guard let current = agentRuns[key], current.isActive, current.startedAt == run.startedAt else { return }
            let issues = AgentPrompt.parse(content)
            let plan = run.kind == .plan ? AgentPrompt.parsePlan(content) : nil
            updateRun(key) {
                $0.finalMessage = content
                $0.progress = nil
                if $0.kind == .plan {
                    if let plan {
                        $0.planStatus = plan.status
                        $0.descriptionAccurate = plan.accurate
                        $0.planState = plan.state
                        $0.phase = .done
                    } else {
                        $0.phase = .failed
                        $0.error = content.isEmpty ? "the agent finished without a reply" : "the agent's reply wasn't in the expected format"
                    }
                } else if let issues {
                    $0.issues = issues
                    $0.phase = .done
                    if $0.hasBlocker { $0.pushedHead = AgentPrompt.parsePushedHead(content) }
                } else {
                    $0.phase = .failed
                    $0.error = content.isEmpty ? "the agent finished without a reply" : "the agent's reply wasn't in the expected format"
                }
            }
            if run.kind != .plan, let issues {
                if current.kind?.isFix == true, let revision = current.workAtStart?.ciRevision,
                   current.rolloutAccount == nil || current.rolloutAccount == rolloutAccount || current.rolloutAccount == pendingAccount,
                   let index = pullRequests.firstIndex(where: { $0.key == key }) {
                    let findings = AgentPrompt.parseCI(content)
                    pullRequests[index].applyCI(findings, from: revision)
                    if pullRequests[index].ciFindings != nil {
                        queuedReruns[key] = nil
                        saveCache()
                    }
                }
                let blocked = issues.contains { $0.status == .blocked }
                let feedback = blocked ? [] : (run.feedbackAtStart ?? [])
                let flags = run.kind?.isFix == true ? AgentPrompt.fixFlags(content) : nil
                if !feedback.isEmpty {
                    annotations[key, default: Annotation(order: Int.max / 2)].reviewedFeedback.formUnion(feedback)
                }
                if let flags {
                    let account = current.rolloutAccount ?? rolloutAccount ?? pendingAccount
                    annotations[key, default: Annotation()].rollouts[account, default: RolloutNote()].flags = flags
                    reconcileRollout(account: account)
                }
                if !feedback.isEmpty || flags != nil { save() }
                // The waiting step now prevents retries. Don't let the old stamp mask new work on this head.
                if blocked, autoFired.removeValue(forKey: key) != nil {
                    UserDefaults.standard.set(autoFired, forKey: "autoFired")
                }
                let refs = AgentPrompt.parseResolve(content)
                if blocked, !refs.isEmpty {
                    updateRun(key) { $0.resolveNote = "Left threads open because this round reported a blocker." }
                }
                let body = AgentPrompt.parseBody(content)
                let summary = AgentPrompt.parseBodyChanges(content)
                let ready = pullRequests.first { $0.key == key }.map { !$0.isDraft } ?? false
                if ready, run.kind != .fixhelp, issues.contains(where: { $0.status == .complete || $0.status == .rejected }) {
                    updateRun(key) {
                        $0.needsApproval = true
                        $0.approvedIssues = []
                        $0.pendingResolve = blocked ? [] : refs
                        $0.pendingBody = body
                        $0.pendingBodySummary = summary
                    }
                } else {
                    if !blocked { await resolveThreads(key: key, repo: run.repo, refs: refs) }
                    if let body { await replaceBody(key: key, repo: run.repo, body: body, summary: summary) }
                }
            }
    }

    private func pullNumber(_ key: String) -> Int? {
        key.split(separator: "#").last.flatMap { Int($0) }
    }

    private func replaceBody(key: String, repo: String, body: String, summary: String?) async {
        guard let number = pullNumber(key) else { return }
        do {
            let data = try await API.rest("GET", "repos/\(repo)/pulls/\(number)")
            let current = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["body"] as? String ?? ""
            guard current.trimmingCharacters(in: .whitespacesAndNewlines) != body else { return }
            _ = try await API.rest("PATCH", "repos/\(repo)/pulls/\(number)", json: ["body": body])
            updateRun(key) {
                $0.previousBody = current
                $0.newBody = body
                $0.bodySummary = summary
                $0.bodyNote = nil
            }
        } catch {
            updateRun(key) { $0.bodyNote = "couldn't update the description: \(GitHubClient.friendlyMessage(error))" }
        }
    }

    func approveFindings(_ pr: WorkItem, _ ids: [Int]) {
        guard let run = agentRuns[pr.key], run.kind?.isFix == true else { return }
        updateRun(pr.key) { $0.approvedIssues = Array(Set(($0.approvedIssues ?? []) + ids)).sorted() }
        guard run.needsApproval == true, let updated = agentRuns[pr.key], updated.unapproved.isEmpty else { return }
        let refs = updated.pendingResolve ?? []
        let body = updated.pendingBody
        let summary = updated.pendingBodySummary
        updateRun(pr.key) {
            $0.pendingResolve = nil
            $0.pendingBody = nil
            $0.pendingBodySummary = nil
        }
        Task {
            await resolveThreads(key: pr.key, repo: run.repo, refs: refs)
            if let body { await replaceBody(key: pr.key, repo: run.repo, body: body, summary: summary) }
        }
    }

    func undoBody(_ pr: WorkItem) {
        guard let run = agentRuns[pr.key], let previous = run.previousBody, let number = pullNumber(pr.key) else { return }
        Task {
            do {
                _ = try await API.rest("PATCH", "repos/\(run.repo)/pulls/\(number)", json: ["body": previous])
                updateRun(pr.key) {
                    $0.previousBody = nil
                    $0.newBody = nil
                    $0.bodySummary = nil
                    $0.bodyNote = "description restored"
                }
            } catch {
                updateRun(pr.key) { $0.bodyNote = "couldn't restore the description: \(GitHubClient.friendlyMessage(error))" }
            }
        }
    }

    private func resolveThreads(key: String, repo: String, refs: [String]) async {
        guard !refs.isEmpty, let number = key.split(separator: "#").last.flatMap({ Int($0) }) else { return }
        do {
            let result = try await GitHubClient.resolveBotThreads(repo: repo, number: number, refs: refs)
            updateRun(key) {
                $0.resolvedThreads = result.resolved
                $0.resolveNote = result.skipped > 0 ? "\(result.skipped) left open: not a bot thread, not found, or github refused" : nil
            }
        } catch {
            updateRun(key) { $0.resolveNote = "couldn't resolve threads: \(GitHubClient.friendlyMessage(error))" }
        }
    }

    var focusRequest: FocusRequest? {
        guard signedIn, hasSyncedThisLaunch, UserDefaults.standard.bool(forKey: FocusRequest.enabledKey),
              let scope = RepositoryScope(rawValue: UserDefaults.standard.string(forKey: FocusRequest.scopeKey) ?? "*") else { return nil }
        let request = FocusRequest(state: self, scope: scope)
        return request.items.isEmpty ? nil : request
    }

    func focusSettingsChanged() {
        focusSettingsRevision &+= 1
    }

    private func observeFocus() {
        let request = withObservationTracking {
            _ = focusSettingsRevision
            return focusRequest
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeFocus() }
        }
        updateFocus(request)
    }

    func updateFocus(_ request: FocusRequest?, retry: Bool = false) {
        focus.update(request, retry: retry) { [weak self] request in
            guard let self, self.focusRequest == request else { throw CancellationError() }
            let answer = try await self.runFocus(request)
            guard self.focusRequest == request else { throw CancellationError() }
            return answer
        }
    }

    func webRows(in id: UUID? = nil) -> [BoardEntry<WebRow>] {
        boardRows(in: id).map { $0.map(webRow) }
    }

    func filterFromWeb(_ fields: [String: String], in id: UUID? = nil) -> Bool {
        guard id == nil || boardTab(id) != nil else { return false }
        if fields == ["unread": "1"] || fields == ["unread": "0"] {
            return setUnreadOnly(fields["unread"] == "1", in: id)
        }
        if fields == ["hideRequested": "1"] || fields == ["hideRequested": "0"] {
            return setHideRequested(fields["hideRequested"] == "1", in: id)
        }
        if fields == ["show": "all"] {
            showAllRepositories(in: id)
            return true
        }
        guard fields.count == 2, let repo = fields["repo"], let visible = fields["visible"],
              visible == "0" || visible == "1" else { return false }
        return setRepository(repo, visible: visible == "1", in: id)
    }

    func webRow(_ pr: WorkItem) -> WebRow {
        let note = annotation(for: pr)
        return WebRow(
            key: pr.key, repo: pr.repo, number: pr.number, title: pr.title, url: pr.url,
            emoji: note.emoji, isIssue: pr.isIssue, priority: note.priority.rawValue,
            pill: pill(for: pr), needsYou: isUnread(pr), focused: focus.key == pr.key,
            lanes: pr.isIssue ? [] : [ciSummary(for: pr)].compactMap { $0 } + visibleLanes.compactMap { spec in pr.lanes[spec.id].map { spec.text(for: $0.state) } },
            mergeOffer: merging.contains(pr.id) ? nil : pr.mergeOffer,
            queueLabel: pr.inMergeQueue ? (pr.shipState == .none || pr.shipState == .ready ? "queued" : pr.shipState.label) : nil,
            batchOptions: pr.isIssue && workflow.rolloutBatching && rolloutAccount != nil
                ? WebBatchOptions(revision: batchRevision, choices: activeBatches.map { ($0.id, Redactor.text($0.name, redacted)) },
                                  redacted: redacted) : nil
        )
    }

    func performFromWeb(key: String, action: String) -> Bool {
        guard let pr = pullRequests.first(where: { $0.key == key }),
              let wanted = pill(for: pr)?.webAction(action), wanted != .batchForRollout, wanted != .unbatchForRollout
        else { return false }
        if agentRuns[pr.key]?.isActive == true, [.autofix, .plan, .fixTest].contains(wanted) { return false }
        perform(wanted, on: pr)
        return true
    }

    nonisolated static let boardRefreshSeconds: UInt64 = 120

    func autoRefresh(every seconds: UInt64 = AppState.boardRefreshSeconds) async {
        await codespaces.migrateLegacyPool()
        WebServer.shared.startIfEnabled()
        pollAgents()
        await refresh()
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(RateBudget.shared.nextRefreshDelay(normal: TimeInterval(seconds))))
            guard !Task.isCancelled else { return }
            await refresh()
        }
    }

    func loadCache(_ data: Data) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let snapshot = try? decoder.decode(Snapshot.self, from: data) else { return }
        pullRequests = snapshot.pullRequests
        if signedIn {
            rolloutAccount = snapshot.account
            if let rolloutAccount {
                migrateBatches(account: rolloutAccount)
                reconcileRollout(account: rolloutAccount)
            }
        }
        lastRefreshed = snapshot.fetchedAt
    }

    private func saveCache() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let snapshot = Snapshot(fetchedAt: lastRefreshed ?? Date(), pullRequests: pullRequests, account: rolloutAccount)
        guard let data = try? encoder.encode(snapshot) else { return }
        try? data.write(to: cacheURL, options: .atomic)
    }

    private struct Snapshot: Codable {
        let fetchedAt: Date
        let pullRequests: [WorkItem]
        let account: String?
    }

    private func clearSettledReviewRequests(for prs: [WorkItem]) {
        var changed = false
        for pr in prs {
            guard let requestedAt = annotations[pr.key]?.reviewRequestedAt else { continue }
            let settled = pr.review != .reviewRequired || pr.isDraft
            let answered = (pr.lastFeedbackAt ?? .distantPast) > requestedAt
            guard settled || answered else { continue }
            annotations[pr.key]?.reviewRequestedAt = nil
            changed = true
        }
        if changed { save() }
    }

    private func seedOrdering(for prs: [WorkItem]) {
        let unseen = prs
            .filter { annotations[$0.key] == nil || annotations[$0.key]?.order == Int.max / 2 }
            .sorted { $0.updatedAt > $1.updatedAt }
        guard !unseen.isEmpty else { return }

        let minOrder = annotations.values.map(\.order).filter { $0 < Int.max / 2 }.min() ?? unseen.count
        var next = minOrder - unseen.count
        for pr in unseen {
            var fresh = Annotation(order: next, lastSeenFeedbackAt: pr.lastFeedbackAt)
            let oldKey = annotations.pullKey(pr.key)
            if let prior = annotations.removeValue(forKey: oldKey) {
                fresh = prior
                fresh.order = next
                fresh.lastSeenFeedbackAt = pr.lastFeedbackAt
            }
            for plugin in plugins { plugin.seed(&fresh) }
            annotations[pr.key] = fresh
            next += 1
        }
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: storeURL), !data.isEmpty else { return }

        guard let decoded = try? AnnotationStore.decode(data) else {
            quarantine(data, reason: "could not be parsed")
            return
        }

        annotations = decoded.annotations
        batches = decoded.batches
    }

    func exportSettings() throws -> Data {
        try SettingsFile(defaults: .standard, workflow: workflow, pools: codespaces.pools, lanes: lanes).encoded()
    }

    func importSettings(_ settings: SettingsFile) throws {
        let localLanes = try settings.restore(defaults: .standard, codespaces: codespaces, lanesURL: lanesURL, installed: installed)
        autoMode = false
        WebServer.shared.stop()
        workflow = settings.workflow
        redacted = settings.redacted
        boardColorScheme = settings.boardColorScheme ?? .interactionBased
        sortMode = settings.sortMode
        disabledPlugins = Set(settings.disabledPlugins)
        testsDisabledRepos = Set(settings.testsDisabledRepos.map { $0.lowercased() })
        userLanes = localLanes
        Task { await refresh() }
    }

    func previewLanes(_ data: Data) throws -> CheckLaneImport {
        try CheckLaneImport(data: data, destination: lanesURL, plugins: installed.flatMap(\.lanes))
    }

    func importLanes(_ preview: CheckLaneImport) throws {
        userLanes = try preview.save()
        Task { await refresh() }
    }

    private func loadLanes() {
        guard let data = try? Data(contentsOf: lanesURL), !data.isEmpty else { return }
        do {
            userLanes = try JSONDecoder().decode([LaneSpec].self, from: data)
        } catch {
            errorMessage = "lanes.json couldn't be read: \(error.localizedDescription)"
        }
    }

    private func quarantine(_ data: Data, reason: String) {
        let backup = storeURL.deletingLastPathComponent()
            .appendingPathComponent("annotations.recovered.json")
        try? data.write(to: backup, options: .atomic)
        errorMessage = "your tags \(reason). a copy is saved at annotations.recovered.json"
    }

    @discardableResult
    func save() -> Bool {
        guard !isPreview else { return true }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try encoder.encode(AnnotationStore(annotations: annotations, batches: batches)).write(to: storeURL, options: .atomic)
            return true
        } catch {
            errorMessage = "Couldn't save annotations and rollout batches: \(error.localizedDescription)"
            return false
        }
    }
}

enum SignInProgress: Equatable {
    case starting
    case waiting(code: String, url: String)
    case failed(String)
}
