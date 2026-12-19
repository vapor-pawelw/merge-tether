import CryptoKit
import Foundation
import MergeTetherRemote

extension CodeHostService {
    func fetchMergeRequestApprovalProgress(projectID: Int, iid: Int, host: String) async throws -> MergeRequestApprovalProgress? {
        let counts = try await fetchMergeRequestApprovalCounts(projectID: projectID, iid: iid, host: host)
        return counts.progress(projectID: projectID, iid: iid)
    }

    func hasCurrentApproval(projectID: Int, iid: Int, host: String, userID: Int) async throws -> Bool {
        let approvals = try await fetchMergeRequestApprovalCounts(projectID: projectID, iid: iid, host: host)
        guard let approvers = approvals.approverIDs else { throw CodeHostError.decoding("Missing reviewer identities") }
        return approvers.contains(userID)
    }

    func fetchAuthenticatedUser(host: String, expectedUsername: String, expectedUserID: Int? = nil) async throws -> CodeHostUser {
        let revision = accountRevision
        let isDefaultAccount = resolvedHost == host && currentUsername == expectedUsername
        let user = try await readAuthenticatedUser(host: host)
        guard user.username == expectedUsername else { throw CodeHostError.notAuthenticated }
        guard expectedUserID == nil || user.id == expectedUserID else { throw CancellationError() }
        if isDefaultAccount, !confirmAuthenticatedAccount(user.account(on: host), revision: revision) {
            // A login switch during the read makes this evidence stale rather than unauthenticated.
            if accountRevision != revision || resolvedHost != host || currentUsername != expectedUsername || Task.isCancelled {
                throw CancellationError()
            }
            throw CodeHostError.notAuthenticated
        }
        return user
    }

    /// Refresh the login name before an inbox pass captures a new session.
    func refreshAuthenticatedAccount() async throws -> CodeHostUser {
        let session = evidenceAccountContext
        guard let account = session.account else { throw CodeHostError.notAuthenticated }
        let user = try await readAuthenticatedUser(host: account.host)
        guard !Task.isCancelled, session.binds(to: evidenceAccountContext, policy: .accountSession) else {
            throw CodeHostError.notAuthenticated
        }
        if user.username != account.username {
            currentUsername = user.username
        } else if let currentID = authenticatedUserID, currentID != user.id {
            resetAccountIdentity()
        }
        guard confirmAuthenticatedAccount(user.account(on: account.host), revision: accountRevision) else {
            throw CodeHostError.notAuthenticated
        }
        return user
    }

    func fetchOwnedMergeRequests(userID: Int, host: String) async throws -> [ChangeRequest] {
        async let authored = fetchAuthoredMergeRequests(host: host)
        async let assigned = fetchAssignmentCandidates(userID: userID, host: host)
        // Workflow checkpoints are pruned on absence, so publish only a complete ownership list.
        let (authoredRequests, delegated) = try await (authored, assigned)
        var created = authoredRequests.filter { $0.author.id == userID && owns($0, userID: userID) }
        // Either list can be the sole witness to a short-lived merge queue. A
        // duplicate can prevent a repeat submission, never confer ownership or
        // replace the authored row's labels, assignees or branch information.
        let queued = Set(delegated.lazy.filter {
            $0.author.id == userID && $0.hasQueuedMerge && $0.sha.map(Self.isFullGitSHA) == true
        }.map(MergeRequestDependencySummary.Context.init))
        if !queued.isEmpty {
            for index in created.indices where queued.contains(.init(created[index])) {
                created[index].mergeWhenPipelineSucceeds = true
            }
        }
        let createdIDs = Set(created.map(\.mergeRequestID))
        return created + delegated.filter { request in
            !createdIDs.contains(request.mergeRequestID)
                && request.assignees?.contains(where: { $0.id == userID }) == true && owns(request, userID: userID)
        }
    }

