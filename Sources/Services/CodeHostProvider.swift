import Foundation
import MergeTetherRemote

typealias CodeHostAuthorization = @MainActor @Sendable () -> Bool
typealias ReviewDiffRefs = CodeHostService.ReviewDiffRefs
typealias MergeTrainPreparationObservation = CodeHostService.MergeTrainPreparationObservation

/// Pass the actual preflight evidence all the way to the native write. An API
/// that needs further round trips must not silently adopt a later review target.
enum ReviewApprovalChange: Sendable {
    case approve(head: String, request: ChangeRequest?, discussions: [ReviewDiscussion]?)
    case withdraw(ChangeRequest)

    var headToApprove: String? {
        guard case let .approve(head, _, _) = self else { return nil }
        return head
    }
}

struct ReviewWorkItem: Codable, Sendable {
    let title: String
    let description: String?
    let state: String?
}

/// A hidden event is still pending. Keep its ID for receipt pruning without
/// retaining the contents of notifications outside the board selection.
struct CodeHostInbox: Sendable {
    let todos: [Todo]
    let excludedIDs: Set<Int>
    static let empty = Self(todos: [], excludedIDs: [])
}

/// One account on one host. The service owns session lifetime and policy checks.
/// Adapters own the wire format, pagination, native write semantics and confirmation.
@MainActor
protocol CodeHostProvider: Sendable {
    func authenticate(executable: URL) async -> CodeHostError?
    func boardGroups(host: String) async throws -> [String]
    var draftRecoveryDirectory: URL? { get }
    func recoverPendingDrafts() async throws
    func createReplacementPipeline(_ attempt: PipelineRefreshAttempt, host: String,
        shouldProceed: @escaping CodeHostAuthorization) async throws -> Int
    func diffExcerpt(projectID: Int, iid: Int, host: String) async throws -> [ChangeFileExcerpt]
    func rawDiff(projectID: Int, iid: Int, host: String) async throws -> Data
    func workItem(projectID: Int, number: Int, host: String) async throws -> ReviewWorkItem
    func workflowUser(host: String) async throws -> WorkflowUser
    func approvalRules(projectID: Int, iid: Int, host: String) async throws -> RemoteApprovalRuleState
    func repositorySize(projectID: Int, host: String) async throws -> Int64?
    func activity(for target: MRDiscussionTarget, timeout: TimeInterval) async -> [ChangeActivity.Resource: [ChangeActivity]]
    func pushActor(projectID: Int, branch: String, previous: String, current: String, startedAt: Date,
                   observedAt: Date, host: String) async -> Int?
    func publishSelection(_ entries: [ReviewDraft], projectID: Int, iid: Int, host: String,
                          head: String, shouldProceed: @escaping CodeHostAuthorization) async throws
    var submitsReviewAsUnit: Bool { get }
    func fetchInbox(host: String?) async -> Result<CodeHostInbox, CodeHostError>
    func markAsDone(id: Int, host: String?, event: Todo?,
        shouldProceed: @escaping CodeHostAuthorization) async -> Result<Void, CodeHostError>
    func mergeRequestAuthor(projectID: Int, iid: Int, host: String) async throws -> Todo.Author
    func fetchMergeRequestApprovalCounts(projectID: Int, iid: Int, host: String,
        timeout: TimeInterval) async throws -> ReviewApprovalCounts
    func readAuthenticatedUser(host: String) async throws -> CodeHostUser
    func fetchAuthoredMergeRequests(host: String) async throws -> [ChangeRequest]
    func fetchAssignedMergeRequests(userID: Int, host: String) async throws -> [ChangeRequest]
    func markReady(_ current: ChangeRequest, host: String, shouldProceed: @escaping CodeHostAuthorization) async throws
    func fetchMergeRequestStackSnapshot(projectID: Int, host: String) async throws -> MergeRequestStackSnapshot
    func fetchMergeRequest(projectID: Int, iid: Int, host: String) async throws -> ChangeRequest
    func fetchCurrentDiffVersionDate(for request: ChangeRequest, host: String) async throws -> Date?
    func fetchReviewHead(projectID: Int, iid: Int, approvedAt: Date, host: String) async throws -> String?
    func fetchApprovedReviewDiff(projectID: Int, iid: Int, approvedAt: Date, head: String, host: String) async throws -> Data
    func fetchClosingIssues(projectID: Int, iid: Int, host: String) async throws -> [RemoteMRIssue]
    func fetchReviewSourceFile(projectID: Int, path: String, head: String, host: String) async throws -> Data
    func fetchIssueCandidates(for request: ChangeRequest, host: String) async throws -> [MRIssueCandidate]
    func resolveIssueLinks(_ issues: [RemoteMRIssue], for request: ChangeRequest, host: String) async -> [RemoteMRIssue]
    func fetchIssueReferencedMergeRequests(for request: ChangeRequest,
        host: String) async throws -> [ChangeRequest]
    func fetchFileSHA256(projectID: Int, path: String, ref: String, host: String) async throws -> String
    func fetchMergeRequestApprovalState(projectID: Int, iid: Int,
        host: String) async throws -> ReviewApprovalState
    func projectRequiresResolvedDiscussions(projectID: Int, host: String) async throws -> Bool
    func fetchOwnDraftNotes(projectID: Int, iid: Int, host: String, userID: Int) async throws -> [ReviewDraft]
    func createDraftReply(projectID: Int, iid: Int, host: String, userID: Int, discussionID: String, body: String,
        shouldProceed: @escaping CodeHostAuthorization) async throws -> ReviewDraft
    func publishDraftNote(projectID: Int, iid: Int, draftID: Int, host: String, expected: ReviewDraft?, head: String?,
        shouldProceed: @escaping CodeHostAuthorization) async throws
    func deleteDraftNote(projectID: Int, iid: Int, draftID: Int, host: String, expected: ReviewDraft?,
        shouldProceed: @escaping CodeHostAuthorization) async throws
    func updateDraftNote(_ draft: ReviewDraft, body: String, projectID: Int, iid: Int, host: String,
        shouldProceed: @escaping CodeHostAuthorization) async throws -> ReviewDraft
    func feedbackAccountKind(userID: Int, host: String) async throws -> AuthorFeedbackPolicy.AccountKind
    func isNativeReviewAssistant(userID: Int, host: String) async throws -> Bool
    func submitMergeRequestApproval(projectID: Int, iid: Int, host: String, userID: Int, change: ReviewApprovalChange,
        willSubmit: (() -> Void)?,
        shouldProceed: @escaping CodeHostAuthorization) async throws -> MergeRequestApprovalProgress?
    func readDiscussions(projectID: Int, iid: Int, host: String,
        timeout: TimeInterval) async throws -> [ReviewDiscussion]
    func fetchReviewAssignedMergeRequests(userID: Int, host: String) async throws -> [ChangeRequest]
    func fetchMergeRequestReviewers(projectID: Int, iid: Int, host: String) async throws -> [ChangeReviewer]
    func activeHumanReviewerUsername(userID: Int, host: String) async throws -> String?
    func requestReReview(of request: ChangeRequest, userID: Int, host: String,
        shouldProceed: @escaping CodeHostAuthorization) async throws
    func fetchPipelineFailedJobs(projectID: Int, pipelineID: Int, host: String) async throws -> [PipelineJob]
    func fetchActiveMergeTrainIIDs(projectID: Int, host: String) async throws -> Set<Int>
    func branchRequests(projectID: Int, branch: String, host: String) async throws -> [ChangeRequest]
    func fetchMergeRequestDependencySnapshot(projectID: Int, iid: Int,
        host: String) async throws -> ChangeDependencySnapshot
    func fetchProjectDefaultBranch(projectID: Int, host: String) async throws -> String?
    func resolveAutomationProject(path: String, host: String) async throws -> Int
    func fetchBranchHeadSHA(projectID: Int, branch: String, host: String) async throws -> String
    /// Persist the replay guard once, after the provider's final reads and before dispatch.
    func submitMerge(_ current: ChangeRequest, headSHA: String, host: String, action: MergeSubmissionAction,
        expectedPolicy: MergeActionPolicy?, beforeWrite: @MainActor () throws -> Void,
        shouldProceed permitsWrite: @escaping CodeHostAuthorization) async throws -> MergeSubmissionState
    func hasOwnThumbsUp(projectID: Int, iid: Int, noteID: Int, host: String, userID: Int) async throws -> Bool
    func addOwnThumbsUp(projectID: Int, iid: Int, noteID: Int, host: String, userID: Int,
        shouldProceed: @escaping CodeHostAuthorization) async throws
    func resolvePublicationUser(username: String, host: String) async throws -> PublicationIdentity
    func fetchPendingDraftRead(projectID: Int, iid: Int, host: String, userID: Int) async -> PendingDraftRead
    func reviewDiffRefs(projectID: Int, iid: Int, host: String) async throws -> ReviewDiffRefs
    func reviewDiffs(projectID: Int, iid: Int, host: String) async throws -> [ReviewDiff]
    func createReviewDraft(_ draft: ReadOnlyReviewResult.Draft, position: ReviewDiff?, refs: ReviewDiffRefs?,
        target: ChangeRequest, userID: Int, host: String, temporaryDirectory: URL,
        shouldProceed: @escaping CodeHostAuthorization) async throws -> ReviewDraft
    func fetchMergeTrainPreparation(_ request: ChangeRequest,
        host: String) async throws -> MergeTrainPreparationObservation
    func verifyFailedTrainPipeline(_ receipt: MergeSubmissionReceipt, replacement: ChangeRequest, activeQueue: Bool,
        host: String) async throws -> Set<Int>?
    func verifyReplacementPipeline(for request: ChangeRequest, host: String) async throws -> ChangeRequest.Pipeline
    func fetchMergeActionPolicy(projectID: Int, host: String,
        request: ChangeRequest?) async throws -> MergeActionPolicy
    func observedMergeSubmission(_ request: ChangeRequest, action: MergeSubmissionAction, host: String,
        usesMergeTrain: Bool) async throws -> MergeSubmissionState
    func verifiedPipeline(for request: ChangeRequest, host: String, expectedStatus: PipelineStatus,
        expectedUser: CodeHostUser?) async throws -> ChangeRequest.Pipeline
    func fetchMergeRequestApproverIDs(projectID: Int, iid: Int, host: String) async throws -> Set<Int>
    func resolveAcceptedDiscussion(projectID: Int, iid: Int, discussionID: String, host: String,
        shouldProceed: @escaping CodeHostAuthorization) async throws -> ReviewDiscussion
    func searchProjectReviewers(projectID: Int, query: String, host: String) async throws -> [ReviewerCandidate]
    func applyReviewers(_ pending: [ReviewerChange], adding: Bool, to live: ChangeRequest, host: String,
        shouldProceed: @escaping CodeHostAuthorization) async throws
    func validateReviewer(_ change: ReviewerChange, host: String) async throws
    func retryVerifiedInfrastructureJob(_ jobID: Int, pipelineID: Int, projectID: Int, host: String,
        beforeRetry: @MainActor () async throws -> Void, shouldProceed: @escaping CodeHostAuthorization) async throws
}

