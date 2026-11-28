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
final class GlabService {
    @ObservationIgnored weak var ownershipSettings: SettingsManager?

    func owns(_ request: GitLabMergeRequest, userID: Int) -> Bool {
        request.isOwned(by: userID, includingAssignee: ownershipSettings?.treatAssignedMergeRequestsAsOwn == true)
    }

    var evidenceAccountContext: EvidenceContext {
        let account = resolvedHost.flatMap { host in
            currentUsername.map { GitLabAccountIdentity(host: host, username: $0, userID: authenticatedUserID) }
        }
        return .init(account: account, accountRevision: accountRevision)
    }

    typealias CommandRunner = @MainActor (URL, [String], [String: String], TimeInterval, (@MainActor @Sendable () -> Bool)?) async throws -> ProcessRunner.Output
    @ObservationIgnored private let commandRunner: CommandRunner
    @ObservationIgnored var acceptAuthenticatedAccount: ((GitLabAccountIdentity) -> Bool)?
    @ObservationIgnored var clearAuthenticatedAccount: (() -> Void)?
    @ObservationIgnored var knownAccountUsernames: ((GitLabAccountIdentity) -> Set<String>)?
    @ObservationIgnored var unambiguousAccountUsernames: ((GitLabAccountIdentity) -> Set<String>)?
    @ObservationIgnored private var feedbackAccountObservers: [UUID: @MainActor (FeedbackAccountKindUpdate) -> Void] = [:]
    @ObservationIgnored private var feedbackAccountRevision: UInt64 = 0
    // Account-kind evidence for the current login session. Public actions use fresh GitLab reads.
    @ObservationIgnored private var feedbackAccountCacheKey: GitLabAccountSession?
    @ObservationIgnored private var feedbackAccountCache: [Int: AuthorFeedbackPolicy.AccountKind] = [:]
    @ObservationIgnored private var localFeedbackAccountReads: [Int: Task<AuthorFeedbackPolicy.AccountKind, Error>] = [:]
    @ObservationIgnored private var localAutomationAuthors: [GitLabAccountIdentity: Set<Int>] = [:]
    @ObservationIgnored private var recentDiscussions: [GitLabMergeRequestID: (readAt: Date, discussions: [GitLabMergeRequestDiscussion])] = [:]
    @ObservationIgnored var reviewerActivity: [Int: (host: String, expiresAt: Date, ranks: Task<[Int: Int], Never>)] = [:]

    private func clearReviewerActivity() {
        for activity in reviewerActivity.values { activity.ranks.cancel() }
        reviewerActivity.removeAll()
    }

    func cachedDiscussions(projectID: Int, iid: Int) -> (readAt: Date, discussions: [GitLabMergeRequestDiscussion])? {
        recentDiscussions[GitLabMergeRequestID(projectID: projectID, iid: iid)]
    }

    func rememberDiscussions(_ discussions: [GitLabMergeRequestDiscussion], projectID: Int, iid: Int, readAt: Date) {
        let key = GitLabMergeRequestID(projectID: projectID, iid: iid)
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
        let key = GitLabAccountIdentity(host: host, username: username)
        let previous = localAutomationAuthors[key] ?? []
        let current = Set(ids.filter { $0 > 0 })
        localAutomationAuthors[key] = current
        guard resolvedHost == host, currentUsername == username else { return }
        let session = GitLabAccountSession(host: host, username: username, revision: accountRevision)
        for id in previous.symmetricDifference(current).sorted() {
            let cached = cachedFeedbackAccountKind(userID: id, in: session) ?? .unknown
            publishFeedbackAccountKind(userID: id, kind: current.contains(id) ? .automation : cached,
                host: host, username: username, accountRevision: accountRevision)
        }
    }

    private func cachedFeedbackAccountKind(userID: Int, in session: GitLabAccountSession) -> AuthorFeedbackPolicy.AccountKind? {
        guard resolvedHost == session.host, currentUsername == session.username, accountRevision == session.revision,
              feedbackAccountCacheKey == session else { return nil }
        return feedbackAccountCache[userID]
    }