    func markMergeRequestReady(
        projectID: Int, iid: Int, headSHA: String, host: String,
        expectedUser: CodeHostUser, shouldProceed: @escaping @MainActor @Sendable () -> Bool
    ) async throws -> ChangeRequest {
        guard projectID > 0, iid > 0, Self.isFullGitSHA(headSHA) else {
            throw CodeHostError.decoding("Invalid merge request identity or source SHA")
        }
        guard let executable = executableURL else { throw CodeHostError.cliNotInstalled }
        let revision = accountRevision
        func checkSession() throws {
            guard EvidenceContext.sameAccountRevision(revision, accountRevision), executableURL == executable,
                  resolvedHost == host, currentUsername == expectedUser.username else {
                throw CodeHostError.notAuthenticated
            }
            try Task.checkCancellation()
            guard shouldProceed() else { throw CancellationError() }
        }
        try checkSession()
        let user = try await fetchAuthenticatedUser(host: host, expectedUsername: expectedUser.username)
        guard user == expectedUser else { throw CodeHostError.notAuthenticated }
        try checkSession()
        let current = try await fetchMergeRequest(projectID: projectID, iid: iid, host: host)
        try checkSession()
        guard owns(current, userID: expectedUser.id), current.state == .opened, EvidenceContext.sameHead(headSHA, current.sha),
              current.webURL.isChangeRequest(host: host, iid: iid), let draft = current.draft else {
            throw CancellationError()
        }
        if !draft { return current }

        let finalUser = try await fetchAuthenticatedUser(host: host, expectedUsername: expectedUser.username)
        guard finalUser == expectedUser else { throw CodeHostError.notAuthenticated }
        try checkSession()
        let readyRequest = if ownershipSettings?.treatAssignedMergeRequestsAsOwn != true, current.author.id == expectedUser.id { current }
            else { try await fetchMergeRequest(projectID: projectID, iid: iid, host: host) }
        guard readyRequest.isOpen, readyRequest.sha == headSHA, readyRequest.draft == true,
              readyRequest.webURL == current.webURL, owns(readyRequest, userID: expectedUser.id) else { throw CancellationError() }
        try await api.markReady(readyRequest, host: host) {
            self.owns(readyRequest, userID: expectedUser.id) && shouldProceed()
        }
        try checkSession()
        let updated = try await fetchMergeRequest(projectID: projectID, iid: iid, host: host)
        try checkSession()
        guard owns(updated, userID: expectedUser.id), updated.isOpen, EvidenceContext.sameHead(headSHA, updated.sha),
              updated.webURL == current.webURL, updated.draft == false else {
            throw CodeHostError.decoding("\(provider.name) did not confirm the request is ready")
        }
        return updated
    }

    func stackPosition(for work: AssistantAutomationRunner.MergeRequestWork) async -> String? {
        try? await fetchMergeRequestStackSnapshot(projectID: work.projectID, host: work.host).positions[work.iid]
    }

    func fetchDiscussionCode(_ anchor: MRDiscussionCodeAnchor, in projectID: Int,
                             for target: MRDiscussionTarget) async throws -> [MRDiscussionCodeAnchor.Line] {
        let revision = accountRevision
        guard projectID > 0, resolvedHost == target.host, currentUsername == target.username else {
            throw CodeHostError.notAuthenticated
        }
        let data = try await fetchReviewSourceFile(projectID: projectID, path: anchor.path, head: anchor.revision, host: target.host)
        try Task.checkCancellation()
        guard EvidenceContext.sameAccountRevision(revision, accountRevision) else { throw CodeHostError.notAuthenticated }
        return anchor.excerpt(from: data)
    }

    func mergeRequestDiscussionsAreResolved(projectID: Int, iid: Int, host: String) async throws -> Bool {
        let discussions = try await fetchMergeRequestDiscussions(projectID: projectID, iid: iid, host: host)
        return ReviewDiscussion.allConfirmedResolved(discussions)
    }

    func fetchOwnDraftNoteCount(projectID: Int, iid: Int, host: String, userID: Int) async throws -> Int {
        try await fetchOwnDraftNotes(projectID: projectID, iid: iid, host: host, userID: userID).count
    }

    /// Approves the merge request only if its head is still `headSHA`.
    @discardableResult
    func approveMergeRequest(projectID: Int, iid: Int, headSHA: String, host: String, userID: Int,
                             expected: ChangeRequest? = nil, discussions: [ReviewDiscussion]? = nil,
                             willSubmit: (() -> Void)? = nil,
                             shouldProceed: @escaping @MainActor @Sendable () -> Bool) async throws -> MergeRequestApprovalProgress? {
        try await submitMergeRequestApproval(projectID: projectID, iid: iid, host: host, userID: userID,
            change: .approve(head: headSHA, request: expected, discussions: discussions), willSubmit: willSubmit, shouldProceed: shouldProceed)
    }

    func removeMergeRequestApproval(from expected: ChangeRequest, host: String, userID: Int,
                                    willSubmit: @escaping () -> Void,
                                    shouldProceed: @escaping @MainActor @Sendable () -> Bool) async throws -> MergeRequestApprovalProgress? {
        try await submitMergeRequestApproval(projectID: expected.projectID, iid: expected.iid, host: host, userID: userID,
            change: .withdraw(expected), willSubmit: willSubmit, shouldProceed: shouldProceed)
    }