extension CodeHostService {
    func boardGroups(for account: BoardSourceAccount) async throws -> [String] {
        guard account == boardAccount else { throw CodeHostError.notAuthenticated }
        let revision = accountRevision
        do {
            return try await verifiedBoardGroups(for: account, revision: revision)
        } catch is CancellationError where !Task.isCancelled && account == boardAccount && accountRevision != revision {
            // Applying "Everything" or "My repositories" while the list loads
            // invalidates old reads. Fetch once more for the same verified login.
            return try await verifiedBoardGroups(for: account, revision: accountRevision)
        }
    }

    private func verifiedBoardGroups(for account: BoardSourceAccount, revision: UInt64) async throws -> [String] {
        let groups = try await api.boardGroups(host: account.host)
        guard revision == accountRevision, account == boardAccount, !Task.isCancelled else { throw CancellationError() }
        _ = try await fetchAuthenticatedUser(host: account.host, expectedUsername: account.username,
                                             expectedUserID: account.userID)
        guard revision == accountRevision, account == boardAccount, !Task.isCancelled else { throw CancellationError() }
        return groups
    }

    func publicationBatches(_ selection: [ReviewDraft]) -> [[ReviewDraft]] {
        guard !selection.isEmpty else { return [] }
        return api.submitsReviewAsUnit ? [selection] : selection.map { [$0] }
    }

