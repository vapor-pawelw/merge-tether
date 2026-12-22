import Foundation
import Observation

/// Display-only confirmed state. Execution must continue to use live policy and GitLab evidence.
@MainActor @Observable
final class BoardAttentionPresenter {
    struct RowState {
        let row: MergeRequestBoardSnapshot.Row
        var confirmationBusy = false
        var conflictProcessing = false
        var pipelineProcessing = false
    }
    struct RefreshState {
        var catalogLoading = false
        var catalogReadFailed = false
        var providerChecking = false
        var reviewingVerifying = false
        var workflowReadFailed = false
        var needsAIAssessment = false
        var aiOriginReadFailed = false
    }

    // Keep fresh retry evidence without invalidating the board for each intermediate read.
    @ObservationIgnored private var confirmedAttention = ConfirmedAttentionSnapshot()
    private var account: GitLabAccountSession?
    private var snapshot = UserAttentionSnapshot.empty
    private var displayedActions: [String: MRHumanAction.Display] = [:]

    func updateAttention(_ input: ConfirmedAttentionSnapshot.Input) {
        confirmedAttention.update(input)
        if account != input.account { account = input.account }
        if snapshot != confirmedAttention.snapshot { snapshot = confirmedAttention.snapshot }
        let actions = confirmedAttention.humanActions.mapValues(\.display)
        if displayedActions != actions { displayedActions = actions }
    }

    func userAttention(account: GitLabAccountSession?) -> UserAttentionSnapshot {
        account != nil && self.account == account ? snapshot : .empty
    }

    func confirmedHumanAction(key: String?, account: GitLabAccountSession?) -> MRHumanAction? {
        guard account != nil, self.account == account, let key, displayedActions[key] != nil else { return nil }
        return confirmedAttention.humanActions[key]
    }

    static func isExecuting(_ state: RowState) -> Bool {
        state.row.latestJob?.operationalExecution?.state.isActive == true || state.confirmationBusy
            || state.conflictProcessing || state.pipelineProcessing
    }

    static func attentionRefreshFailed(row state: RowState, refresh: RefreshState) -> Bool {
        !attentionRefreshFailures(row: state, refresh: refresh).isEmpty
    }

    /// Every read that could not confirm this row, in display order, so the card can name what failed.
    static func attentionRefreshFailures(row state: RowState, refresh: RefreshState) -> [RefreshFailure] {
        let row = state.row
        guard !isExecuting(state), !row.hasIndependentStoppedWork else { return [] }
        var failures: [RefreshFailure] = []
        if let feedback = row.presented.authorFeedbackStatus, feedback.isReadOnlyFailure {
            failures.append(.init(check: .reviewerFeedback, cause: feedback.failureCause, detail: feedback.failureReason))
        }
        if row.item.draftProofRecoveryReadFailure { failures.append(.init(check: .replyDrafts)) }
        if refresh.workflowReadFailed { failures.append(.init(check: .workflow)) }
        if !row.item.drafts.isEmpty,
           refresh.needsAIAssessment, refresh.aiOriginReadFailed { failures.append(.init(check: .commentOrigin)) }
        // A failed catalog cannot confirm a replacement projection for any of its rows.
        if refresh.catalogReadFailed { failures.append(.init(check: .mergeRequests)) }
        return failures
    }

    static func isRecheckingAttention(row state: RowState, refresh: RefreshState) -> Bool {
        guard !isExecuting(state) else { return false }
        let item = state.row.presented
        return refresh.catalogLoading || refresh.providerChecking || item.aiOriginChecking || item.draftProofRecoveryChecking
            || item.authorFeedbackStatus?.phase == .checking || item.reReviewReadiness == .checking
            || (!item.isAuthored && refresh.reviewingVerifying)
    }
    struct PresentedRow {
        let row: MergeRequestBoardSnapshot.Row
        let item: MergeRequestAttentionMonitor.ItemPresentation
        let confirmationState: MergeRequestAttentionMonitor.ConfirmationState?
        let busy: Bool
        let automaticDraftIDs: Set<Int>
        let checking: Bool
        let automaticIntentIDs: Set<UUID>
    }
    struct ProjectionInput {
        let account: GitLabAccountSession?
        let host: String
        let username: String
        let rows: [PresentedRow]
        let proposals: [MergeRequestBoardSnapshot.Proposal]
        let otherTodos: [Todo]
        let inboxLoading: Bool
        let assessingMentionNoteIDs: Set<Int>
        let assistantReady: Bool
        let assistantPreparing: Bool
    }