    func fetchMergeRequestDiscussions(
        projectID: Int, iid: Int, host: String, timeout: TimeInterval = 45, cacheResult: Bool = true
    ) async throws -> [ReviewDiscussion] {
        let revision = accountRevision, executable = executableURL, readAt = Date()
        let discussions = try await api.readDiscussions(projectID: projectID, iid: iid, host: host, timeout: timeout)
        if cacheResult, !Task.isCancelled, EvidenceContext.sameAccountRevision(revision, accountRevision), executable == executableURL, host == resolvedHost, currentUsername != nil {
            rememberDiscussions(discussions, projectID: projectID, iid: iid, readAt: readAt)
        }
        return discussions
    }

    /// Only a fresh, account-bound read can retire a selected follow-up without running an agent.
    func areFeedbackThreadsResolved(_ noteIDs: Set<Int>, request: ChangeRequest,
                                    target: MRAutomationScope.Target) async -> Bool {
        let revision = accountRevision
        guard !Task.isCancelled, !noteIDs.isEmpty, request.isOpen,
              request.projectID == target.projectID, request.iid == target.iid,
              request.webURL.isChangeRequest(host: target.host, iid: request.iid),
              resolvedHost == target.host, currentUsername == target.username,
              let discussions = try? await fetchMergeRequestDiscussions(projectID: request.projectID, iid: request.iid, host: target.host),
              ReviewDiscussion.allResolved(noteIDs, in: discussions),
              let user = try? await fetchAuthenticatedUser(host: target.host, expectedUsername: target.username),
              owns(request, userID: user.id), !Task.isCancelled, EvidenceContext.sameAccountRevision(revision, accountRevision),
              resolvedHost == target.host, currentUsername == target.username else { return false }
        return true
    }

    func fetchMergeRequestDependencies(projectID: Int, iid: Int, host: String) async throws -> [ChangeRequest] {
        try await fetchMergeRequestDependencySnapshot(projectID: projectID, iid: iid, host: host).requests
    }

    func fetchMergeDependencyReadiness(for request: ChangeRequest, host: String) async throws
        -> MergeRequestDependencySummary.MergeReadiness {
        async let stackRead = fetchMergeRequestStackSnapshot(projectID: request.projectID, host: host)
        async let dependencyRead = fetchMergeRequestDependencySnapshot(projectID: request.projectID, iid: request.iid, host: host)
        let (stack, dependencies) = try await (stackRead, dependencyRead)
        var targetBranchRequests: [ChangeRequest]?
        if request.targetBranch != stack.defaultBranch {
            guard let targetProject = request.targetProjectID, targetProject == request.projectID,
                  !request.targetBranch.isEmpty else { return .unavailable }
            targetBranchRequests = try await api.branchRequests(projectID: targetProject, branch: request.targetBranch, host: host)
        }
        return MergeRequestDependencySummary.mergeReadiness(request: request, stack: stack,
            dependencies: dependencies, targetBranchRequests: targetBranchRequests)
    }