    func fetchTodos(host: String? = nil) async -> Result<[Todo], CodeHostError> {
        await api.fetchInbox(host: host).map(\.todos)
    }

    func markAsDone(id: Int, host: String? = nil, event: Todo? = nil,
        shouldProceed: @escaping CodeHostAuthorization) async -> Result<Void, CodeHostError> {
        await api.markAsDone(id: id, host: host, event: event, shouldProceed: shouldProceed)
    }

    func mergeRequestAuthor(projectID: Int, iid: Int, host: String) async throws -> Todo.Author {
        try await api.mergeRequestAuthor(projectID: projectID, iid: iid, host: host)
    }

    func fetchMergeRequestApprovalCounts(projectID: Int, iid: Int, host: String,
        timeout: TimeInterval = 15) async throws -> ReviewApprovalCounts {
        try await api.fetchMergeRequestApprovalCounts(projectID: projectID, iid: iid, host: host, timeout: timeout)
    }

    func readAuthenticatedUser(host: String) async throws -> CodeHostUser {
        try await api.readAuthenticatedUser(host: host)
    }

    func fetchAuthoredMergeRequests(host: String) async throws -> [ChangeRequest] {
        try await api.fetchAuthoredMergeRequests(host: host)
    }

    func fetchAssignedMergeRequests(userID: Int, host: String) async throws -> [ChangeRequest] {
        try await api.fetchAssignedMergeRequests(userID: userID, host: host)
    }

