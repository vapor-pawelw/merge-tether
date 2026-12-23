import Foundation
import Observation

struct FeedbackAccountKindUpdate: Sendable {
    let host: String
    let username: String
    let accountRevision: UInt64
    let userID: Int
    let kind: AuthorFeedbackPolicy.AccountKind
    let revision: UInt64
}

@MainActor
@Observable
final class CodeHostService {
    let provider: CodeHost
    @ObservationIgnored var githubState = GitHubSession()
    var gitHubOrganizationAccessBlock: GitHubOrganizationAccessBlock?
    @ObservationIgnored let githubRefreshDiagnostics = GitHubRefreshDiagnostics()
    var api: any CodeHostProvider {
        switch provider {
        case .gitLab: GitLabProvider(service: self)
        case .gitHub: GitHubProvider(service: self)
        }
    }

    @ObservationIgnored weak var ownershipSettings: SettingsManager?
    /// Only interactive board sessions own a selection. A short-lived worker
    /// has a separate authorization for one already identified request.
    @ObservationIgnored var usesBoardSources = false

    var boardAccount: BoardSourceAccount? {
        guard authStatus == .authenticated, let host = resolvedHost, let username = currentUsername,
              let userID = authenticatedUserID else { return nil }
        return .init(provider: provider, host: host, userID: userID, username: username)
    }

    var boardFilter: BoardRepositoryFilter {
        guard usesBoardSources else { return .all }
        guard let settings = ownershipSettings, settings.isEnabled(provider), let account = boardAccount else { return .none }
        return settings.boardSources(for: account).filter(for: account.username)
    }

    /// Invalidate in-flight reads and old card commands without forgetting a verified login.
    func boardSourcesDidChange() {
        accountRevision &+= 1
    }

    /// Old work, seen cards and pending reviews can trigger an exact lookup
    /// outside the current listing. A numeric project ID alone is insufficient
    /// to admit an unknown repository to a restricted board.
    func includesBoardTarget(_ target: MRAutomationScope.Target) -> Bool {
        let filter = boardFilter
        if filter == .all { return true }
        guard !filter.isEmpty, let settings = ownershipSettings,
              target.host == resolvedHost, target.username == currentUsername else { return false }
        if let request = settings.mrLifecycleLedger.request(for: target) ?? settings.reviewAssignments.request(for: target) {
            return filter.includes(request.webURL)
        }
        if let url = settings.hiddenReviewDetails[target]?.url ?? settings.reviewAssignments.incomingReviewFilter.entries[target]?.url {
            return filter.includes(url)
        }
        if let intent = settings.mrActionIntents.first(where: { $0.target == target }) {
            return filter.includes(intent.request.webURL)
        }
        return filter.includes(settings.assistantHandoffs.first(where: { $0.key.automationTarget == target })?.mergeRequestURL)
    }

    func owns(_ request: ChangeRequest, userID: Int) -> Bool {
        request.isOwned(by: userID, includingAssignee: ownershipSettings?.treatAssignedMergeRequestsAsOwn == true)
    }

    var evidenceAccountContext: EvidenceContext {
        let account = resolvedHost.flatMap { host in
            currentUsername.map { CodeHostAccount(host: host, username: $0, userID: authenticatedUserID) }
        }
        return .init(account: account, accountRevision: accountRevision)
    }