    @discardableResult
    func mergeMergeRequest(
        projectID: Int,
        iid: Int,
        headSHA: String,
        host: String,
        expectedUser: CodeHostUser,
        expectedContext: MergeRequestDependencySummary.Context? = nil,
        expectedDiscussionFingerprint: String? = nil,
        expectedSemanticContextFingerprint: String? = nil,
        action: MergeSubmissionAction = .mergeNow,
        expectedPolicy: MergeActionPolicy? = nil,
        expectedTrainRecoveryNoteIDs: Set<Int>? = nil,
        expectedPromptDiscussionDigest: String? = nil,
        onRecoveryQueueObserved: @MainActor () -> Void = {},
        permitsRequest: @escaping @MainActor @Sendable (ChangeRequest) -> Bool = { _ in true },
        beforeWrite: @MainActor (Int?) throws -> Void = { _ in },
        shouldProceed: @escaping @MainActor @Sendable () -> Bool
    ) async throws -> MergeSubmissionState {
        guard Self.isFullGitSHA(headSHA), action != .enqueue || expectedPolicy?.action == .enqueue else {
            throw CodeHostError.decoding("\(provider.name) did not provide a verified merge action and source SHA")
        }
        guard let executable = executableURL else { throw CodeHostError.cliNotInstalled }
        let revision = accountRevision
        // Authenticate before the final source snapshot. An auth read must not
        // leave a same-head title/description edit unchecked before the merge.
        let user = try await fetchAuthenticatedUser(host: host, expectedUsername: expectedUser.username)
        guard user == expectedUser, executableURL == executable else { throw CodeHostError.notAuthenticated }
        let current = try await fetchMergeRequest(projectID: projectID, iid: iid, host: host)
        let context = MergeRequestDependencySummary.Context(current)
        guard current.projectID == projectID, current.iid == iid,
              owns(current, userID: expectedUser.id), EvidenceContext.sameHead(headSHA, current.sha),
              current.webURL.isChangeRequest(host: host, iid: iid),
              expectedContext == nil || expectedContext == context else { throw CancellationError() }
        let expectedEvidence = EvidenceContext(
            discussionContent: expectedDiscussionFingerprint.map(DiscussionContentDigest.init),
            semanticContext: expectedSemanticContextFingerprint.map(SemanticContextDigest.init)
        )
        func matchesSubmissionEvidence(_ live: ChangeRequest, discussions: [ReviewDiscussion]) -> Bool {
            // Reopening a thread preserves the review content digest but blocks a merge.
            guard ReviewDiscussion.allConfirmedResolved(discussions) else { return false }
            let observed = EvidenceContext(
                discussionContent: expectedEvidence.discussionContent == nil ? nil : ReviewVerdict.discussionContentDigest(discussions),
                semanticContext: expectedEvidence.semanticContext == nil ? nil : live.semanticContextDigest
            )
            return expectedEvidence.binds(to: observed, policy: .mergeSubmissionEvidence)
                && (expectedPromptDiscussionDigest == nil
                    || AutomaticActionPromptVerifier.digest(discussions) == expectedPromptDiscussionDigest)
        }
        func checkedObservation(_ outcome: MergeSubmissionState, live: ChangeRequest) throws -> MergeSubmissionState {
            guard executableURL == executable, EvidenceContext.sameAccountRevision(revision, accountRevision), resolvedHost == host,
                  currentUsername == expectedUser.username else { throw CodeHostError.notAuthenticated }
            let expectedText = EvidenceContext(semanticContext: expectedEvidence.semanticContext)
            guard MergeRequestDependencySummary.Context(live) == context, owns(live, userID: expectedUser.id),
                  expectedTrainRecoveryNoteIDs != nil || expectedEvidence.semanticContext == nil
                    || expectedText.binds(to: .init(semanticContext: live.semanticContextDigest), policy: .mergeSubmissionEvidence)
            else { throw CancellationError() }
            try Task.checkCancellation()
            return outcome
        }
        func rememberRecoveryQueue(_ outcome: MergeSubmissionState) {
            if expectedTrainRecoveryNoteIDs != nil, outcome.isDelegated, executableURL == executable,
               EvidenceContext.sameAccountRevision(revision, accountRevision), resolvedHost == host, currentUsername == expectedUser.username {
                onRecoveryQueueObserved()
            }
        }
        if expectedPolicy != nil {
            let observed = try await observedMergeSubmission(current, action: action, host: host, usesMergeTrain: expectedPolicy?.usesMergeTrain == true)
            if observed != .none {
                rememberRecoveryQueue(observed)
                // A user may enqueue during this preflight. Recheck the session
                // and context after the awaited train read before recording it.
                let live = try await fetchMergeRequest(projectID: projectID, iid: iid, host: host)
                return try checkedObservation(observed, live: live)
            }
            let policy = try await fetchMergeActionPolicy(projectID: projectID, host: host, request: current)
            guard policy == expectedPolicy, policy.action == action else { throw CancellationError() }
        }
        guard permitsRequest(current) else { throw CancellationError() }
        if expectedPolicy != nil {
            let approvals = try await fetchMergeRequestApprovalState(projectID: projectID, iid: iid, host: host)
            guard approvals.allRequiredRulesApproved else { throw CancellationError() }
        }
        guard current.isReadyForMergeSubmission(action) else { throw CancellationError() }
        guard try await fetchMergeDependencyReadiness(for: current, host: host) == .ready else { throw CancellationError() }
        let trainPreparation = expectedPolicy?.usesMergeTrain == true
            ? try await fetchMergeTrainPreparation(current, host: host) : nil
        if let conflict = trainPreparation?.conflict { throw conflict }
        var recoveredPipeline: ChangeRequest.Pipeline?
        if let expectedTrainRecoveryNoteIDs {
            let observed = try await observedMergeSubmission(current, action: action, host: host)
            if observed.isDelegated {
                rememberRecoveryQueue(observed)
                let live = try await fetchMergeRequest(projectID: projectID, iid: iid, host: host)
                return try checkedObservation(observed, live: live)
            }
            guard trainPreparation?.latestNoteID == expectedTrainRecoveryNoteIDs.max() else { throw CancellationError() }
            recoveredPipeline = try await verifyReplacementPipeline(for: current, host: host)
        }
        // Re-read after dependency I/O so same-head retargets cannot reuse the
        // checked graph. GitLab's merge SHA precondition protects only the source.
        async let finalRequest = fetchMergeRequest(projectID: projectID, iid: iid, host: host)
        var replacementContext: ChangeRequest?
        if let expectedTrainRecoveryNoteIDs {
            async let drafts = fetchOwnDraftNoteCount(projectID: projectID, iid: iid, host: host, userID: expectedUser.id)
            let live = try await finalRequest
            let observed = try await observedMergeSubmission(live, action: action, host: host)
            if observed != .none {
                rememberRecoveryQueue(observed)
                return try checkedObservation(observed, live: live)
            }
            let pending = try await drafts
            let threads = try await fetchMergeRequestDiscussions(projectID: projectID, iid: iid, host: host)
            guard let sourceProject = context.sourceProjectID else { throw CancellationError() }
            async let replacement = fetchMergeRequest(projectID: projectID, iid: iid, host: host)
            async let activeTrain = fetchActiveMergeTrainIIDs(projectID: projectID, host: host).contains(iid)
            async let source = fetchBranchHeadSHA(projectID: sourceProject, branch: context.source, host: host)
            let inTrain = try await activeTrain
            if inTrain { rememberRecoveryQueue(.inTrain) }
            let checked = try await replacement
            if inTrain { return try checkedObservation(.inTrain, live: checked) }
            if checked.hasQueuedMerge {
                rememberRecoveryQueue(.queued)
                return try checkedObservation(.queued, live: checked)
            }
            guard pending == 0,
                  try await EvidenceContext.sameHead(headSHA, source),
                  matchesSubmissionEvidence(checked, discussions: threads),
                  Set(threads.flatMap(\.notes).compactMap(\.id)) == expectedTrainRecoveryNoteIDs else { throw CancellationError() }
            replacementContext = checked
        } else if expectedDiscussionFingerprint != nil || expectedSemanticContextFingerprint != nil || expectedPromptDiscussionDigest != nil {
            async let discussions = fetchMergeRequestDiscussions(projectID: projectID, iid: iid, host: host)
            async let drafts = fetchOwnDraftNoteCount(projectID: projectID, iid: iid, host: host, userID: expectedUser.id)
            let (live, threads, pending) = try await (finalRequest, discussions, drafts)
            guard pending == 0, matchesSubmissionEvidence(live, discussions: threads) else {
                throw CancellationError()
            }
        }
        let final = if let replacementContext { replacementContext } else { try await finalRequest }
        guard MergeRequestDependencySummary.Context(final) == context, final.isReadyForMergeSubmission(action),
              owns(final, userID: expectedUser.id), permitsRequest(final) else { throw CancellationError() }
        // Outside merge trains, a successful pipeline changes the offered action to Merge now.
        if action == .enqueue, expectedPolicy?.usesMergeTrain == false, final.isReadyForMergeSubmission(.mergeNow) {
            throw CancellationError()
        }
        guard executableURL == executable, EvidenceContext.sameAccountRevision(revision, accountRevision), resolvedHost == host,
              currentUsername == expectedUser.username else { throw CodeHostError.notAuthenticated }
        try Task.checkCancellation()
        guard shouldProceed() else { throw CancellationError() }
        if let recoveredPipeline {
            guard let headPipeline = final.headPipeline, headPipeline.status == .success,
                  headPipeline.id == recoveredPipeline.id, headPipeline.projectID == recoveredPipeline.projectID,
                  EvidenceContext.sameHead(recoveredPipeline.sha, headPipeline.sha),
                  headPipeline.ref == nil || headPipeline.ref == recoveredPipeline.ref else { throw CancellationError() }
        }

        let permitsWrite: @MainActor @Sendable () -> Bool = {
            self.owns(final, userID: expectedUser.id) && permitsRequest(final) && shouldProceed()
        }
        return try await api.submitMerge(final, headSHA: headSHA, host: host, action: action,
            expectedPolicy: expectedPolicy, beforeWrite: { try beforeWrite(trainPreparation?.latestNoteID) },
            shouldProceed: permitsWrite)
    }

    nonisolated static func isFullGitSHA(_ sha: String) -> Bool {
        (sha.utf8.count == 40 || sha.utf8.count == 64) && sha.utf8.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }
    }
}