    func feedbackAccountKindForLocalUse(userID: Int, host: String) async throws -> AuthorFeedbackPolicy.AccountKind {
        guard resolvedHost == host, let username = currentUsername else { throw GlabError.notAuthenticated }
        let session = GitLabAccountSession(host: host, username: username, revision: accountRevision)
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
        let key = GitLabAccountSession(host: host, username: username, revision: accountRevision)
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
    init(commandRunner: @escaping CommandRunner = { executable, arguments, environment, timeout, authorization in
        try await ProcessRunner.run(executable, arguments: arguments, environment: environment, timeout: timeout, authorizeLaunch: authorization)
    }) {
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
            !Task.isCancelled && self.glabPath == executable && self.accountRevision == revision
                && self.resolvedHost == host && self.currentUsername == username && shouldProceed()
        }
        guard authorization() else { throw CancellationError() }
        return try await commandRunner(executable, arguments, environment, timeout, authorization)
    }

    func freshSession() -> GlabService {
        let session = GlabService(commandRunner: commandRunner)
        session.ownershipSettings = ownershipSettings
        return session
    }

    /// Path to the resolved `glab` executable. Set by `OnboardingDetector` / `recheck()`.
    var glabPath: URL? {
        didSet {
            if glabPath != oldValue {
                resetAccountIdentity()
            }
        }
    }

    /// Username on the default host, set only when that host is authenticated.
    var currentUsername: String? {
        didSet { if currentUsername != oldValue { resetAccountIdentity() } }
    }

    /// Resolved GitLab host, e.g. `"gitlab.com"` or a self-hosted instance.
    var resolvedHost: String? {
        didSet { if resolvedHost != oldValue { resetAccountIdentity() } }
    }

    private(set) var authenticatedUserID: Int?

    func resetAccountIdentity() {
        authenticatedUserID = nil
        feedbackAccountCacheKey = nil
        feedbackAccountCache.removeAll()
        for read in localFeedbackAccountReads.values { read.cancel() }
        localFeedbackAccountReads.removeAll()
        accountRevision &+= 1
        clearAuthenticatedAccount?()
    }

    func confirmAuthenticatedAccount(_ account: GitLabAccountIdentity, revision: UInt64) -> Bool {
        guard resolvedHost == account.host, currentUsername == account.username, accountRevision == revision,
              let userID = account.userID, userID > 0, !Task.isCancelled else { return false }
        guard authenticatedUserID == nil || authenticatedUserID == userID else { return false }
        authenticatedUserID = userID
        _ = acceptAuthenticatedAccount?(account)
        return true
    }

    /// A round-trip through another account must not revive earlier session data.
    private(set) var accountRevision: UInt64 = 0 {
        didSet {
            recentDiscussions.removeAll()
            clearReviewerActivity()
        }
    }

    /// All hosts glab reports as logged in.
    var authedHosts: [AuthedHost] = []

    /// Authentication state relative to the default host.
    var authStatus: AuthStatus = .unknown
    @ObservationIgnored private var authenticationCheck: Task<GlabError?, Never>?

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

    func fetchTodos(host: String? = nil) async -> Result<[Todo], GlabError> {
        guard let glabPath else { return .failure(.glabNotInstalled) }
        let output: ProcessRunner.Output
        do {
            output = try await runCommand(
                glabPath,
                arguments: ["api", "--paginate", "/todos?per_page=100&state=pending"] + Self.hostArguments(host),
                environment: Self.shellEnvironment,
                timeout: 45
            )
        } catch ProcessRunner.RunError.timedOut {
            return .failure(.timedOut)
        } catch {
            return .failure(.unknown(String(describing: error)))
        }

        guard output.exitCode == 0 else {
            return .failure(GlabError.classify(exitCode: output.exitCode, stderr: output.stderr))
        }
        do {
            let todos = try Self.decodeTodos(output.stdout)
            return .success(todos)
        } catch {
            let snippet = String(data: output.stdout.prefix(200), encoding: .utf8) ?? ""
            Log.glab.error("Decode failed: \(error.localizedDescription, privacy: .private) — \(snippet, privacy: .private)")
            return .failure(.decoding(error.localizedDescription))
        }
    }

