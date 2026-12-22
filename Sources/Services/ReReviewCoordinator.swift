import Foundation
import Observation

/// Owns authored re-review readiness and delivery. Presentation callbacks never authorize a write.
@MainActor @Observable
final class ReReviewCoordinator {
    typealias Verify = @MainActor (ReReviewVerifier.Input, AutomationAssistant, String) async throws -> ReReviewAssessment

    struct Context: Hashable, Sendable {
        let host: String
        let username: String
        let revision: UInt64
        let projectID: Int
        let iid: Int

        var target: MRAutomationScope.Target {
            .mergeRequest(host: host, username: username, projectID: projectID, iid: iid)
        }

        var accountEvidence: EvidenceContext {
            .init(account: .init(host: host, username: username), accountRevision: revision)
        }
    }

    struct Status {
        var state: ReReviewReadiness?
        var fingerprint: String?
        var requested = false
        var unconfirmed = false
        var retryMessage: MRCardMessage?
    }

    enum ConfirmationResult: Equatable { case ignored, changed, unansweredFeedback, failed, confirmed }

    private struct ReReviewKey: Equatable, Sendable {
        let evidence: EvidenceContext
        let settingsRevision: [String]

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.settingsRevision == rhs.settingsRevision
                && lhs.evidence.binds(to: rhs.evidence, policy: .reReviewAssessment)
        }
    }

    private struct ReReviewCheck {
        var key: ReReviewKey
        let fingerprint: String
        var state: ReReviewReadiness
        var assessment: ReReviewAssessment?
        var usesSharedAssessment = false
        var waitsForSharedAssessment = false
        var readRetryAfter: Date?
        var retryMessage: MRCardMessage?

        var presentedState: ReReviewReadiness {
            if state.canConfirm, let readiness = assessment?.readiness, readiness.hasConcreteConcerns {
                return readiness
            }
            return state
        }
    }

    private struct VerificationTask {
        let id: UUID
        let task: Task<Void, Never>
    }

    private var reReviewChecks: [Context: ReReviewCheck] = [:]
    // Delivery can clear the re-review check as soon as the request has been sent.
    private var discussionAssessments: [Context: (key: ReReviewKey, authorID: Int, assessment: ReReviewAssessment)] = [:]
    private var reReviewTasks: [Context: VerificationTask] = [:]
    // Only assigned reviewers have an entry. Their latest activity fences an old request on the same head.
    private var currentReviewerNoteIDs: [Context: [Int: Int]] = [:]
    @ObservationIgnored private var reReviewsInProgress: Set<Context> = []
    private var manualReReviewApprovals: [Context: ReReviewKey] = [:]
    private var runtimeScope: (host: String, username: String, revision: UInt64, scope: MRAutomationScope)?
    private let settings: SettingsManager
    private let glab: GlabService
    private let canAutomate: @MainActor (AutomationAssistant) async -> Bool
    private let verifyReReview: Verify
    private let retryWait: ReadOnlyAssessmentRetry.Wait
    private let now: ReadOnlyAssessmentRetry.Clock
    private let authorFeedbackStatus: @MainActor (GitLabMergeRequest) -> AuthorFeedbackStatus?
    private let authorFeedbackAssessment: @MainActor (GitLabMergeRequest, String) -> ReReviewAssessment?
    private let authorFeedbackAssessmentInFlight: @MainActor (GitLabMergeRequest, String, String) -> Bool
    var onChange: ((Context, Bool) -> Void)?
    var onRefreshRequested: ((Context, GitLabAuthenticatedUser) async -> Bool)?

    init(settings: SettingsManager, glab: GlabService,
         canAutomate: @escaping @MainActor (AutomationAssistant) async -> Bool,
         verify: @escaping Verify,
         authorFeedbackStatus: @escaping @MainActor (GitLabMergeRequest) -> AuthorFeedbackStatus? = { _ in nil },
         authorFeedbackAssessment: @escaping @MainActor (GitLabMergeRequest, String) -> ReReviewAssessment? = { _, _ in nil },
         authorFeedbackAssessmentInFlight: @escaping @MainActor (GitLabMergeRequest, String, String) -> Bool = { _, _, _ in false },
         retryWait: @escaping ReadOnlyAssessmentRetry.Wait = ReadOnlyAssessmentRetry.wait,
         now: @escaping ReadOnlyAssessmentRetry.Clock = { Date() }) {
        self.settings = settings
        self.glab = glab
        self.canAutomate = canAutomate
        self.verifyReReview = verify
        self.retryWait = retryWait
        self.now = now
        self.authorFeedbackStatus = authorFeedbackStatus
        self.authorFeedbackAssessment = authorFeedbackAssessment
        self.authorFeedbackAssessmentInFlight = authorFeedbackAssessmentInFlight
    }

    var isVerifying: Bool { !reReviewTasks.isEmpty }

    func verificationID(for context: Context) -> UUID? {
        guard isCurrent(context), let check = reReviewChecks[context], check.state == .checking,
              check.assessment == nil, let verification = reReviewTasks[context], !verification.task.isCancelled
        else { return nil }
        return verification.id
    }

    func discussionAssessment(for request: GitLabMergeRequest, fingerprint: String, activeFingerprint: String,
                              context: Context) -> ReReviewAssessment? {
        guard isCurrent(context), request.projectID == context.projectID, request.iid == context.iid,
              let result = discussionAssessments[context], settings.owns(request, userID: result.authorID),
              result.key == reReviewKey(request, fingerprint: fingerprint, activeFingerprint: activeFingerprint, context: context)
        else { return nil }
        return result.assessment
    }

    func status(for context: Context, authorID: Int?, headSHA: String? = nil) -> Status {
        guard isCurrent(context) else { return .init() }
        let check = reReviewChecks[context]
        let receipts = settings.reReviewReceipts.filter { key, receipt in
            guard key.host == context.host, key.authorID == authorID,
                  key.projectID == context.projectID, key.iid == context.iid,
                  let latestNoteID = currentReviewerNoteIDs[context]?[key.reviewerID] else { return false }
            guard let headSHA else { return true }
            return receipt.covers(noteID: latestNoteID, headSHA: headSHA)
        }.values
        return .init(state: check?.presentedState, fingerprint: check?.fingerprint,
            requested: receipts.contains { $0.requested == true }, unconfirmed: receipts.contains { $0.unconfirmed },
            retryMessage: check?.retryMessage)
    }

    func currentStatus(for context: Context, request: GitLabMergeRequest?, fingerprint: String?, activeFingerprint: String? = nil, authorID: Int?) -> Status {
        guard let request, request.projectID == context.projectID, request.iid == context.iid,
              let head = request.sha, !head.isEmpty else { return .init() }
        var result = status(for: context, authorID: authorID, headSHA: head)
        guard let check = reReviewChecks[context] else { return result }
        // A refresh can temporarily leave the card without discussion digests. Keep a
        // matching progress state, but require complete evidence for concrete concerns.
        let complete = fingerprint != nil && activeFingerprint != nil
        if !complete { result.retryMessage = nil }
        guard complete || result.state?.hasConcreteConcerns != true,
              let active = activeFingerprint ?? check.key.evidence.activeDiscussionContent?.rawValue,
              check.key == reReviewKey(request, fingerprint: fingerprint ?? check.fingerprint, activeFingerprint: active, context: context) else {
            result.retryMessage = nil
            result.state = nil
            result.fingerprint = nil
            return result
        }
        return result
    }

    func confirmedPendingReviewers(for request: GitLabMergeRequest, reviewers: [GitLabMergeRequestReviewer],
                                   history: MergeRequestReviewHistory, context: Context, authorID: Int) -> Set<String> {
        guard isCurrent(context), request.projectID == context.projectID, request.iid == context.iid,
              settings.owns(request, userID: authorID), let head = request.sha, !head.isEmpty else { return [] }
        return Set(reviewers.compactMap { reviewer in
            let id = reviewer.user.id
            let key = ReReviewReceipt.Key(host: context.host, authorID: authorID, projectID: context.projectID,
                                          iid: context.iid, reviewerID: id)
            guard id > 0, id != authorID, let username = reviewer.user.username, !username.isEmpty,
                  reviewer.state == .unreviewed || reviewer.state == .reviewStarted,
                  let receipt = settings.reReviewReceipts[key], receipt.requested == true, !receipt.unconfirmed,
                  receipt.covers(noteID: max(history.activities[id]?.noteID ?? 0, 1), headSHA: head) else { return nil }
            return username
        })
    }

    func hasSharedFeedbackConcern(_ context: Context) -> Bool {
        isCurrent(context) && reReviewChecks[context]?.usesSharedAssessment == true
            && reReviewChecks[context]?.presentedState.hasConcreteConcerns == true
    }

    func reset() {
        reReviewTasks.values.forEach { $0.task.cancel() }
        reReviewTasks = [:]
        reReviewChecks = [:]
        discussionAssessments = [:]
        currentReviewerNoteIDs = [:]
        manualReReviewApprovals = [:]
    }

    private func isCurrent(_ context: Context) -> Bool {
        context.accountEvidence.binds(to: glab.evidenceAccountContext, policy: .accountSession)
    }

    private func permitsAssistantAutomation(for context: Context) async -> Bool {
        guard isCurrent(context), !Task.isCancelled else { return false }
        let configuration = settings.automation
        guard let assistant = configuration.selectedAssistant else { return false }
        return await canAutomate(assistant) && !Task.isCancelled
            && isCurrent(context) && settings.automation == configuration
    }

    private func notify(_ context: Context, unanswered: Bool = false) {
        guard isCurrent(context) else { return }
        onChange?(context, unanswered)
    }

    private func reReviewKey(_ request: GitLabMergeRequest, fingerprint: String, activeFingerprint: String, context: Context) -> ReReviewKey {
        let configuration = settings.automation
        var evidence = context.accountEvidence
        evidence.mergeRequestID = request.mergeRequestID
        evidence.head = request.sha ?? ""
        evidence.discussionContent = .init(fingerprint)
        evidence.activeDiscussionContent = .init(activeFingerprint)
        evidence.semanticContext = request.semanticContextDigest
        return .init(evidence: evidence, settingsRevision: [ReReviewVerifier.policyVersion,
            configuration.assistant.rawValue, configuration.autoVerifyReReview.description,
            configuration.publicationMode == .disabled ? "disabled-\(settings.commentReviewRevision(for: context.target))" : "",
            configuration.verificationModel(for: configuration.assistant),
            configuration.verificationThinking.rawValue,
            settings.agentContextRevision(for: context.target)?.uuidString ?? "",
            settings.businessAssessmentKey(for: context.target, request: request),
            settings.feedbackSuggestionDecisions.revision(for: context.target),
            settings.reviewParticipationPreferences.revision(host: context.host, username: context.username)])
    }

    private func liveReReviewKey(_ request: GitLabMergeRequest, discussions: [GitLabMergeRequestDiscussion],
                                 context: Context) -> ReReviewKey? {
        guard request.sha != nil, let content = ReviewVerdict.discussionContentDigest(discussions),
              let active = ReviewVerdict.discussionContentDigest(GitLabMergeRequestDiscussion.activeForReview(discussions))
        else { return nil }
        return reReviewKey(request, fingerprint: content.rawValue, activeFingerprint: active.rawValue, context: context)
    }

    @discardableResult
    private func refreshAfterPublication(_ context: Context, user: GitLabAuthenticatedUser) async -> Bool {
        guard isCurrent(context) else { return false }
        if let onRefreshRequested {
            return await onRefreshRequested(context, user)
        }
        guard let request = try? await glab.fetchMergeRequest(projectID: context.projectID, iid: context.iid, host: context.host),
              settings.owns(request, userID: user.id),
              let drafts = try? await glab.fetchOwnDraftNotes(projectID: context.projectID, iid: context.iid, host: context.host, userID: user.id),
              let discussions = try? await glab.fetchMergeRequestDiscussions(projectID: context.projectID, iid: context.iid, host: context.host),
              isCurrent(context) else { return false }
        await refresh(for: request, feedback: ReReviewFeedback(discussions: discussions, authorID: user.id),
            draftCount: drafts.count, context: context, user: user)
        return isCurrent(context) && !Task.isCancelled
    }

    @discardableResult
    func retry(_ context: Context, user: GitLabAuthenticatedUser) async -> Bool {
        guard isCurrent(context) else { return false }
        reReviewTasks.removeValue(forKey: context)?.task.cancel()
        reReviewChecks.removeValue(forKey: context)
        discussionAssessments.removeValue(forKey: context)
        return await refreshAfterPublication(context, user: user)
    }

    func retryFailed(user: GitLabAuthenticatedUser) async {
        let failed = reReviewChecks.filter { $0.value.state == .unavailable || $0.value.state == .failed }.map(\.key)
        for context in failed { await retry(context, user: user) }
    }

    func cancelRuntimePreparation(outsideScope scope: MRAutomationScope) {
        if let host = glab.resolvedHost, let username = glab.currentUsername {
            runtimeScope = (host, username, glab.accountRevision, scope)
        } else { runtimeScope = nil }
        currentReviewerNoteIDs = currentReviewerNoteIDs.filter { isCurrent($0.key) }
        let waiting = reReviewChecks.filter { $0.value.waitsForSharedAssessment }.keys
        for context in Set(reReviewTasks.keys).union(waiting) {
            guard manualReReviewApprovals[context] == nil else { continue }
            if isCurrent(context), runtimePermitsReReview(context) { continue }
            reReviewTasks.removeValue(forKey: context)?.task.cancel()
            reReviewChecks.removeValue(forKey: context)
            notify(context)
        }
    }

    private func runtimePermitsReReview(_ context: Context) -> Bool {
        guard !settings.ignoredMergeRequests.contains(context.target) else { return false }
        if manualReReviewApprovals[context] != nil { return true }
        guard let runtimeScope, runtimeScope.host == context.host, runtimeScope.username == context.username,
              runtimeScope.revision == context.revision else { return true }
        return runtimeScope.scope.resolve(context.target).active
    }

    func cancel(outsideScope scope: MRAutomationScope? = nil) {
        let affected = Set(reReviewTasks.keys).union(reReviewChecks.keys).union(currentReviewerNoteIDs.keys)
            .union(discussionAssessments.keys)
        for context in affected {
            if let scope, scope.resolve(context.target).active { continue }
            reReviewTasks.removeValue(forKey: context)?.task.cancel()
            reReviewChecks.removeValue(forKey: context)
            discussionAssessments.removeValue(forKey: context)
            currentReviewerNoteIDs.removeValue(forKey: context)
            manualReReviewApprovals.removeValue(forKey: context)
            notify(context)
        }
    }

    /// A one-shot human decision stays bound to the displayed head, text and account revision.
    func confirm(_ context: Context, user: GitLabAuthenticatedUser, head: String, fingerprint: String) async -> ConfirmationResult {
        guard isCurrent(context), settings.pendingManualReplies(for: context.target) == nil,
              reReviewChecks[context]?.presentedState.canConfirm == true,
              reReviewChecks[context]?.fingerprint == fingerprint,
              let displayedKey = reReviewChecks[context]?.key else { return .ignored }
        do {
            async let current = glab.fetchMergeRequest(projectID: context.projectID, iid: context.iid, host: context.host)
            async let threads = glab.fetchMergeRequestDiscussions(projectID: context.projectID, iid: context.iid, host: context.host)
            async let pending = glab.fetchOwnDraftNoteCount(projectID: context.projectID, iid: context.iid, host: context.host, userID: user.id)
            let (request, discussions, draftCount) = try await (current, threads, pending)
            guard let activeFingerprint = ReviewVerdict.fingerprint(GitLabMergeRequestDiscussion.activeForReview(discussions)),
                  isCurrent(context), settings.owns(request, userID: user.id), draftCount == 0,
                  reReviewChecks[context]?.key == displayedKey,
                  reReviewKey(request, fingerprint: fingerprint, activeFingerprint: activeFingerprint, context: context) == displayedKey,
                  EvidenceContext(head: head, discussionContent: .init(fingerprint)).binds(
                    to: .init(head: request.sha, discussionContent: ReviewVerdict.discussionContentDigest(discussions)),
                    policy: .reviewContent) else { return .changed }
            guard reReviewChecks[context]?.presentedState.canConfirm == true,
                  authorFeedbackAssessment(request, fingerprint)?.readiness.hasConcreteConcerns != true else { return .changed }
            let feedback = ReReviewFeedback(discussions: discussions, authorID: user.id,
                confirmedReplyNoteIDs: settings.confirmedManualReplies(for: context.target, request: request,
                    discussions: discussions, userID: user.id))
            guard !feedback.hasUnansweredFeedback else { return .unansweredFeedback }
            manualReReviewApprovals[context] = reReviewKey(request, fingerprint: fingerprint, activeFingerprint: activeFingerprint, context: context)
            defer { manualReReviewApprovals.removeValue(forKey: context) }
            await refresh(for: request, feedback: feedback, draftCount: 0, context: context,
                user: user, discussions: discussions)
            notify(context)
            return .confirmed
        } catch { return .failed }
    }

    func refresh(
        for request: GitLabMergeRequest, feedback suppliedFeedback: ReReviewFeedback, draftCount: Int,
        context: Context, user: GitLabAuthenticatedUser, discussions suppliedDiscussions: [GitLabMergeRequestDiscussion]? = nil
    ) async {
        guard request.projectID == context.projectID, request.iid == context.iid, isCurrent(context) else { return }
        guard runtimePermitsReReview(context) else { return }
        guard settings.automation.hasAutomaticActionConsent, settings.automation.autoReReviewEnabled,
              settings.pendingManualReplies(for: context.target) == nil,
              isCurrent(context), request.isOpen, settings.owns(request, userID: user.id),
              settings.effectiveAutomationScope.permits(request, host: context.host, username: context.username) else {
            reReviewTasks.removeValue(forKey: context)?.task.cancel()
            reReviewChecks.removeValue(forKey: context)
            notify(context)
            return
        }
        let host = context.host
        let target = context.target
        guard !settings.hasDecisionCheck(for: target), reReviewsInProgress.insert(context).inserted else { return }
        defer { reReviewsInProgress.remove(context) }
        let baseline = settings.reReviewDraftBaselines[target]
        if draftCount > 0 {
            reReviewChecks.removeValue(forKey: context)
            reReviewTasks.removeValue(forKey: context)?.task.cancel()
            if baseline == nil {
                settings.reReviewDraftBaselines[target] = suppliedFeedback.latestPublishedReplyID
                settings.save()
            }
            return
        }
        let observedPublication = baseline.map { suppliedFeedback.latestPublishedReplyID > $0 } == true
        if baseline != nil, !observedPublication {
            settings.reReviewDraftBaselines.removeValue(forKey: target)
            settings.save()
        }
        guard let head = request.sha, !head.isEmpty else { return }
        let authorProgress = authorFeedbackStatus(request)
        let work = AssistantAutomationRunner.MergeRequestWork(host: host, projectID: request.projectID, iid: request.iid)
        let discussions: [GitLabMergeRequestDiscussion]
        if let suppliedDiscussions { discussions = suppliedDiscussions }
        else {
            guard let fresh = try? await glab.fetchMergeRequestDiscussions(projectID: request.projectID, iid: request.iid, host: host) else { return }
            discussions = fresh
        }
        guard !Task.isCancelled, isCurrent(context), runtimePermitsReReview(context),
              settings.effectiveAutomationScope.permits(request, host: host, username: context.username) else { return }
        let confirmedReplyIDs = settings.confirmedManualReplies(for: target, request: request,
            discussions: discussions, userID: user.id)
        let feedback = confirmedReplyIDs.isEmpty ? suppliedFeedback : ReReviewFeedback(
            discussions: discussions, authorID: user.id, confirmedReplyNoteIDs: confirmedReplyIDs)
        let usedAssistant = settings.assistantHandoffs.contains {
            $0.key.work == work && $0.key.username == user.username
                && $0.execution?.state == .succeeded
                && !feedback.addressedNotes.isDisjoint(with: $0.feedbackNoteIDs ?? [])
        }
        let activeDiscussions = GitLabMergeRequestDiscussion.activeForReview(discussions)
        guard let fingerprint = ReviewVerdict.fingerprint(discussions),
              let activeFingerprint = ReviewVerdict.fingerprint(activeDiscussions) else { return }
        let activeIgnored = settings.feedbackSuggestionDecisions.applicable(in: activeDiscussions, for: target)
        let ownFindingIDs = GitLabMergeRequestDiscussion.ownReviewFindings(in: activeDiscussions, request: request, userID: user.id)
            .compactMap(\.id).sorted()
        let hasActiveFeedback = !ownFindingIDs.isEmpty
            || activeDiscussions.flatMap(\.notes).contains { $0.system != true && $0.author?.id != user.id }
        let onlyResolvedFeedback = !hasActiveFeedback && discussions.contains(where: \.isResolvedForReview)
        func currentAuthorAssessment() -> ReReviewAssessment? {
            authorFeedbackAssessment(request, fingerprint).flatMap { assessment in
                (try? assessment.separatingOwnReviewFindings(Set(ownFindingIDs))) != nil
                    && (try? assessment.reviewers(in: discussions, authorID: user.id, ignoredSuggestions: activeIgnored,
                    excludedReplyAuthorIDs: settings.reviewParticipationPreferences.excludedIDs(host: host, username: context.username))) != nil
                    ? assessment : nil
            }
        }
        var sharedAssessment = currentAuthorAssessment() ?? (onlyResolvedFeedback ? ReReviewAssessment(notes: []) : nil)
        let key = reReviewKey(request, fingerprint: fingerprint, activeFingerprint: activeFingerprint, context: context)
        func markReviewerReadFailed() {
            guard !Task.isCancelled, isCurrent(context), runtimePermitsReReview(context),
                  reReviewKey(request, fingerprint: fingerprint, activeFingerprint: activeFingerprint, context: context) == key,
                  settings.effectiveAutomationScope.permits(request, host: host, username: context.username) else { return }
            let check = reReviewChecks[context]
            if check?.key != key {
                // The next poll re-fetches reviewer evidence before it can start verification.
                reReviewChecks[context] = .init(key: key, fingerprint: fingerprint, state: .failed, readRetryAfter: now())
            } else if check?.readRetryAfter == nil, reReviewTasks[context] == nil || check?.assessment != nil {
                reReviewChecks[context]?.state = .failed
            }
            notify(context, unanswered: feedback.hasUnansweredFeedback)
        }
        let invalidated = reReviewChecks[context].map { $0.key != key } ?? false
        if invalidated {
            reReviewChecks.removeValue(forKey: context)
            reReviewTasks.removeValue(forKey: context)?.task.cancel()
        }
        let reviewers: [GitLabMergeRequestReviewer]
        let approvers: Set<Int>
        let history: MergeRequestReviewHistory
        do {
            async let states = glab.fetchMergeRequestReviewers(projectID: request.projectID, iid: request.iid, host: host)
            async let approved = glab.fetchMergeRequestApproverIDs(projectID: request.projectID, iid: request.iid, host: host)
            (reviewers, approvers) = try await (states, approved)
            history = MergeRequestReviewHistory(reviewers: reviewers, discussions: discussions, authorID: user.id)
            observeCurrentReviewers(reviewers, history: history, context: context)
            guard try await observeUncertainReceiptHead(head, for: request, context: context, user: user) else { return }
        } catch {
            markReviewerReadFailed()
            return
        }
        guard reReviewKey(request, fingerprint: fingerprint, activeFingerprint: activeFingerprint, context: context) == key else { return }
        let stillInScope = !Task.isCancelled && isCurrent(context) && runtimePermitsReReview(context)
            && settings.effectiveAutomationScope.permits(request, host: host, username: context.username)
        var reconciledReceipt = false
        if stillInScope, settings.automation.hasAutomaticActionConsent, settings.automation.autoReReviewEnabled {
            for reviewer in reviewers where reviewer.state == .reviewStarted {
                let reviewerID = reviewer.user.id
                let noteID = max(feedback.addressedByReviewer[reviewerID] ?? 0, history.activities[reviewerID]?.noteID ?? 0, 1)
                let receiptKey = ReReviewReceipt.Key(host: host, authorID: user.id, projectID: request.projectID,
                                                     iid: request.iid, reviewerID: reviewerID)
                guard var receipt = settings.reReviewReceipts[receiptKey], receipt.unconfirmed,
                      receipt.headSHA == head, receipt.noteID == noteID else { continue }
                receipt.unconfirmed = false
                receipt.requested = true
                settings.reReviewReceipts[receiptKey] = receipt
                reconciledReceipt = true
            }
        }
        if reconciledReceipt {
            settings.save()
            notify(context, unanswered: feedback.hasUnansweredFeedback)
        }
        guard stillInScope,
              usedAssistant || observedPublication || manualReReviewApprovals[context] != nil
                || (!onlyResolvedFeedback && sharedAssessment != nil) || reviewers.contains(where: { $0.state == .unapproved }) else {
            let removed = reReviewChecks.removeValue(forKey: context) != nil
            if invalidated || removed { notify(context, unanswered: feedback.hasUnansweredFeedback) }
            return
        }
        let earlierReviewers = Set(reviewers.filter {
            $0.state == .reviewed || $0.state == .unapproved
                || history.activities[$0.user.id]?.previouslyApproved == true
                || history.activities[$0.user.id]?.commented == true
        }.map(\.user.id))
        let assignedIDs = Set(reviewers.map(\.user.id))
        var candidates = feedback.addressedByReviewer.filter { assignedIDs.contains($0.key) }
        for reviewerID in earlierReviewers {
            candidates[reviewerID] = max(candidates[reviewerID] ?? 0, history.activities[reviewerID]?.noteID ?? 1, 1)
        }
        func adoptSharedAssessment(_ assessment: ReReviewAssessment) {
            reReviewTasks.removeValue(forKey: context)?.task.cancel()
            reReviewChecks[context] = .init(key: key, fingerprint: fingerprint, state: .checking,
                assessment: assessment, usesSharedAssessment: true)
        }
        if let sharedAssessment {
            adoptSharedAssessment(sharedAssessment)
        } else if reReviewChecks[context]?.usesSharedAssessment == true {
            reReviewChecks.removeValue(forKey: context)
        }
        var pendingReviewers: [Int: Int] = [:]
        for (reviewerID, noteID) in candidates {
            guard reviewerID != user.id, !approvers.contains(reviewerID),
                  !excludedReviewers(context, key: key, discussions: discussions, authorID: user.id).contains(reviewerID),
                  !reviewers.contains(where: { $0.user.id == reviewerID && $0.state == .approved }) else { continue }
            if !reviewers.contains(where: { $0.user.id == reviewerID && $0.state == .unapproved }),
               authorProgress?.phase == .complete,
               authorProgress?.evidenceContext.binds(to: request.evidenceContext(discussionContent: .init(fingerprint)),
                                                    policy: .verifiedFeedback) == true,
               authorProgress?.acceptedReviewerIDs.contains(reviewerID) == true { continue }
            let receiptKey = ReReviewReceipt.Key(host: host, authorID: user.id, projectID: request.projectID, iid: request.iid, reviewerID: reviewerID)
            guard settings.reReviewReceipts[receiptKey]?.covers(noteID: noteID, headSHA: head) != true else { continue }
            // Bot summaries never need a human review request, nor an expensive assessment.
            do {
                if try await glab.activeHumanReviewerUsername(userID: reviewerID, host: host) != nil {
                    pendingReviewers[reviewerID] = noteID
                }
                guard !Task.isCancelled, isCurrent(context), runtimePermitsReReview(context),
                      reReviewKey(request, fingerprint: fingerprint, activeFingerprint: activeFingerprint, context: context) == key,
                      settings.effectiveAutomationScope.permits(request, host: host, username: context.username) else { return }
            } catch {
                markReviewerReadFailed()
                return
            }
        }
        guard !pendingReviewers.isEmpty else {
            reReviewChecks.removeValue(forKey: context)
            notify(context, unanswered: feedback.hasUnansweredFeedback)
            return
        }
        // Reviewer reads may outlast the author verifier. Prefer its freshly completed result.
        if sharedAssessment == nil, let completed = currentAuthorAssessment() {
            sharedAssessment = completed
            adoptSharedAssessment(completed)
        }
        let manual = manualReReviewApprovals[context] == key && sharedAssessment?.readiness.hasConcreteConcerns != true
        var recipients = pendingReviewers
        if !manual {
            if !settings.automation.autoVerifyReReview {
                reReviewTasks.removeValue(forKey: context)?.task.cancel()
                if reReviewChecks[context]?.key == key {
                    reReviewChecks[context]?.state = .manual
                } else {
                    reReviewChecks[context] = .init(key: key, fingerprint: fingerprint, state: .manual)
                }
                notify(context, unanswered: feedback.hasUnansweredFeedback)
                return
            }
            if reReviewChecks[context]?.assessment == nil, authorFeedbackAssessmentInFlight(request, fingerprint, activeFingerprint) {
                if reReviewChecks[context]?.waitsForSharedAssessment != true {
                    reReviewTasks.removeValue(forKey: context)?.task.cancel()
                    reReviewChecks[context] = .init(key: key, fingerprint: fingerprint, state: .checking,
                        waitsForSharedAssessment: true)
                    notify(context, unanswered: feedback.hasUnansweredFeedback)
                }
                return
            }
            if reReviewChecks[context]?.waitsForSharedAssessment == true {
                reReviewChecks.removeValue(forKey: context)
            }
            let readRetryIsDue = reReviewChecks[context]?.readRetryAfter.map { now() >= $0 } == true
            if reReviewChecks[context]?.key != key || (readRetryIsDue && reReviewTasks[context] == nil) {
                reReviewTasks.removeValue(forKey: context)?.task.cancel()
                reReviewChecks[context] = ReReviewCheck(key: key, fingerprint: fingerprint, state: .checking)
                let assistant = settings.automation.assistant
                let model = settings.automation.verificationModel(for: assistant)
                let thinking = settings.automation.verificationThinking
                let verificationID = UUID()
                let task = Task { [weak self] in
                    guard let self else { return }
                    defer {
                        if reReviewTasks[context]?.id == verificationID {
                            reReviewTasks.removeValue(forKey: context)
                            if let check = reReviewChecks[context], check.key == key, check.state == .checking, check.assessment == nil {
                                reReviewChecks.removeValue(forKey: context)
                                notify(context, unanswered: feedback.hasUnansweredFeedback)
                            }
                        }
                    }
                    @MainActor func isCurrentVerification() -> Bool {
                        !Task.isCancelled && !settings.hasDecisionCheck(for: target)
                            && isCurrent(context) && reReviewTasks[context]?.id == verificationID
                            && reReviewChecks[context]?.key == key && reReviewChecks[context]?.assessment == nil
                            && reReviewKey(request, fingerprint: fingerprint, activeFingerprint: activeFingerprint, context: context) == key
                            && settings.automation.hasAutomaticActionConsent && settings.automation.autoReReviewEnabled
                            && runtimePermitsReReview(context)
                            && settings.effectiveAutomationScope.permits(request, host: host, username: context.username)
                    }
                    @MainActor func recordReadFailure(_ error: any Error, attempts: Int? = nil) {
                        let failedAt = now()
                        let retryAt = failedAt.addingTimeInterval(ReadOnlyAssessmentRetry.cooldown)
                        let state: ReReviewReadiness = error as? ReReviewVerifier.VerificationError == .unavailable ? .unavailable : .failed
                        let notice = MRCardMessage.retry(.localized(state.message), attempts: attempts, at: retryAt)
                        reReviewChecks[context]?.state = state
                        reReviewChecks[context]?.readRetryAfter = retryAt
                        reReviewChecks[context]?.retryMessage = notice
                        settings.recordAutomationEvent(target: .mergeRequest(host: host, username: context.username,
                            projectID: request.projectID, iid: request.iid), action: .verification, origin: .automatic,
                            state: .failed, message: notice.rendered + "\n" + String(String(describing: error).prefix(600)), now: failedAt)
                    }
                    let diff: Data
                    do {
                        diff = try await ReadOnlyAssessmentRetry.run(isCurrent: isCurrentVerification, wait: retryWait) {
                            try await glab.api.rawDiff(projectID: request.projectID, iid: request.iid, host: host)
                        }
                    } catch {
                        guard isCurrentVerification(), !(error is CancellationError) else { return }
                        recordReadFailure(error, attempts: ReadOnlyAssessmentRetry.maximumAttempts)
                        notify(context, unanswered: feedback.hasUnansweredFeedback)
                        return
                    }
                    do {
                        guard isCurrentVerification() else { return }
                        let input = ReReviewVerifier.Input(authorID: user.id, headSHA: head, title: request.title,
                                                          description: request.description,
                                                          agentContext: settings.agentContextText(for: target),
                                                          diff: String(decoding: diff, as: UTF8.self), discussions: discussions,
                                                          target: .init(host: host, projectID: request.projectID, iid: request.iid,
                                                              url: request.webURL, expectedUsername: context.username),
                                                          semanticContextFingerprint: request.semanticContextDigest,
                                                          thinking: thinking, ignoredSuggestions: activeIgnored,
                                                          excludedReplyAuthorIDs: settings.reviewParticipationPreferences.excludedIDs(host: host, username: context.username).sorted(),
                                                          ownReviewFindingIDs: ownFindingIDs.isEmpty ? nil : ownFindingIDs,
                                                          businessDecisions: settings.decisionProposals(for: target, request: request,
                                                              discussions: discussions),
                                                          userBusinessDecisions: settings.userBusinessDecisions(for: target, request: request),
                                                          comparisonNoteIDs: settings.comparisonNoteIDs(for: target),
                                                          authorScope: .init(request, configuration: settings.automation),
                                                          usageCorrelationID: verificationID)
                        let result = try await verifyReReview(input.activeEvidence, assistant, model)
                        let assessment = try result.separatingOwnReviewFindings(Set(ownFindingIDs))
                        _ = try assessment.reviewers(in: discussions, authorID: user.id, ignoredSuggestions: activeIgnored,
                            excludedReplyAuthorIDs: settings.reviewParticipationPreferences.excludedIDs(host: host, username: context.username))
                        guard isCurrentVerification() else { return }
                        let confirmed = try await settings.confirmBusinessAssessment(assessment, for: target, request: request,
                            discussions: discussions, user: user, glab: glab, isCurrent: isCurrentVerification)
                        let confirmedKey = reReviewKey(request, fingerprint: fingerprint,
                            activeFingerprint: activeFingerprint, context: context)
                        reReviewChecks[context]?.key = confirmedKey
                        reReviewChecks[context]?.assessment = confirmed
                        discussionAssessments[context] = (confirmedKey, user.id, confirmed)
                    } catch {
                        guard isCurrentVerification(), !(error is CancellationError) else { return }
                        recordReadFailure(error)
                    }
                    notify(context, unanswered: feedback.hasUnansweredFeedback)
                    await refreshAfterPublication(context, user: user)
                }
                reReviewTasks[context] = .init(id: verificationID, task: task)
                notify(context, unanswered: feedback.hasUnansweredFeedback)
                return
            }
            guard let assessment = reReviewChecks[context]?.assessment,
                  let assessed = try? assessment.reviewers(in: discussions, authorID: user.id, ignoredSuggestions: activeIgnored,
                    excludedReplyAuthorIDs: settings.reviewParticipationPreferences.excludedIDs(host: host, username: context.username)) else {
                notify(context, unanswered: feedback.hasUnansweredFeedback)
                return
            }
            let noReply = settings.reviewParticipationPreferences.excludedIDs(host: host, username: context.username)
            let allFeedbackReady = assessment.hasNoRemainingAuthorWork(in: discussions, authorID: user.id,
                ignoredSuggestions: activeIgnored, excludedReplyAuthorIDs: noReply, confirmedReplyNoteIDs: confirmedReplyIDs)
            if settings.automation.publicationMode == .disabled, !allFeedbackReady {
                reReviewChecks[context]?.state = assessment.readiness
                notify(context, unanswered: true)
                return
            }
            let ownReady = (assessment.ownReviewFindings ?? []).count == ownFindingIDs.count
                && (assessment.ownReviewFindings ?? []).allSatisfy { [.addressed, .rejected, .informational].contains($0.state) }
            recipients = pendingReviewers.filter { ownReady && (
                feedback.addressedByReviewer[$0.key] != nil && assessed[$0.key] != nil
                    || allFeedbackReady && earlierReviewers.contains($0.key)
            ) }
            reReviewChecks[context]?.state = assessment.readiness
            let informationalReviewers = pendingReviewers.keys.filter { reviewerID in
                let theirNotes = discussions.flatMap(\.notes).filter { $0.author?.id == reviewerID && $0.system != true }
                return !theirNotes.isEmpty && history.activities[reviewerID]?.previouslyApproved != true && theirNotes.allSatisfy { note in
                    assessment.notes.first { $0.noteID == note.id }?.state == .informational
                }
            }
            let ignoredOnlyReviewers = pendingReviewers.keys.filter { reviewerID in
                let theirIDs = Set(discussions.flatMap(\.notes).filter { $0.author?.id == reviewerID && $0.system != true }.compactMap(\.id))
                let verdicts = assessment.notes.filter { theirIDs.contains($0.noteID) }
                return history.activities[reviewerID]?.previouslyApproved != true && verdicts.contains { $0.state == .ignoredByUser }
                    && verdicts.allSatisfy { $0.state == .ignoredByUser || $0.state == .informational }
            }
            for reviewerID in ignoredOnlyReviewers {
                pendingReviewers.removeValue(forKey: reviewerID)
                recipients.removeValue(forKey: reviewerID)
            }
            for reviewerID in informationalReviewers {
                recipients.removeValue(forKey: reviewerID)
                let receipt = ReReviewReceipt.Key(host: host, authorID: user.id, projectID: request.projectID, iid: request.iid, reviewerID: reviewerID)
                if let noteID = pendingReviewers.removeValue(forKey: reviewerID) {
                    settings.reReviewReceipts[receipt] = ReReviewReceipt(noteID: noteID, headSHA: head)
                }
            }
            if !informationalReviewers.isEmpty { settings.save() }
            notify(context, unanswered: feedback.hasUnansweredFeedback)
        }
        recipients = recipients.filter { !excludedReviewers(context, key: key, discussions: discussions, authorID: user.id).contains($0.key) }
        var finished = true
        for (reviewerID, noteID) in recipients.sorted(by: { $0.key < $1.key }) {
            guard settings.automaticPublicWritesAllowed else {
                reReviewChecks[context]?.state = .unavailable
                notify(context, unanswered: feedback.hasUnansweredFeedback)
                return
            }
            let receiptKey = ReReviewReceipt.Key(host: host, authorID: user.id, projectID: request.projectID,
                                                 iid: request.iid, reviewerID: reviewerID)
            guard settings.reReviewReceipts[receiptKey]?.covers(noteID: noteID, headSHA: head) != true else { continue }
            do {
                guard try await glab.activeHumanReviewerUsername(userID: reviewerID, host: host) != nil else { continue }
                async let fresh = glab.fetchMergeRequest(projectID: request.projectID, iid: request.iid, host: host)
                async let threads = glab.fetchMergeRequestDiscussions(projectID: request.projectID, iid: request.iid, host: host)
                async let drafts = glab.fetchOwnDraftNoteCount(projectID: request.projectID, iid: request.iid, host: host, userID: user.id)
                let (current, liveDiscussions, liveDraftCount) = try await (fresh, threads, drafts)
                guard liveDraftCount == 0, !settings.pendingCommentReviews.contains(target), current.state == .opened,
                      settings.owns(current, userID: user.id), current.webURL.isGitLabMergeRequest(host: host, iid: current.iid),
                      liveReReviewKey(current, discussions: liveDiscussions, context: context) == key,
                      try await glab.fetchAuthenticatedUser(host: host, expectedUsername: context.username) == user,
                      isCurrent(context), settings.automation.autoReReviewEnabled,
                      runtimePermitsReReview(context),
                      settings.effectiveAutomationScope.permits(current, host: host, username: context.username) else { return }
                let liveReviewers = try await glab.fetchMergeRequestReviewers(projectID: request.projectID, iid: request.iid, host: host)
                observeCurrentReviewers(liveReviewers, history: history, context: context)
                guard settings.automaticPublicWritesAllowed, !Task.isCancelled, isCurrent(context),
                      settings.automation.autoReReviewEnabled, !settings.pendingCommentReviews.contains(target),
                      settings.effectiveAutomationScope.permits(current, host: host, username: context.username),
                      runtimePermitsReReview(context), reReviewChecks[context]?.key == key,
                      reReviewKey(current, fingerprint: fingerprint, activeFingerprint: activeFingerprint, context: context) == key,
                      !excludedReviewers(context, key: key, discussions: liveDiscussions, authorID: user.id).contains(reviewerID),
                      let reviewer = liveReviewers.first(where: { $0.user.id == reviewerID }) else { continue }
                if reviewer.state == .unreviewed || reviewer.state == .reviewStarted {
                    settings.reReviewReceipts[receiptKey] = ReReviewReceipt(noteID: noteID, requested: true, headSHA: head)
                    settings.save()
                    continue
                }
                guard settings.reReviewReceipts[receiptKey]?.covers(noteID: noteID, headSHA: head) != true else { continue }
                if !manual {
                    guard await permitsAssistantAutomation(for: context),
                          reReviewKey(current, fingerprint: fingerprint, activeFingerprint: activeFingerprint, context: context) == key,
                          settings.automation.autoReReviewEnabled,
                          settings.effectiveAutomationScope.permits(current, host: host, username: context.username) else {
                        if isCurrent(context) { reReviewChecks[context]?.state = .unavailable }
                        notify(context, unanswered: feedback.hasUnansweredFeedback)
                        return
                    }
                }
                // Dependency and identity checks may await slow processes. Read the
                // semantic source last; reusing `current` here would miss edits made
                // while checking the CLI, even when the source SHA is unchanged.
                let finalConfiguration = settings.automation
                let finalUser = try await glab.fetchAuthenticatedUser(host: host, expectedUsername: context.username)
                async let finalMR = glab.fetchMergeRequest(projectID: request.projectID, iid: request.iid, host: host)
                async let finalThreads = glab.fetchMergeRequestDiscussions(projectID: request.projectID, iid: request.iid, host: host)
                async let finalApprovers = glab.fetchMergeRequestApproverIDs(projectID: request.projectID, iid: request.iid, host: host)
                async let finalDrafts = glab.fetchOwnDraftNoteCount(projectID: request.projectID, iid: request.iid, host: host, userID: user.id)
                let (checkedMR, checkedThreads, checkedDraftCount, checkedApprovers) = try await
                    (finalMR, finalThreads, finalDrafts, finalApprovers)
                guard settings.automaticPublicWritesAllowed, !Task.isCancelled, finalUser == user, isCurrent(context),
                      runtimePermitsReReview(context),
                      settings.automation == finalConfiguration, settings.automation.autoReReviewEnabled,
                      checkedDraftCount == 0, !settings.pendingCommentReviews.contains(target), checkedMR.isOpen,
                      settings.owns(checkedMR, userID: user.id),
                      checkedMR.webURL.isGitLabMergeRequest(host: host, iid: request.iid),
                      liveReReviewKey(checkedMR, discussions: checkedThreads, context: context) == key,
                      reReviewChecks[context]?.key == key,
                      settings.effectiveAutomationScope.permits(checkedMR, host: host, username: context.username) else { return }
                guard settings.reReviewReceipts[receiptKey]?.covers(noteID: noteID, headSHA: head) != true else { continue }
                let checkedReviewers = try await glab.fetchMergeRequestReviewers(projectID: request.projectID, iid: request.iid, host: host)
                observeCurrentReviewers(checkedReviewers, history: history, context: context)
                guard settings.automaticPublicWritesAllowed, !Task.isCancelled, isCurrent(context),
                      settings.automation == finalConfiguration, runtimePermitsReReview(context),
                      !settings.pendingCommentReviews.contains(target),
                      reReviewChecks[context]?.key == key,
                      reReviewKey(checkedMR, fingerprint: fingerprint, activeFingerprint: activeFingerprint, context: context) == key,
                      let checkedReviewer = checkedReviewers.first(where: { $0.user.id == reviewerID }),
                      !checkedApprovers.contains(reviewerID), checkedReviewer.state != .approved,
                      !excludedReviewers(context, key: key, discussions: checkedThreads, authorID: user.id).contains(reviewerID),
                      currentReviewerNoteIDs[context]?[reviewerID] != nil else { continue }
                if checkedReviewer.state == .unreviewed || checkedReviewer.state == .reviewStarted {
                    settings.reReviewReceipts[receiptKey] = ReReviewReceipt(noteID: noteID, requested: true, headSHA: head)
                    settings.save()
                    continue
                }
                settings.reReviewReceipts[receiptKey] = ReReviewReceipt(noteID: noteID, unconfirmed: true, headSHA: head)
                settings.save()
                guard settings.automaticPublicWritesAllowed else { throw CancellationError() }
                try await glab.requestReReview(of: checkedMR, userID: reviewerID, host: host) {
                    !Task.isCancelled && self.isCurrent(context) && self.settings.automaticPublicWritesAllowed
                        && self.settings.automation == finalConfiguration && self.settings.automation.autoReReviewEnabled
                        && self.runtimePermitsReReview(context)
                        && self.reReviewChecks[context]?.key == key
                        && self.reReviewKey(checkedMR, fingerprint: fingerprint, activeFingerprint: activeFingerprint, context: context) == key
                        && !self.settings.pendingCommentReviews.contains(target)
                        && self.settings.effectiveAutomationScope.permits(checkedMR, host: host, username: context.username)
                        && self.currentReviewerNoteIDs[context]?[reviewerID] != nil
                        && !self.excludedReviewers(context, key: key, discussions: checkedThreads, authorID: user.id).contains(reviewerID)
                }
                settings.reReviewReceipts[receiptKey]?.unconfirmed = false
                settings.reReviewReceipts[receiptKey]?.requested = true
                settings.save()
            } catch {
                finished = false
                reReviewChecks[context]?.state = .failed
                Log.monitor.error("Could not confirm automatic re-review: \(String(describing: error), privacy: .private)")
            }
        }
        if finished, recipients.count == pendingReviewers.count {
            reReviewChecks.removeValue(forKey: context)
        }
        notify(context, unanswered: feedback.hasUnansweredFeedback)
        if observedPublication, finished, recipients.count == pendingReviewers.count {
            settings.reReviewDraftBaselines.removeValue(forKey: target)
            settings.save()
        }
    }

    private func observeUncertainReceiptHead(_ head: String, for request: GitLabMergeRequest, context: Context,
                                             user: GitLabAuthenticatedUser) async throws -> Bool {
        let keys = settings.reReviewReceipts.compactMap { key, receipt in
            key.host == context.host && key.authorID == user.id && key.projectID == context.projectID
                && key.iid == context.iid && receipt.unconfirmed && receipt.fenceHeadSHA != head ? key : nil
        }
        guard !keys.isEmpty else { return true }

        let current = try await glab.fetchMergeRequest(projectID: context.projectID, iid: context.iid, host: context.host)
        let currentUser = try await glab.fetchAuthenticatedUser(host: context.host, expectedUsername: context.username)
        guard currentUser == user, !Task.isCancelled, isCurrent(context), runtimePermitsReReview(context),
              settings.automation.hasAutomaticActionConsent, settings.automation.autoReReviewEnabled,
              current.isOpen, settings.owns(current, userID: user.id), current.webURL == request.webURL,
              current.webURL.isGitLabMergeRequest(host: context.host, iid: context.iid),
              request.evidenceContext().binds(to: current.evidenceContext(), policy: .requestText),
              settings.effectiveAutomationScope.permits(current, host: context.host, username: context.username) else { return false }

        let unbound = keys.filter { key in
            guard let receipt = settings.reReviewReceipts[key] else { return false }
            return receipt.unconfirmed && receipt.fenceHeadSHA == nil
        }
        guard !unbound.isEmpty else { return true }
        for key in unbound { settings.reReviewReceipts[key]?.adoptedFenceHeadSHA = head }
        if settings.save() { return true }
        for key in unbound { settings.reReviewReceipts[key]?.adoptedFenceHeadSHA = nil }
        return false
    }

    private func excludedReviewers(_ context: Context, key: ReReviewKey, discussions: [GitLabMergeRequestDiscussion], authorID: Int) -> Set<Int> {
        settings.reviewParticipationPreferences.excludedIDs(host: context.host, username: context.username)
            .union(settings.reviewParticipationPreferences.botIDs(host: context.host, username: context.username))
            .union(reReviewChecks[context]?.key == key
                ? reReviewChecks[context]?.assessment?.reviewerOptOutIDs(in: discussions, authorID: authorID) ?? [] : [])
    }

    private func observeCurrentReviewers(_ reviewers: [GitLabMergeRequestReviewer], history: MergeRequestReviewHistory, context: Context) {
        guard isCurrent(context), !Task.isCancelled else { return }
        let notes = reviewers.reduce(into: [Int: Int]()) { notes, reviewer in
            let id = reviewer.user.id
            notes[id] = max(history.activities[id]?.noteID ?? 0, 1)
        }
        guard currentReviewerNoteIDs[context] != notes else { return }
        currentReviewerNoteIDs[context] = notes
        notify(context)
    }
}
