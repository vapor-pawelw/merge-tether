import CryptoKit
import Foundation
import MergeTetherRemote

extension GitHubProvider {
    func boardGroups(host: String) async throws -> [String] {
        struct Organization: Decodable { let login: String }
        let memberships: [Organization] = try await list("user/orgs", host: host)
        return BoardRepositoryFilter.topLevelGroups(memberships.map(\.login))
    }

    var submitsReviewAsUnit: Bool { true }

    func authenticate(executable: URL) async -> CodeHostError? {
        let host = service.resolvedHost ?? CodeHost.defaultGitHubHost
        if service.resolvedHost == nil { service.resolvedHost = host }
        let epoch = service.accountRevision
        do {
            let user = try await self.user(host: host)
            guard epoch == service.accountRevision, !Task.isCancelled else { return nil }
            if let id = service.authenticatedUserID, user.id != id { service.resetAccountIdentity() }
            service.currentUsername = user.username
            service.authedHosts = [.init(host: host, username: user.username)]
            guard service.confirmAuthenticatedAccount(user.account(on: host), revision: service.accountRevision) else {
                return .notAuthenticated
            }
            service.authStatus = .authenticated
        } catch CodeHostError.notAuthenticated {
            guard epoch == service.accountRevision else { return nil }
            service.currentUsername = nil
            service.authedHosts = []
            service.authStatus = .notAuthenticated
        } catch {
            return Self.failure(error)
        }
        return nil
    }

    func publishSelection(_ entries: [ReviewDraft], projectID: Int, iid: Int, host: String,
                          head: String, shouldProceed: @escaping CodeHostAuthorization) async throws {
        try await publish(entries, project: projectID, iid: iid, host: host, expectedHead: head, shouldProceed: shouldProceed)
    }

    func workflowUser(host: String) async throws -> WorkflowUser {
        let user: User = try await get("user", host: host)
        return .init(id: user.id, username: user.login, name: user.name, avatarURL: user.avatar_url)
    }

    func repositorySize(projectID: Int, host: String) async throws -> Int64? {
        guard let size = try await repository(projectID, host, fresh: true).size,
              size > 0, size <= Int64.max / 1024 else { return nil }
        return Int64(size) * 1024
    }

    func fetchInbox(host: String?) async -> Result<CodeHostInbox, CodeHostError> {
        await notifications(host: host)
    }

    func markAsDone(id: Int, host: String?, event: Todo?,
        shouldProceed: @escaping CodeHostAuthorization) async -> Result<Void, CodeHostError> {
        await markRead(id: id, host: host, event: event, shouldProceed: shouldProceed)
    }

    func mergeRequestAuthor(projectID: Int, iid: Int, host: String) async throws -> Todo.Author {
        try await pull(projectID, iid, host).author
    }

    func readAuthenticatedUser(host: String) async throws -> CodeHostUser {
        try await user(host: host)
    }

    func fetchAuthoredMergeRequests(host: String) async throws -> [ChangeRequest] {
        try await search(.authored, host: host)
    }

    func fetchAssignedMergeRequests(userID: Int, host: String) async throws -> [ChangeRequest] {
        guard userID > 0, service.ownershipSettings?.treatAssignedMergeRequestsAsOwn == true else { return [] }
        return try await search(.assigned, host: host).filter { $0.assignees?.contains { $0.id == userID } == true }
    }

    func fetchReviewAssignedMergeRequests(userID: Int, host: String) async throws -> [ChangeRequest] {
        guard userID == service.authenticatedUserID else { throw CodeHostError.notAuthenticated }
        return try await search(.reviewing, host: host)
    }

    func fetchMergeRequest(projectID: Int, iid: Int, host: String) async throws -> ChangeRequest {
        try await pull(projectID, iid, host)
    }

    func fetchMergeRequestStackSnapshot(projectID: Int, host: String) async throws -> MergeRequestStackSnapshot {
        async let open = repositoryPulls(projectID, host: host)
        guard let branch = try await fetchProjectDefaultBranch(projectID: projectID, host: host), !branch.isEmpty else {
            throw CodeHostError.decoding("Missing GitHub default branch")
        }
        return try await .init(requests: open, defaultBranch: branch)
    }

    func branchRequests(projectID: Int, branch: String, host: String) async throws -> [ChangeRequest] {
        try await repositoryPulls(projectID, host: host, source: branch)
    }

    func fetchMergeRequestDependencySnapshot(projectID: Int, iid: Int,
        host: String) async throws -> ChangeDependencySnapshot {
        // GitHub enforces repository rules and branch stacks, without a separate
        // blocking-MR API. The common stack gate still reads all open PRs.
        .init(requests: [], hasHiddenDependency: false)
    }

    func fetchProjectDefaultBranch(projectID: Int, host: String) async throws -> String? {
        try await repository(projectID, host, fresh: true).default_branch
    }

    func resolveAutomationProject(path: String, host: String) async throws -> Int {
        try await resolve(path: path, host: host)
    }

