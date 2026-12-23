import Foundation

/// Only immutable repository node IDs are reused between reads. Status, account and write
/// evidence always come from the server. Sessions are discarded even on an A → B → A switch.
@MainActor
struct GitHubSession {
    var repositories: [Int: GitHubProvider.Repository] = [:]
    var draftDirectory = InstallationStorage.current.root.appendingPathComponent("GitHub Drafts", isDirectory: true)
    var checks: [Int: GitHubProvider.CheckIdentity] = [:]
    var mentionAuthors: [Todo.FeedbackIdentity: Todo.Author] = [:]
    var organizationAccessRead: Task<Void, Never>?
    var organizationAccessCheckedAt: ContinuousClock.Instant?

    mutating func reset() {
        repositories.removeAll()
        checks.removeAll()
        mentionAuthors.removeAll()
        organizationAccessRead?.cancel()
        organizationAccessRead = nil
        organizationAccessCheckedAt = nil
    }
}

@MainActor
struct GitHubProvider: CodeHostProvider {
    typealias Authorization = @MainActor @Sendable () -> Bool
    nonisolated static let writeTimeout: TimeInterval = 30
    let service: CodeHostService

    struct User: Decodable, Sendable {
        let id: Int
        let login: String
        let name: String?
        let avatar_url: URL?
        let type: String?

        var author: Todo.Author {
            .init(id: id, username: login, name: name ?? login, avatarURL: avatar_url)
        }
    }

    struct Repository: Decodable, Sendable {
        let id: Int
        let node_id: String
        let full_name: String
        let default_branch: String?
        let size: Int?

        func validate(id expected: Int? = nil, path: String? = nil) throws {
            guard id > 0, expected == nil || id == expected, !node_id.isEmpty,
                  CodeHost.isGitHubRepository(full_name),
                  path == nil || path?.caseInsensitiveCompare(full_name) == .orderedSame else {
                throw CodeHostError.decoding("GitHub returned a different repository")
            }
        }
    }

    struct Viewer: Decodable, Sendable {
        let databaseId: Int
        let login: String
    }

    struct GraphResponse<Value: Decodable>: Decodable {
        let data: Value?
        let errors: [GraphFailure]?
        struct GraphFailure: Decodable { let message: String }
    }

    struct PageInfo: Decodable, Sendable {
        let hasNextPage: Bool
        let endCursor: String?
    }

    enum ReadValidation: String {
        case incompleteConnection = "Incomplete GitHub connection"
        case changedDuringPagination = "GitHub results changed during pagination"
        case invalidCursor = "Invalid GitHub pagination cursor"
        case incompleteResults = "Incomplete GitHub results"
        case missingGraphQLData = "GitHub returned incomplete GraphQL data"
        case repositoryChanged = "GitHub repository changed"
        case invalidConversationRevision = "Invalid GitHub conversation revision"
        case conversationChanged = "GitHub conversation changed"
        case duplicateConversationData = "Duplicate GitHub conversation data"
        case unknownCommentState = "Unknown GitHub comment state"

        var error: CodeHostError { .decoding(rawValue) }
    }

    /// Only known field names and counts can enter a report. A server cursor or node
    /// could identify a private review even if the response body itself is omitted.
    struct CountMismatch: Error {
        enum Field: String { case reviews, reviewThreads, threadComments = "reviewThreads.comments" }
        let field: Field
        let expected: Int
        let received: Int
        let pages: Int

        static func validate(_ expected: Int?, received: Int, pages: Int, field: Field?,
                             fallback: ReadValidation) throws {
            guard let expected, expected != received else { return }
            guard let field else { throw fallback.error }
            throw Self(field: field, expected: expected, received: received, pages: pages)
        }
    }

    struct Connection<Node: Decodable & Sendable>: Decodable, Sendable {
        let nodes: [Node]
        let pageInfo: PageInfo
        let totalCount: Int?

        func complete(reporting field: CountMismatch.Field? = nil) throws -> [Node] {
            guard !pageInfo.hasNextPage else { throw ReadValidation.incompleteConnection.error }
            try CountMismatch.validate(totalCount, received: nodes.count, pages: 1, field: field, fallback: .incompleteConnection)
            return nodes
        }
    }

    /// BigInt is a decimal string on GitHub.com and may be a number on an enterprise server.
    struct NumericID: Decodable, Sendable {
        let value: Int
        init(from decoder: Decoder) throws {
            let field = try decoder.singleValueContainer()
            let number = (try? field.decode(Int.self)) ?? (try? field.decode(String.self)).flatMap(Int.init)
            guard let number, number > 0 else {
                throw DecodingError.dataCorruptedError(in: field, debugDescription: "Invalid GitHub ID")
            }
            value = number
        }
    }

    static var environment: [String: String] {
        var values = CodeHostService.shellEnvironment
        values.removeValue(forKey: "GLAB_CONFIG_DIR")
        values["GH_CONFIG_DIR"] = ProcessInfo.processInfo.environment["GH_CONFIG_DIR"]
        values["GH_PROMPT_DISABLED"] = "1"
        values["GH_NO_UPDATE_NOTIFIER"] = "1"
        values["GH_NO_EXTENSION_UPDATE_NOTIFIER"] = "1"
        return values
    }