    typealias CommandRunner = @MainActor (URL, [String], [String: String], TimeInterval, (@MainActor @Sendable () -> Bool)?) async throws -> ProcessRunner.Output
    @ObservationIgnored private let commandRunner: CommandRunner
    @ObservationIgnored var acceptAuthenticatedAccount: ((CodeHostAccount) -> Bool)?
    @ObservationIgnored var clearAuthenticatedAccount: (() -> Void)?
    @ObservationIgnored var knownAccountUsernames: ((CodeHostAccount) -> Set<String>)?
    @ObservationIgnored var unambiguousAccountUsernames: ((CodeHostAccount) -> Set<String>)?
    @ObservationIgnored private var feedbackAccountObservers: [UUID: @MainActor (FeedbackAccountKindUpdate) -> Void] = [:]
    @ObservationIgnored private var feedbackAccountRevision: UInt64 = 0
    // Account-kind evidence for the current login session. Public actions use fresh evidence.
    @ObservationIgnored private var feedbackAccountCacheKey: CodeHostSession?
    @ObservationIgnored private var feedbackAccountCache: [Int: AuthorFeedbackPolicy.AccountKind] = [:]
    @ObservationIgnored private var localFeedbackAccountReads: [Int: Task<AuthorFeedbackPolicy.AccountKind, Error>] = [:]
    @ObservationIgnored private var localAutomationAuthors: [CodeHostAccount: Set<Int>] = [:]
    @ObservationIgnored private var recentDiscussions: [ChangeRequestID: (readAt: Date, discussions: [ReviewDiscussion])] = [:]
    @ObservationIgnored var reviewerActivity: [Int: (host: String, expiresAt: Date, ranks: Task<[Int: Int], Never>)] = [:]

    private func clearReviewerActivity() {
        for activity in reviewerActivity.values { activity.ranks.cancel() }
        reviewerActivity.removeAll()
    }

    func cachedDiscussions(projectID: Int, iid: Int) -> (readAt: Date, discussions: [ReviewDiscussion])? {
        recentDiscussions[ChangeRequestID(projectID: projectID, iid: iid)]
    }

    func rememberDiscussions(_ discussions: [ReviewDiscussion], projectID: Int, iid: Int, readAt: Date) {
        let key = ChangeRequestID(projectID: projectID, iid: iid)
        if let previous = recentDiscussions[key], previous.readAt > readAt { return }
        // Cap retained discussion bodies independently of the live API response.
        if discussions.reduce(0, { $0 + $1.notes.count }) > 1_000 ||
            discussions.reduce(0, { size, thread in size + thread.notes.reduce(0) { $0 + ($1.body?.utf8.count ?? 0) } }) > 512_000 {
            recentDiscussions.removeValue(forKey: key)
            return
        }
        recentDiscussions[key] = (readAt, discussions)
        if recentDiscussions.count > 16, let oldest = recentDiscussions.min(by: { $0.value.readAt < $1.value.readAt })?.key {
            recentDiscussions.removeValue(forKey: oldest)
        }
    }

    func updateLocalAutomationAuthors(_ ids: Set<Int>, host: String, username: String) {
        guard !host.isEmpty, !username.isEmpty else { return }
        let key = CodeHostAccount(host: host, username: username)
        let previous = localAutomationAuthors[key] ?? []
        let current = Set(ids.filter { $0 > 0 })
        localAutomationAuthors[key] = current
        guard resolvedHost == host, currentUsername == username else { return }
        let session = CodeHostSession(host: host, username: username, revision: accountRevision)
        for id in previous.symmetricDifference(current).sorted() {
            let cached = cachedFeedbackAccountKind(userID: id, in: session) ?? .unknown
            publishFeedbackAccountKind(userID: id, kind: current.contains(id) ? .automation : cached,
                host: host, username: username, accountRevision: accountRevision)
        }
    }

    private func cachedFeedbackAccountKind(userID: Int, in session: CodeHostSession) -> AuthorFeedbackPolicy.AccountKind? {
        guard resolvedHost == session.host, currentUsername == session.username, accountRevision == session.revision,
              feedbackAccountCacheKey == session else { return nil }
        return feedbackAccountCache[userID]
    }

    func feedbackAccountKindForLocalUse(userID: Int, host: String) async throws -> AuthorFeedbackPolicy.AccountKind {
        guard resolvedHost == host, let username = currentUsername else { throw CodeHostError.notAuthenticated }
        let session = CodeHostSession(host: host, username: username, revision: accountRevision)
        if let kind = cachedFeedbackAccountKind(userID: userID, in: session) { return kind }
        if let read = localFeedbackAccountReads[userID] { return try await read.value }

        let read = Task { try await feedbackAccountKind(userID: userID, host: host) }
        localFeedbackAccountReads[userID] = read
        defer { if accountRevision == session.revision { localFeedbackAccountReads[userID] = nil } }
        return try await read.value
    }