    func fetchMergeRequestStackSnapshot(projectID: Int, host: String) async throws -> MergeRequestStackSnapshot {
        try await api.fetchMergeRequestStackSnapshot(projectID: projectID, host: host)
    }

    func fetchMergeRequest(projectID: Int, iid: Int, host: String) async throws -> ChangeRequest {
        guard !boardFilter.isEmpty else { throw CancellationError() }
        let revision = accountRevision
        let request = try await api.fetchMergeRequest(projectID: projectID, iid: iid, host: host)
        guard !usesBoardSources || (revision == accountRevision && boardFilter.includes(request.webURL)) else {
            throw CancellationError()
        }
        return request
    }

    func fetchCurrentDiffVersionDate(for request: ChangeRequest, host: String) async throws -> Date? {
        try await api.fetchCurrentDiffVersionDate(for: request, host: host)
    }

    func fetchReviewHead(projectID: Int, iid: Int, approvedAt: Date, host: String) async throws -> String? {
        try await api.fetchReviewHead(projectID: projectID, iid: iid, approvedAt: approvedAt, host: host)
    }

    func fetchApprovedReviewDiff(projectID: Int, iid: Int, approvedAt: Date, head: String, host: String) async throws -> Data {
        try await api.fetchApprovedReviewDiff(projectID: projectID, iid: iid, approvedAt: approvedAt, head: head, host: host)
    }

    func fetchClosingIssues(projectID: Int, iid: Int, host: String) async throws -> [RemoteMRIssue] {
        try await api.fetchClosingIssues(projectID: projectID, iid: iid, host: host)
    }

    func fetchReviewSourceFile(projectID: Int, path: String, head: String, host: String) async throws -> Data {
        try await api.fetchReviewSourceFile(projectID: projectID, path: path, head: head, host: host)
    }

    func fetchIssueCandidates(for request: ChangeRequest, host: String) async throws -> [MRIssueCandidate] {
        try await api.fetchIssueCandidates(for: request, host: host)
    }

    func resolveIssueLinks(_ issues: [RemoteMRIssue], for request: ChangeRequest, host: String) async -> [RemoteMRIssue] {
        await api.resolveIssueLinks(issues, for: request, host: host)
    }

    func fetchIssueReferencedMergeRequests(for request: ChangeRequest,
        host: String) async throws -> [ChangeRequest] {
        try await api.fetchIssueReferencedMergeRequests(for: request, host: host)
    }

    func fetchFileSHA256(projectID: Int, path: String, ref: String, host: String) async throws -> String {
        try await api.fetchFileSHA256(projectID: projectID, path: path, ref: ref, host: host)
    }

    func fetchMergeRequestApprovalState(projectID: Int, iid: Int,
        host: String) async throws -> ReviewApprovalState {
        try await api.fetchMergeRequestApprovalState(projectID: projectID, iid: iid, host: host)
    }

    func projectRequiresResolvedDiscussions(projectID: Int, host: String) async throws -> Bool {
        try await api.projectRequiresResolvedDiscussions(projectID: projectID, host: host)
    }

    func fetchOwnDraftNotes(projectID: Int, iid: Int, host: String, userID: Int) async throws -> [ReviewDraft] {
        try await api.fetchOwnDraftNotes(projectID: projectID, iid: iid, host: host, userID: userID)
    }

    func createDraftReply(projectID: Int, iid: Int, host: String, userID: Int, discussionID: String, body: String,
        shouldProceed: @escaping CodeHostAuthorization) async throws -> ReviewDraft {
        try await api.createDraftReply(projectID: projectID, iid: iid, host: host, userID: userID,
            discussionID: discussionID, body: body, shouldProceed: shouldProceed)
    }