    func markAsDone(id: Int, host: String? = nil, shouldProceed: @escaping @MainActor @Sendable () -> Bool) async -> Result<Void, GlabError> {
        guard let glabPath else { return .failure(.glabNotInstalled) }
        let output: ProcessRunner.Output
        do {
            output = try await runWriteCommand(
                glabPath,
                arguments: ["api", "--method", "POST", "/todos/\(id)/mark_as_done"] + Self.hostArguments(host),
                environment: Self.shellEnvironment,
                timeout: 15, shouldProceed: shouldProceed
            )
        } catch ProcessRunner.RunError.timedOut {
            return .failure(.timedOut)
        } catch {
            return .failure(.unknown(String(describing: error)))
        }
        guard output.exitCode == 0 else {
            return .failure(GlabError.classify(exitCode: output.exitCode, stderr: output.stderr))
        }
        return .success(())
    }

    func mergeRequestAuthor(projectID: Int, iid: Int, host: String) async throws -> Todo.Author {
        guard let glabPath else { throw GlabError.glabNotInstalled }
        let output = try await runCommand(
            glabPath,
            arguments: ["api", "/projects/\(projectID)/merge_requests/\(iid)", "--hostname", host],
            environment: Self.shellEnvironment,
            timeout: 15
        )
        guard output.exitCode == 0 else {
            throw GlabError.classify(exitCode: output.exitCode, stderr: output.stderr)
        }
        struct MergeRequest: Decodable {
            let author: Todo.Author
        }
        return try JSONDecoder().decode(MergeRequest.self, from: output.stdout).author
    }

    private static func hostArguments(_ host: String?) -> [String] {
        host.map { ["--hostname", $0] } ?? []
    }

    /// Refreshes `resolvedHost`, `authedHosts`, `authStatus` and `currentUsername`
    /// by parsing `glab auth status`. Probe failures preserve the last known
    /// account; an explicit missing login is reflected in `authStatus`.
    @discardableResult
    func recheck() async -> GlabError? {
        if let authenticationCheck { return await authenticationCheck.value }
        let task = Task { await performRecheck() }
        authenticationCheck = task
        let result = await task.value
        authenticationCheck = nil
        return result
    }

    private func performRecheck() async -> GlabError? {
        guard let glabPath else {
            authStatus = .notAuthenticated
            return .glabNotInstalled
        }

        let revision = accountRevision
        let probedHost = await resolveHost(executable: glabPath)
        guard self.glabPath == glabPath, accountRevision == revision else { return nil }
        let result = await probeAuthedHosts(executable: glabPath, defaultHost: probedHost ?? resolvedHost)
        guard self.glabPath == glabPath, accountRevision == revision else { return nil }
        switch result {
        case .success(let hosts): authedHosts = hosts
        case .failure(let error): return error
        }
        if let probedHost { resolvedHost = probedHost }

        if let defaultHost = resolvedHost,
           let entry = authedHosts.first(where: { $0.host == defaultHost }) {
            currentUsername = entry.username
            authStatus = .authenticated
            return nil
        }

        currentUsername = nil

        if authedHosts.isEmpty {
            authStatus = .notAuthenticated
            return nil
        }

        authStatus = .wrongDefaultHost(authedHosts: authedHosts)
        return nil
    }