    func feedbackDisplayAccountKind(userID: Int, kind: AuthorFeedbackPolicy.AccountKind,
                                    host: String, username: String) -> AuthorFeedbackPolicy.AccountKind {
        localAutomationAuthors[.init(host: host, username: username)]?.contains(userID) == true ? .automation : kind
    }

    func observeFeedbackAccountKinds(_ observer: @escaping @MainActor (FeedbackAccountKindUpdate) -> Void) -> UUID {
        let token = UUID(); feedbackAccountObservers[token] = observer; return token
    }

    func removeFeedbackAccountObserver(_ token: UUID) { feedbackAccountObservers.removeValue(forKey: token) }

    func notifyFeedbackAccountKind(userID: Int, kind: AuthorFeedbackPolicy.AccountKind, host: String,
                                   username: String, accountRevision: UInt64) {
        guard !Task.isCancelled, userID > 0, resolvedHost == host, currentUsername == username,
              self.accountRevision == accountRevision else { return }
        let key = CodeHostSession(host: host, username: username, revision: accountRevision)
        if feedbackAccountCacheKey != key {
            feedbackAccountCacheKey = key
            feedbackAccountCache = [:]
        }
        if feedbackAccountCache.count >= 256, feedbackAccountCache[userID] == nil,
           let remove = feedbackAccountCache.keys.min() { feedbackAccountCache.removeValue(forKey: remove) }
        feedbackAccountCache[userID] = kind
        let displayed = feedbackDisplayAccountKind(userID: userID, kind: kind, host: host, username: username)
        publishFeedbackAccountKind(userID: userID, kind: displayed, host: host, username: username, accountRevision: accountRevision)
    }

    private func publishFeedbackAccountKind(userID: Int, kind: AuthorFeedbackPolicy.AccountKind,
                                           host: String, username: String, accountRevision: UInt64) {
        feedbackAccountRevision &+= 1
        let event = FeedbackAccountKindUpdate(host: host, username: username, accountRevision: accountRevision,
            userID: userID, kind: kind, revision: feedbackAccountRevision)
        for observer in Array(feedbackAccountObservers.values) { observer(event) }
    }

    // Keep command construction/decoding real in workflow tests while replacing
    // the external process boundary. Adapter tests retain the default runner.
    init(provider: CodeHost = .gitLab, commandRunner: @escaping CommandRunner = { executable, arguments, environment, timeout, authorization in
        try await ProcessRunner.run(executable, arguments: arguments, environment: environment, timeout: timeout, authorizeLaunch: authorization)
    }) {
        self.provider = provider
        self.commandRunner = commandRunner
    }

    func runCommand(_ executable: URL, arguments: [String], environment: [String: String],
                    timeout: TimeInterval) async throws -> ProcessRunner.Output {
        try await commandRunner(executable, arguments, environment, timeout, nil)
    }

    func runWriteCommand(_ executable: URL, arguments: [String], environment: [String: String],
                         timeout: TimeInterval, shouldProceed: @escaping @MainActor @Sendable () -> Bool) async throws -> ProcessRunner.Output {
        let revision = accountRevision, host = resolvedHost, username = currentUsername
        let authorization: @MainActor @Sendable () -> Bool = {
            !Task.isCancelled && self.executableURL == executable && self.accountRevision == revision
                && self.resolvedHost == host && self.currentUsername == username && shouldProceed()
        }
        guard authorization() else { throw CancellationError() }
        return try await commandRunner(executable, arguments, environment, timeout, authorization)
    }

    func freshSession() -> CodeHostService {
        let session = CodeHostService(provider: provider, commandRunner: commandRunner)
        session.githubState.draftDirectory = githubState.draftDirectory
        if provider == .gitHub { session.resolvedHost = resolvedHost }
        session.ownershipSettings = ownershipSettings
        return session
    }