    static func failure(_ error: Error) -> CodeHostError {
        if let error = error as? CodeHostError { return error }
        if case ProcessRunner.RunError.timedOut = error { return .timedOut }
        if error is DecodingError { return .decoding("Invalid GitHub response") }
        return .unknown(error.localizedDescription)
    }

    func user(host: String) async throws -> CodeHostUser {
        let account: User = try await get("user", host: host)
        guard account.id > 0, !account.login.isEmpty else { throw CodeHostError.notAuthenticated }
        return .init(id: account.id, username: account.login)
    }

    func validateViewer(_ viewer: Viewer) throws {
        guard viewer.databaseId > 0, viewer.login == service.currentUsername,
              service.authenticatedUserID == nil || service.authenticatedUserID == viewer.databaseId else {
            throw CodeHostError.notAuthenticated
        }
    }

    func checkedUser(host: String) async throws -> CodeHostUser {
        guard let login = service.currentUsername, let id = service.authenticatedUserID else {
            throw CodeHostError.notAuthenticated
        }
        return try await service.fetchAuthenticatedUser(host: host, expectedUsername: login, expectedUserID: id)
    }

    func repository(_ projectID: Int, _ host: String, fresh: Bool = false) async throws -> Repository {
        guard host == service.resolvedHost, projectID > 0 else { throw CodeHostError.notAuthenticated }
        if !fresh, let cached = service.githubState.repositories[projectID] { return cached }
        let repo: Repository = try await get("repositories/\(projectID)", host: host)
        try repo.validate(id: projectID)
        service.githubState.repositories[projectID] = repo
        return repo
    }

    func resolve(path: String, host: String) async throws -> Int {
        guard CodeHost.isGitHubRepository(path) else { throw CodeHostError.decoding("Invalid GitHub repository") }
        let repo: Repository = try await get("repos/\(path)", host: host)
        try repo.validate(path: path)
        service.githubState.repositories[repo.id] = repo
        return repo.id
    }

    enum ReadFormat {
        case diff, rawFile, pages

        var arguments: [String] {
            switch self {
            case .diff: ["-H", "Accept: application/vnd.github.diff"]
            case .rawFile: ["-H", "Accept: application/vnd.github.raw+json"]
            case .pages: ["--paginate", "--slurp"]
            }
        }
    }

    /// Keep arbitrary CLI flags out of REST reads. Typed fields and input
    /// files can implicitly change the HTTP method in gh.
    func read(_ path: String, host: String, format: ReadFormat, timeout: TimeInterval = 45) async throws -> Data {
        guard path != "graphql" else { throw CancellationError() }
        return try await request(path, host: host, arguments: format.arguments, timeout: timeout)
    }

    func get<T: Decodable>(_ path: String, host: String) async throws -> T {
        try await diagnose(Self.readLabel(path)) {
            try await decode(T.self, from: request(path, host: host))
        }
    }

    func list<T: Decodable>(_ path: String, host: String) async throws -> [T] {
        let endpoint = path + (path.contains("?") ? "&" : "?") + "per_page=100"
        return try await diagnose(Self.readLabel(path)) {
            let data = try await read(endpoint, host: host, format: .pages)
            let pages = try decode([[T]].self, from: data)
            guard !pages.isEmpty else { throw CodeHostError.decoding("Missing GitHub pages") }
            return pages.flatMap { $0 }
        }
    }

    private static func readLabel(_ endpoint: String) -> String {
        let path = endpoint.prefix { $0 != "?" }
        switch path {
        case "user": return "Account verification"
        case "notifications": return "Notifications"
        case "user/orgs": return "Organization listing"
        default: break
        }
        if path.hasPrefix("repositories/") { return "Repository metadata" }
        if path.hasSuffix("/check-runs") || path.hasSuffix("/status") { return "Commit checks and statuses" }
        return "Other GitHub REST read"
    }

    private func diagnose<Value>(_ label: String, read: @MainActor () async throws -> Value) async throws -> Value {
        let revision = service.accountRevision
        let diagnostics = service.githubRefreshDiagnostics
        let id = diagnostics.begin(label, revision: revision)
        var failure: (any Error)?
        defer { diagnostics.finish(id, revision: service.accountRevision, error: failure) }
        do { return try await read() }
        catch {
            if !Task.isCancelled { failure = error }
            throw error
        }
    }

    func pages<T: Decodable & Sendable>(reporting field: CountMismatch.Field? = nil,
                                       _ read: (String?) async throws -> Connection<T>) async throws -> [T] {
        var cursor: String?
        var visited = Set<String>()
        var items: [T] = []
        var count: Int?
        repeat {
            try Task.checkCancellation()
            let page = try await read(cursor)
            if let count, page.totalCount != count { throw ReadValidation.changedDuringPagination.error }
            count = page.totalCount
            items += page.nodes
            guard page.pageInfo.hasNextPage else { break }
            guard let next = page.pageInfo.endCursor, !next.isEmpty, visited.insert(next).inserted else {
                throw ReadValidation.invalidCursor.error
            }
            cursor = next
        } while true
        try CountMismatch.validate(count, received: items.count, pages: visited.count + 1, field: field, fallback: .incompleteResults)
        return items
    }