    /// Policy and freshness are already evaluated by the coordinator; this only composes display values.
    static func project(_ input: ProjectionInput) -> ConfirmedAttentionSnapshot.Input {
        var candidates: [UserAttentionSnapshot.Candidate] = []
        var checkingIDs: Set<String> = []
        var humanActions: [String: MRHumanAction] = [:]
        func key(_ project: Int, _ iid: Int) -> String { "\(input.host)/\(input.username)/mr/\(project)/\(iid)" }
        func eventToken(_ todo: Todo) -> String {
            "\(todo.id):\(todo.updatedAt?.timeIntervalSince1970 ?? todo.createdAt.timeIntervalSince1970):" + UserAttentionSnapshot.digest(todo.body + todo.displayTitle)
        }
        for presented in input.rows {
            let row = presented.row
            let item = presented.item
            let state = presented.confirmationState
            let automaticDrafts = presented.automaticDraftIDs
            var actions: [UserAttentionSnapshot.Action] = []
            func add(_ reason: UserAttentionSnapshot.Reason, _ token: String, automatic: Bool = false) {
                actions.append(.init(reason: reason, token: token, automatic: automatic))
            }
            if row.waitsForAssignmentClaim { add(.assignmentClaim, "awaiting-claim") }
            let drafts = item.drafts.filter { !automaticDrafts.contains($0.id ?? -1) }
            for draft in drafts { add(.drafts, "\(draft.id ?? -1):" + UserAttentionSnapshot.digest(draft.note ?? "")) }
            if row.item.requiresCommentReview, row.item.drafts.isEmpty {
                add(.reviewConfirmation, "comment-review:" + (row.item.commentReviewSnapshot?.discussionFingerprint ?? "unchecked"))
            }
            if row.evidenceMatchesCatalogContext, let blocker = row.item.reviewingAssessment?.approvalBlocker {
                add(.approval, "post-approval:" + (item.mergeRequest?.sha ?? "") + UserAttentionSnapshot.digest(blocker.detail))
            } else if (item.canApprove && !item.approvalWaitingForReadiness) || (item.autoApproveReady && !input.assistantPreparing) {
                add(.approval, item.mergeRequest?.sha ?? "approval")
            }
            if item.needsPipelineHandoff { add(.pipelineHandoff, String(item.mergeRequest?.headPipeline?.id ?? 0)) }
            if item.failedPipeline && !item.needsPipelineHandoff && !row.clearedPipelineFailure {
                let currentID = row.evidenceMatchesCatalogContext ? row.currentPipelineRequest?.headPipeline?.id : nil
                add(.pipeline, String(currentID ?? item.mergeRequest?.headPipeline?.id ?? 0))
            }
            if item.hasConflict { add(.conflict, item.mergeRequest?.sha ?? "conflict") }
            if item.needsMerge { add(.merge, item.mergeRequest?.sha ?? "merge") }
            for note in item.feedback { add(.discussion, "\(note.id ?? 0):" + UserAttentionSnapshot.digest(note.body ?? "")) }
            if item.needsDiscussion && item.feedback.isEmpty { add(.discussion, item.reReviewFingerprint ?? "open-discussions") }
            if item.needsChanges { add(.discussion, "changes-requested") }
            if let feedback = row.presented.authorFeedbackStatus, feedback.needsAttention {
                if feedback.phase == .failed { add(.failedWork, "author-feedback:" + feedback.fingerprint) }
                if row.evidenceMatchesCatalogContext, row.item.isAuthored,
                   let request = row.item.mergeRequest, request.isOwned(by: input.username, includingAssignee: true),
                   request.webURL.isGitLabMergeRequest(host: input.host, iid: request.iid),
                   feedback.head == request.sha, feedback.semanticContextFingerprint == request.semanticContextFingerprint,
                   feedback.fingerprint == row.item.observedDiscussionFingerprint {
                    for rootID in feedback.replyNoteIDs {
                        add(.discussion, "author-reply:\(rootID):" + feedback.fingerprint)
                    }
                    for question in feedback.codeReviewRequests {
                        add(.discussion, "feedback-question:\(question.sourceNoteID):" + UserAttentionSnapshot.digest(question.question))
                    }
                }
                for finding in feedback.findings where [.needsChanges, .needsVerification].contains(finding.state) {
                    add(.discussion, "\(finding.id):" + UserAttentionSnapshot.digest(finding.reason ?? ""))
                }
            }
            if item.requiresDiscussionRecheck && item.reReviewReadiness != .checking { add(.review, item.mergeRequest?.sha ?? "recheck") }
            if item.canConfirmReReview || item.reReviewUnconfirmed { add(.reviewConfirmation, item.reReviewFingerprint ?? "confirm") }
            switch item.reReviewReadiness {
            case .manual, .unavailable, .failed: add(.reviewConfirmation, "verification-needs-input")
            case .blocked(let blockers), .uncertain(let blockers):
                for blocker in blockers { add(.discussion, "\(blocker.noteID):" + UserAttentionSnapshot.digest(blocker.reason)) }
            default: break
            }
            if state == .failed || state == .changed { add(.failedWork, "confirmation-\(String(describing: state))") }
            if let job = row.latestJob, let execution = job.operationalExecution,
               row.stoppedJobNeedsAttention, [.failed, .blocked, .interrupted].contains(execution.state),
               !row.intents.contains(where: { $0.jobID == job.id && $0.state == .completed }) {
                add(.failedWork, job.id.uuidString + ":" + execution.state.rawValue)
            }
            for intent in row.attentionIntents where intent.state == .pending || intent.state == .failed {
                if intent.state == .failed {
                    add(.failedWork, intent.id.uuidString + ":" + (intent.jobID?.uuidString ?? "") + ":" + UserAttentionSnapshot.digest(intent.error ?? ""))
                } else {
                    let automatic = presented.automaticIntentIDs.contains(intent.id)
                    if intent.sourceEvents.isEmpty { add(.review, intent.id.uuidString, automatic: automatic) }
                    for event in intent.sourceEvents {
                        add(.review, "\(event.id):\(event.updatedAt?.timeIntervalSince1970 ?? event.createdAt.timeIntervalSince1970)", automatic: automatic)
                    }
                }
            }
            let id = key(row.id.projectID, row.id.iid)
            let candidate = UserAttentionSnapshot.Candidate(id: id, title: row.displayTitle,
                subtitle: row.displayURL.gitLabProjectPath, actions: actions,
                working: presented.busy && !row.waitsForAssignmentClaim)
            candidates.append(candidate)
            if presented.checking && !row.waitsForAssignmentClaim { checkingIDs.insert(id) }
            if candidate.requiresAttention {
                var confirmedRow = row
                var presentation = row.presented
                presentation.humanActionRequired = true
                confirmedRow.attentionPresentation = presentation
                humanActions[id] = MRHumanAction(row: confirmedRow, assistantReady: input.assistantReady,
                    confirmationState: state, automaticallyPublishedDraftIDs: automaticDrafts)
            }
        }
        for proposal in input.proposals {
            let id = key(proposal.target.projectID, proposal.target.iid ?? 0)
            if input.inboxLoading { checkingIDs.insert(id) }
            let tokens = proposal.todos.map(eventToken)
            let actions = tokens.isEmpty ? [UserAttentionSnapshot.Action(reason: .proposal, token: "adopt")]
                : tokens.map { UserAttentionSnapshot.Action(reason: .proposal, token: $0) }
            candidates.append(.init(id: id,
                title: proposal.title, subtitle: proposal.url.gitLabProjectPath, actions: actions))
        }
        for todo in input.otherTodos {
            let id = todo.targetType == .mergeRequest && todo.target.iid != nil
                ? key(todo.project.id, todo.target.iid!) : "\(input.host)/\(input.username)/todo/\(todo.id)"
            if input.inboxLoading || todo.linkedNoteID.map({ input.assessingMentionNoteIDs.contains($0) }) == true { checkingIDs.insert(id) }
            candidates.append(.init(id: id, title: todo.displayTitle, subtitle: todo.project.pathWithNamespace,
                actions: [.init(reason: .otherEvent, token: eventToken(todo))]))
        }
        return .init(account: input.account, candidates: candidates,
            checkingIDs: checkingIDs, humanActions: humanActions)
    }
}