    /// Path to the signed-in CLI for this connection.
    var executableURL: URL? {
        didSet {
            if executableURL != oldValue {
                resetAccountIdentity()
            }
        }
    }

    /// Username on the default host, set only when that host is authenticated.
    var currentUsername: String? {
        didSet { if currentUsername != oldValue { resetAccountIdentity() } }
    }

    /// Host for this single service connection.
    var resolvedHost: String? {
        didSet { if resolvedHost != oldValue { resetAccountIdentity() } }
    }

    private(set) var authenticatedUserID: Int?

    func disconnect() {
        authenticationCheck?.cancel()
        authenticationCheck = nil
        currentUsername = nil
        authStatus = .unknown
        authedHosts = []
        executableURL = nil
        resetAccountIdentity()
    }

    func resetAccountIdentity() {
        authenticatedUserID = nil
        feedbackAccountCacheKey = nil
        feedbackAccountCache.removeAll()
        for read in localFeedbackAccountReads.values { read.cancel() }
        localFeedbackAccountReads.removeAll()
        accountRevision &+= 1
        clearAuthenticatedAccount?()
    }

    func confirmAuthenticatedAccount(_ account: CodeHostAccount, revision: UInt64) -> Bool {
        guard resolvedHost == account.host, currentUsername == account.username, accountRevision == revision,
              let userID = account.userID, userID > 0, !Task.isCancelled else { return false }
        guard authenticatedUserID == nil || authenticatedUserID == userID else { return false }
        guard acceptAuthenticatedAccount?(account) != false else {
            authenticatedUserID = nil
            return false
        }
        authenticatedUserID = userID
        return true
    }

    /// A round-trip through another account must not revive earlier session data.
    private(set) var accountRevision: UInt64 = 0 {
        didSet {
            githubState.reset()
            gitHubOrganizationAccessBlock = nil
            recentDiscussions.removeAll()
            clearReviewerActivity()
        }
    }

    /// Accounts discovered by the adapter.
    var authedHosts: [AuthedHost] = []

    /// Authentication state relative to the default host.
    var authStatus: AuthStatus = .unknown
    @ObservationIgnored private var authenticationCheck: Task<CodeHostError?, Never>?

    struct AuthedHost: Sendable, Equatable, Hashable {
        let host: String
        let username: String
    }

    enum AuthStatus: Sendable, Equatable {
        case unknown
        case authenticated
        case wrongDefaultHost(authedHosts: [AuthedHost])
        case notAuthenticated
    }

    // MARK: - Commands

    /// Refreshes `resolvedHost`, `authedHosts`, `authStatus` and `currentUsername`
    /// using the selected adapter. Probe failures preserve the last known
    /// account; an explicit missing login is reflected in `authStatus`.
    @discardableResult
    func recheck() async -> CodeHostError? {
        if let authenticationCheck { return await authenticationCheck.value }
        let task = Task { await performRecheck() }
        authenticationCheck = task
        let result = await task.value
        // A cancelled probe can finish after a disconnect and a new connection.
        if authenticationCheck == task { authenticationCheck = nil }
        return result
    }

    private func performRecheck() async -> CodeHostError? {
        guard let executableURL else {
            authStatus = .notAuthenticated
            return .cliNotInstalled
        }

        return await api.authenticate(executable: executableURL)
    }

    static var shellEnvironment: [String: String] {
        var env: [String: String] = [
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/opt/local/bin:/usr/bin:/bin",
            "HOME": NSHomeDirectory(),
        ]
        let passthrough = [
            "USER", "LOGNAME", "LANG", "LC_ALL",
            "XDG_CONFIG_HOME", "GLAB_CONFIG_DIR",
            "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY",
        ]
        for key in passthrough {
            if let value = ProcessInfo.processInfo.environment[key] {
                env[key] = value
            }
        }
        return env
    }
}


// Source compatibility for existing integrations and test fixtures.
typealias GlabService = CodeHostService

extension CodeHostService {
    var glabPath: URL? {
        get { executableURL }
        set { executableURL = newValue }
    }
}