    func fetchCurrentDiffVersionDate(for request: ChangeRequest, host: String) async throws -> Date? {
        let live = try await pull(request.projectID, request.iid, host)
        guard live.sha == request.sha, live.evidenceTarget == request.evidenceTarget else { throw CancellationError() }
        return MergeRequestReviewHistory.date(live.github?.committedAt)
    }

    func readDiscussions(projectID: Int, iid: Int, host: String,
        timeout: TimeInterval) async throws -> [ReviewDiscussion] {
        try await discussions(projectID, iid, host)
    }

    func resolveAcceptedDiscussion(projectID: Int, iid: Int, discussionID: String, host: String,
        shouldProceed: @escaping CodeHostAuthorization) async throws -> ReviewDiscussion {
        try await resolveThread(discussionID, projectID: projectID, iid: iid, host: host, shouldProceed: shouldProceed)
    }

    func fetchOwnDraftNotes(projectID: Int, iid: Int, host: String, userID: Int) async throws -> [ReviewDraft] {
        try await drafts(projectID, iid, host, userID)
    }

    func createDraftReply(projectID: Int, iid: Int, host: String, userID: Int, discussionID: String, body: String,
        shouldProceed: @escaping CodeHostAuthorization) async throws -> ReviewDraft {
        try await createDraft(.init(body: body, path: nil, line: nil, discussionID: discussionID),
            projectID: projectID, iid: iid, host: host, user: userID, expectedHead: nil, shouldProceed: shouldProceed)
    }

    func publishDraftNote(projectID: Int, iid: Int, draftID: Int, host: String, expected: ReviewDraft?, head: String?,
        shouldProceed: @escaping CodeHostAuthorization) async throws {
        guard let expected, let head, draftID == expected.id else { throw CancellationError() }
        try await publish([expected], project: projectID, iid: iid, host: host, expectedHead: head, shouldProceed: shouldProceed)
    }

    func deleteDraftNote(projectID: Int, iid: Int, draftID: Int, host: String, expected: ReviewDraft?,
        shouldProceed: @escaping CodeHostAuthorization) async throws {
        guard let expected, draftID == expected.id else { throw CancellationError() }
        try await editDraft(expected, body: nil, project: projectID, iid: iid, host: host, shouldProceed: shouldProceed)
    }

    func updateDraftNote(_ draft: ReviewDraft, body: String, projectID: Int, iid: Int, host: String,
        shouldProceed: @escaping CodeHostAuthorization) async throws -> ReviewDraft {
        guard DraftRegenerationGeneratedDraft.isValidBody(body) else { throw CancellationError() }
        try await editDraft(draft, body: body, project: projectID, iid: iid, host: host, shouldProceed: shouldProceed)
        return draft.replacingBody(body)
    }

    func fetchPendingDraftRead(projectID: Int, iid: Int, host: String, userID: Int) async -> PendingDraftRead {
        async let request = try? pull(projectID, iid, host)
        let revision = service.accountRevision
        do {
            let store = try draftStore(projectID, iid, host)
            guard userID == store.key.userID, !draftLocked(store) else { throw CancellationError() }
            if try store.load().transaction != nil { try await recover(store) }
            let live = try await conversation(projectID, iid, host)
            let snapshot = await request
            let state = try store.load()
            guard !draftLocked(store), state.transaction == nil, service.accountRevision == revision,
                  let snapshot, snapshot.github?.nodeID == live.pullID, snapshot.sha == live.head,
                  snapshot.diffRefs?.baseSHA == live.base, snapshot.targetBranch == live.target else { throw CancellationError() }
            let threads = try live.discussions(generalReplies: state.generalReplies)
            let notes = try live.pending(state).entries.map { $0.draft(userID: userID, head: live.head, base: live.base) }
            return .init(drafts: notes, request: snapshot, discussions: threads)
        } catch {
            // An incomplete read must never look like an empty draft list.
            let snapshot = await request
            return .init(drafts: nil, request: revision == service.accountRevision ? snapshot : nil, discussions: nil)
        }
    }

    func reviewDiffRefs(projectID: Int, iid: Int, host: String) async throws -> ReviewDiffRefs {
        let live = try await pull(projectID, iid, host)
        guard let base = live.diffRefs?.baseSHA, let head = live.sha else { throw CancellationError() }
        return .init(base: base, start: base, head: head)
    }

    func createReviewDraft(_ draft: ReadOnlyReviewResult.Draft, position: ReviewDiff?, refs: ReviewDiffRefs?,
        target: ChangeRequest, userID: Int, host: String, temporaryDirectory: URL,
        shouldProceed: @escaping CodeHostAuthorization) async throws -> ReviewDraft {
        guard draft.isValid else { throw CancellationError() }
        if let line = draft.line {
            guard position?.newPath == draft.path, position?.containsNewLine(line) == true, refs?.head == target.sha,
                  refs?.base == target.diffRefs?.baseSHA else { throw CancellationError() }
        }
        return try await createDraft(draft, projectID: target.projectID, iid: target.iid, host: host,
            user: userID, expectedHead: target.sha, shouldProceed: shouldProceed)
    }
}