    func publishDraftNote(projectID: Int, iid: Int, draftID: Int, host: String, expected: ReviewDraft? = nil,
        head: String? = nil, shouldProceed: @escaping CodeHostAuthorization) async throws {
        try await api.publishDraftNote(projectID: projectID, iid: iid, draftID: draftID, host: host, expected: expected,
            head: head, shouldProceed: shouldProceed)
    }

    func deleteDraftNote(projectID: Int, iid: Int, draftID: Int, host: String, expected: ReviewDraft? = nil,
        shouldProceed: @escaping CodeHostAuthorization) async throws {
        try await api.deleteDraftNote(projectID: projectID, iid: iid, draftID: draftID, host: host, expected: expected,
            shouldProceed: shouldProceed)
    }

    func updateDraftNote(_ draft: ReviewDraft, body: String, projectID: Int, iid: Int, host: String,
        shouldProceed: @escaping CodeHostAuthorization) async throws -> ReviewDraft {
        try await api.updateDraftNote(draft, body: body, projectID: projectID, iid: iid, host: host,
            shouldProceed: shouldProceed)
    }

    func feedbackAccountKind(userID: Int, host: String) async throws -> AuthorFeedbackPolicy.AccountKind {
        try await api.feedbackAccountKind(userID: userID, host: host)
    }

    func isGitLabDuo(userID: Int, host: String) async throws -> Bool {
        try await api.isNativeReviewAssistant(userID: userID, host: host)
    }

    func submitMergeRequestApproval(projectID: Int, iid: Int, host: String, userID: Int, change: ReviewApprovalChange,
        willSubmit: (() -> Void)?,
        shouldProceed: @escaping CodeHostAuthorization) async throws -> MergeRequestApprovalProgress? {
        try await api.submitMergeRequestApproval(projectID: projectID, iid: iid, host: host, userID: userID,
            change: change, willSubmit: willSubmit,
            shouldProceed: shouldProceed)
    }

    func fetchReviewAssignedMergeRequests(userID: Int, host: String) async throws -> [ChangeRequest] {
        try await api.fetchReviewAssignedMergeRequests(userID: userID, host: host)
    }

    func fetchMergeRequestReviewers(projectID: Int, iid: Int, host: String) async throws -> [ChangeReviewer] {
        try await api.fetchMergeRequestReviewers(projectID: projectID, iid: iid, host: host)
    }

    func activeHumanReviewerUsername(userID: Int, host: String) async throws -> String? {
        try await api.activeHumanReviewerUsername(userID: userID, host: host)
    }

    func requestReReview(of request: ChangeRequest, userID: Int, host: String,
        shouldProceed: @escaping CodeHostAuthorization) async throws {
        try await api.requestReReview(of: request, userID: userID, host: host, shouldProceed: shouldProceed)
    }

    func fetchPipelineFailedJobs(projectID: Int, pipelineID: Int, host: String) async throws -> [PipelineJob] {
        try await api.fetchPipelineFailedJobs(projectID: projectID, pipelineID: pipelineID, host: host)
    }

    func fetchActiveMergeTrainIIDs(projectID: Int, host: String) async throws -> Set<Int> {
        try await api.fetchActiveMergeTrainIIDs(projectID: projectID, host: host)
    }

    func fetchMergeRequestDependencySnapshot(projectID: Int, iid: Int,
        host: String) async throws -> ChangeDependencySnapshot {
        try await api.fetchMergeRequestDependencySnapshot(projectID: projectID, iid: iid, host: host)
    }

    func fetchProjectDefaultBranch(projectID: Int, host: String) async throws -> String? {
        try await api.fetchProjectDefaultBranch(projectID: projectID, host: host)
    }

    func resolveAutomationProject(path: String, host: String) async throws -> Int {
        try await api.resolveAutomationProject(path: path, host: host)
    }

    func fetchBranchHeadSHA(projectID: Int, branch: String, host: String) async throws -> String {
        try await api.fetchBranchHeadSHA(projectID: projectID, branch: branch, host: host)
    }

    func hasOwnThumbsUp(projectID: Int, iid: Int, noteID: Int, host: String, userID: Int) async throws -> Bool {
        try await api.hasOwnThumbsUp(projectID: projectID, iid: iid, noteID: noteID, host: host, userID: userID)
    }

    func addOwnThumbsUp(projectID: Int, iid: Int, noteID: Int, host: String, userID: Int,
        shouldProceed: @escaping CodeHostAuthorization) async throws {
        try await api.addOwnThumbsUp(projectID: projectID, iid: iid, noteID: noteID, host: host, userID: userID,
            shouldProceed: shouldProceed)
    }

