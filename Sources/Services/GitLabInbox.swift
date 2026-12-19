import Foundation

/// Group and account to-dos have no repository to show on the board. Retain
/// their pending IDs for receipt pruning without inventing a project.
private enum GitLabInboxEntry: Decodable {
    case project(Todo)
    case projectless(Int)

    private enum Keys: String, CodingKey { case id, project, group, target, targetType = "target_type" }
    private struct Group: Decodable { let id: Int }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        let hasProject = try fields.contains(.project) && !fields.decodeNil(forKey: .project)
        if !hasProject {
            let type = try fields.decode(TargetType.self, forKey: .targetType)
            let group = try fields.decodeIfPresent(Group.self, forKey: .group)
            if type != .mergeRequest, type != .commit, (group?.id ?? 0) > 0 || type == .unknown("Key") {
                self = .projectless(try fields.decode(Int.self, forKey: .id))
                return
            }
        }
        let todo = try Todo(from: decoder)
        if case .commit = todo.target.id, todo.targetType != .commit {
            throw DecodingError.dataCorruptedError(forKey: .target, in: fields,
                debugDescription: "Only a commit to-do may have a SHA target ID")
        }
        self = .project(todo)
    }
}

extension CodeHostService {
    nonisolated static func decodeTodos(_ data: Data) throws -> [Todo] {
        try decodeTodos(data, filter: .all).todos
    }

    nonisolated static func decodeTodos(_ data: Data, filter: BoardRepositoryFilter) throws -> CodeHostInbox {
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
        let entries = try GlabPaginatedJSON.decode(GitLabInboxEntry.self, from: data, decoder: decoder)
        var todos: [Todo] = []
        var excludedIDs: Set<Int> = []
        for entry in entries {
            switch entry {
            case .project(let todo) where filter.includes(path: todo.project.pathWithNamespace):
                todos.append(todo)
            case .project(let todo):
                excludedIDs.insert(todo.id)
            case .projectless(let id):
                excludedIDs.insert(id)
            }
        }
        return .init(todos: todos, excludedIDs: excludedIDs)
    }
}

extension GitLabProvider {
    func fetchInbox(host: String? = nil) async -> Result<CodeHostInbox, GlabError> {
        let filter = service.boardFilter
        guard !filter.isEmpty else { return .success(.empty) }
        let revision = service.accountRevision
        guard let glabPath = service.executableURL else { return .failure(.cliNotInstalled) }
        let output: ProcessRunner.Output
        do {
            output = try await service.runCommand(
                glabPath,
                arguments: ["api", "--paginate", "/todos?per_page=100&state=pending"] + Self.hostArguments(host),
                environment: CodeHostService.shellEnvironment,
                timeout: 45
            )
        } catch ProcessRunner.RunError.timedOut {
            return .failure(.timedOut)
        } catch {
            return .failure(.unknown(String(describing: error)))
        }

        guard revision == service.accountRevision, !Task.isCancelled else { return .failure(.notAuthenticated) }
        guard output.exitCode == 0 else {
            return .failure(GlabError.classify(exitCode: output.exitCode, stderr: output.stderr))
        }
        do {
            return .success(try CodeHostService.decodeTodos(output.stdout, filter: filter))
        } catch {
            let snippet = String(data: output.stdout.prefix(200), encoding: .utf8) ?? ""
            Log.glab.error("Decode failed: \(error.localizedDescription, privacy: .private) — \(snippet, privacy: .private)")
            return .failure(.decoding(error.localizedDescription))
        }
    }

    func markAsDone(id: Int, host: String? = nil, event: Todo?, shouldProceed: @escaping @MainActor @Sendable () -> Bool) async -> Result<Void, GlabError> {
        guard let glabPath = service.executableURL else { return .failure(.cliNotInstalled) }
        let output: ProcessRunner.Output
        do {
            output = try await service.runWriteCommand(
                glabPath,
                arguments: ["api", "--method", "POST", "/todos/\(id)/mark_as_done"] + Self.hostArguments(host),
                environment: CodeHostService.shellEnvironment,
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
        guard let glabPath = service.executableURL else { throw GlabError.cliNotInstalled }
        let output = try await service.runCommand(
            glabPath,
            arguments: ["api", "/projects/\(projectID)/merge_requests/\(iid)", "--hostname", host],
            environment: CodeHostService.shellEnvironment,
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

}

extension GitLabProvider {
    var submitsReviewAsUnit: Bool { false }

    var draftRecoveryDirectory: URL? { nil }
    func recoverPendingDrafts() async throws {}

    func publishSelection(_ entries: [GitLabDraftNote], projectID: Int, iid: Int, host: String,
                          head: String, shouldProceed: @escaping CodeHostAuthorization) async throws {
        // GitLab publication must stay at the individual, just-checked ID boundary.
        guard entries.count == 1, let draft = entries.first, let id = draft.id else { throw CancellationError() }
        try await publishDraftNote(projectID: projectID, iid: iid, draftID: id, host: host, expected: draft,
                                   head: head, shouldProceed: shouldProceed)
    }

    func rawDiff(projectID: Int, iid: Int, host: String) async throws -> Data {
        try await mergeRequestAPI("/projects/\(projectID)/merge_requests/\(iid)/raw_diffs", host: host, decode: { $0 })
    }

    func diffExcerpt(projectID: Int, iid: Int, host: String) async throws -> [ChangeFileExcerpt] {
        try await mergeRequestAPI("/projects/\(projectID)/merge_requests/\(iid)/diffs?per_page=10", host: host)
    }

    func workItem(projectID: Int, number: Int, host: String) async throws -> ReviewWorkItem {
        try await mergeRequestAPI("/projects/\(projectID)/issues/\(number)", host: host)
    }

    func workflowUser(host: String) async throws -> GitLabWorkflowUser {
        try await mergeRequestAPI("/user", host: host)
    }

    func approvalRules(projectID: Int, iid: Int, host: String) async throws -> RemoteApprovalRuleState {
        try await mergeRequestAPI("/projects/\(projectID)/merge_requests/\(iid)/approval_state", host: host)
    }

    func repositorySize(projectID: Int, host: String) async throws -> Int64? {
        struct Project: Decodable {
            struct Statistics: Decodable { let repository_size: Int64? }
            let id: Int
            let statistics: Statistics?
        }
        let project: Project = try await mergeRequestAPI("/projects/\(projectID)?statistics=true", host: host, timeout: 5)
        return project.id == projectID ? project.statistics?.repository_size : nil
    }

    func activity(for target: MRDiscussionTarget, timeout: TimeInterval) async -> [MRGitLabActivity.Resource: [MRGitLabActivity]] {
        await MRGitLabActivityStore.gitLabResources(for: target, glab: self, timeout: timeout)
    }

    func pushActor(projectID: Int, branch: String, previous: String, current: String, startedAt: Date,
                   observedAt: Date, host: String) async -> Int? {
        await AssistantWorkerAudit.gitLabPushActor(projectID: projectID, branch: branch, previous: previous,
            current: current, startedAt: startedAt, observedAt: observedAt, host: host, glab: self)
    }
}