    private func resolveHost(executable: URL) async -> String? {
        let output: ProcessRunner.Output
        do {
            output = try await runCommand(
                executable,
                arguments: ["config", "get", "host"],
                environment: Self.shellEnvironment,
                timeout: 5
            )
        } catch {
            return nil
        }
        guard output.exitCode == 0 else { return nil }
        let host = String(data: output.stdout, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let host, !host.isEmpty else { return nil }
        return host
    }

    private func probeAuthedHosts(executable: URL, defaultHost: String?) async -> Result<[AuthedHost], GlabError> {
        let output: ProcessRunner.Output
        do {
            output = try await runCommand(
                executable,
                arguments: ["auth", "status"],
                environment: Self.shellEnvironment,
                timeout: 10
            )
        } catch ProcessRunner.RunError.timedOut {
            return .failure(.timedOut)
        } catch {
            return .failure(.unknown(error.localizedDescription))
        }
        // A multi-host report may contain a valid login even when another host fails.
        let stdoutString = String(data: output.stdout, encoding: .utf8) ?? ""
        let report = (output.stderr + "\n" + stdoutString).trimmingCharacters(in: .whitespacesAndNewlines)
        let hosts = Self.parseAuthedHosts(from: report)
        guard output.exitCode != 0, !hosts.contains(where: { $0.host == defaultHost }) else { return .success(hosts) }
        let diagnostic = Self.authenticationDiagnostic(report, host: defaultHost)
        let error = GlabError.classify(exitCode: output.exitCode, stderr: diagnostic)
        if case .network = error { return .failure(error) }
        let lower = diagnostic.lowercased()
        if error == .notAuthenticated || lower.contains("not logged in") || lower.contains("no token found") {
            return .success(hosts)
        }
        return .failure(diagnostic.isEmpty ? .nonZeroExit(code: output.exitCode, stderr: report) : error)
    }

    /// glab reports one unindented host followed by its indented diagnostics.
    /// Never let another host's missing token explain a default-host failure.
    private static func authenticationDiagnostic(_ report: String, host: String?) -> String {
        guard let host else { return report }
        let lines = report.components(separatedBy: "\n")
        if let index = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == host }) {
            return lines.dropFirst(index + 1).prefix { $0.isEmpty || $0.first?.isWhitespace == true }
                .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let scoped = lines.filter {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix(host + ":")
                || $0.contains("https://" + host + "/") || $0.contains("http://" + host + "/")
        }.joined(separator: "\n")
        return scoped.isEmpty && lines.count == 1 ? report : scoped
    }

    /// Backfills `resolvedHost` from a fetched todo's `target_url` when
    /// `glab config get host` didn't return anything. Call after a successful
    /// fetch when `resolvedHost == nil`.
    func resolveHostFromTodos(_ todos: [Todo]) {
        guard resolvedHost == nil,
              let host = Self.parseHost(from: todos.first?.targetURL)
        else { return }
        resolvedHost = host
    }

    // MARK: - Pure helpers (used by the service and tests)

    nonisolated static func decodeTodos(_ data: Data) throws -> [Todo] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            let primary = ISO8601DateFormatter()
            primary.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = primary.date(from: raw) { return date }
            let fallback = ISO8601DateFormatter()
            fallback.formatOptions = [.withInternetDateTime]
            if let date = fallback.date(from: raw) { return date }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO8601 date: \(raw)"
            )
        }
        return try GlabPaginatedJSON.decode(Todo.self, from: data, decoder: decoder)
    }

    nonisolated static func parseHost(from url: URL?) -> String? {
        guard let url, let host = url.host, !host.isEmpty else { return nil }
        return host
    }

    /// Parses `Logged in to <host> as <username>` lines out of `glab auth status`
    /// output. Deduplicates on host, preserving the first occurrence.
    nonisolated static func parseAuthedHosts(from text: String) -> [AuthedHost] {
        guard let regex = try? NSRegularExpression(pattern: #"Logged in to (\S+) as (\S+)"#) else {
            return []
        }
        var seen = Set<String>()
        var results: [AuthedHost] = []
        for raw in text.split(whereSeparator: { $0.isNewline }) {
            let line = String(raw)
            let range = NSRange(line.startIndex..., in: line)
            guard let match = regex.firstMatch(in: line, range: range),
                  match.numberOfRanges >= 3,
                  let hostRange = Range(match.range(at: 1), in: line),
                  let userRange = Range(match.range(at: 2), in: line)
            else { continue }
            let host = String(line[hostRange])
            if seen.insert(host).inserted {
                results.append(AuthedHost(host: host, username: String(line[userRange])))
            }
        }
        return results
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