    func resolvePublicationUser(username: String, host: String) async throws -> PublicationIdentity {
        try await api.resolvePublicationUser(username: username, host: host)
    }

    func fetchPendingDraftRead(projectID: Int, iid: Int, host: String, userID: Int) async -> PendingDraftRead {
        await api.fetchPendingDraftRead(projectID: projectID, iid: iid, host: host, userID: userID)
    }

    func reviewDiffRefs(projectID: Int, iid: Int, host: String) async throws -> ReviewDiffRefs {
        try await api.reviewDiffRefs(projectID: projectID, iid: iid, host: host)
    }

    func reviewDiffs(projectID: Int, iid: Int, host: String) async throws -> [ReviewDiff] {
        try await api.reviewDiffs(projectID: projectID, iid: iid, host: host)
    }

    func createReviewDraft(_ draft: ReadOnlyReviewResult.Draft, position: ReviewDiff?, refs: ReviewDiffRefs?,
        target: ChangeRequest, userID: Int, host: String, temporaryDirectory: URL,
        shouldProceed: @escaping CodeHostAuthorization) async throws -> ReviewDraft {
        try await api.createReviewDraft(draft, position: position, refs: refs, target: target, userID: userID, host: host,
            temporaryDirectory: temporaryDirectory, shouldProceed: shouldProceed)
    }

    func fetchMergeTrainPreparation(_ request: ChangeRequest,
        host: String) async throws -> MergeTrainPreparationObservation {
        try await api.fetchMergeTrainPreparation(request, host: host)
    }

    func verifyFailedTrainPipeline(_ receipt: MergeSubmissionReceipt, replacement: ChangeRequest, activeQueue: Bool,
        host: String) async throws -> Set<Int>? {
        try await api.verifyFailedTrainPipeline(receipt, replacement: replacement, activeQueue: activeQueue, host: host)
    }

    func verifyReplacementPipeline(for request: ChangeRequest, host: String) async throws -> ChangeRequest.Pipeline {
        try await api.verifyReplacementPipeline(for: request, host: host)
    }

    func fetchMergeActionPolicy(projectID: Int, host: String,
        request: ChangeRequest? = nil) async throws -> MergeActionPolicy {
        try await api.fetchMergeActionPolicy(projectID: projectID, host: host, request: request)
    }

    func observedMergeSubmission(_ request: ChangeRequest, action: MergeSubmissionAction, host: String,
        usesMergeTrain: Bool = true) async throws -> MergeSubmissionState {
        try await api.observedMergeSubmission(request, action: action, host: host, usesMergeTrain: usesMergeTrain)
    }

    func verifiedPipeline(for request: ChangeRequest, host: String, expectedStatus: PipelineStatus,
        expectedUser: CodeHostUser?) async throws -> ChangeRequest.Pipeline {
        try await api.verifiedPipeline(for: request, host: host, expectedStatus: expectedStatus, expectedUser: expectedUser)
    }

    func fetchMergeRequestApproverIDs(projectID: Int, iid: Int, host: String) async throws -> Set<Int> {
        try await api.fetchMergeRequestApproverIDs(projectID: projectID, iid: iid, host: host)
    }

    @discardableResult
    func resolveAcceptedDiscussion(projectID: Int, iid: Int, discussionID: String, host: String,
        shouldProceed: @escaping CodeHostAuthorization) async throws -> ReviewDiscussion {
        try await api.resolveAcceptedDiscussion(projectID: projectID, iid: iid, discussionID: discussionID, host: host,
            shouldProceed: shouldProceed)
    }

    func searchProjectReviewers(projectID: Int, query: String, host: String) async throws -> [ReviewerCandidate] {
        try await api.searchProjectReviewers(projectID: projectID, query: query, host: host)
    }

    func retryVerifiedInfrastructureJob(_ jobID: Int, pipelineID: Int, projectID: Int, host: String,
        beforeRetry: @MainActor () async throws -> Void = {}, shouldProceed: @escaping CodeHostAuthorization) async throws {
        try await api.retryVerifiedInfrastructureJob(jobID, pipelineID: pipelineID, projectID: projectID, host: host,
            beforeRetry: beforeRetry, shouldProceed: shouldProceed)
    }
}

struct ChangeFileExcerpt: Decodable, Sendable {
    let newPath: String
    let diff: String?
    enum CodingKeys: String, CodingKey { case newPath = "new_path", diff }
}