    func query<T: Decodable>(_ operation: String, host: String, fields: [String: String],
                             numbers: [String: Int] = [:], cursor: String? = nil,
                             diagnosticLabel: String? = nil) async throws -> T {
        guard operation.hasPrefix("query "), fields["query"] == nil, numbers["query"] == nil,
              fields["cursor"] == nil, numbers["cursor"] == nil else { throw CancellationError() }
        var args = ["-f", "query=\(operation)"]
        for (key, value) in fields.sorted(by: { $0.key < $1.key }) { args += ["-f", "\(key)=\(value)"] }
        for (key, value) in numbers.sorted(by: { $0.key < $1.key }) { args += ["-F", "\(key)=\(value)"] }
        if let cursor { args += ["-f", "cursor=\(cursor)"] }
        func read() async throws -> T {
            let data = try await request("graphql", host: host, arguments: args, timeout: 45)
            let response = try JSONDecoder().decode(GraphResponse<T>.self, from: data)
            return try graphData(response)
        }
        let name = operation.dropFirst("query ".count).prefix { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
        do {
            return try await diagnose(diagnosticLabel ?? "GraphQL \(name)", read: read)
        } catch is DecodingError {
            throw CodeHostError.decoding("Invalid GitHub response for \(GraphResponse<T>.self)")
        }
    }

    func graphValue<T: Decodable>(_ data: Data) throws -> T {
        let response = try decode(GraphResponse<T>.self, from: data)
        return try graphData(response)
    }

    private func graphData<T: Decodable>(_ response: GraphResponse<T>) throws -> T {
        guard response.errors?.isEmpty != false, let value = response.data else {
            throw ReadValidation.missingGraphQLData.error
        }
        return value
    }

    func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw CodeHostError.decoding("Invalid GitHub response for \(type)") }
    }

    /// Keep comment bodies out of the process list. Pass the JSON document directly,
    /// avoiding gh's typed-field conversions and @file expansion for user content.
    func write(_ path: String, host: String, method: String = "POST", body: [String: Any]? = nil,
               preflight: (@MainActor () async throws -> Void)? = nil,
               beforeWrite: @MainActor () throws -> Void = {},
               shouldProceed: @escaping Authorization) async throws -> Data {
        let revision = service.accountRevision
        guard shouldProceed() else { throw CancellationError() }
        _ = try await checkedUser(host: host)
        var args = ["--method", method]
        var temporary: URL?
        defer { if let temporary { try? FileManager.default.removeItem(at: temporary) } }
        if let body {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            temporary = folder
            let file = folder.appendingPathComponent("request.json")
            try JSONSerialization.data(withJSONObject: body).write(to: file, options: .atomic)
            args += ["--input", file.path]
        }
        try await preflight?()
        let current: Authorization = { self.service.accountRevision == revision && shouldProceed() }
        try Task.checkCancellation()
        guard current() else { throw CancellationError() }
        try beforeWrite()
        return try await request(path, host: host, arguments: args, timeout: Self.writeTimeout, authorize: current)
    }

    private func request(_ path: String, host: String, arguments: [String] = [], timeout: TimeInterval = 20,
                 authorize: Authorization? = nil) async throws -> Data {
        let output = try await requestOutput(path, host: host, arguments: arguments, timeout: timeout, authorize: authorize)
        guard output.exitCode == 0 else { throw Self.requestFailure(output) }
        return output.stdout
    }

    static func requestFailure(_ output: ProcessRunner.Output) -> CodeHostError {
        if output.exitCode == 4 || output.stderr.contains("gh auth login") || output.stderr.contains("Bad credentials") {
            return .notAuthenticated
        }
        return CodeHostError.classify(exitCode: output.exitCode, stderr: output.stderr)
    }

    func requestOutput(_ path: String, host: String, arguments: [String], timeout: TimeInterval = 20,
                       authorize: Authorization? = nil) async throws -> ProcessRunner.Output {
        try Task.checkCancellation()
        guard service.provider == .gitHub, let executable = service.executableURL else { throw CodeHostError.cliNotInstalled }
        guard CodeHost.gitHubHostname(host) == host, service.resolvedHost == host,
              !path.hasPrefix("-"), !path.hasPrefix("/"), !path.contains("://") else { throw CodeHostError.notAuthenticated }
        let revision = service.accountRevision
        let args = ["api", "--hostname", host, path] + arguments
        let output: ProcessRunner.Output
        do {
            if let authorize {
                output = try await service.runWriteCommand(executable, arguments: args, environment: Self.environment,
                    timeout: timeout, shouldProceed: authorize)
            } else {
                output = try await service.runCommand(executable, arguments: args, environment: Self.environment, timeout: timeout)
            }
        } catch is CancellationError { throw CancellationError() }
        catch { throw Self.failure(error) }
        guard !Task.isCancelled, service.accountRevision == revision, service.executableURL == executable,
              service.resolvedHost == host else { throw CancellationError() }
        return output
    }
}
