import Foundation
import MergeTetherRemote

enum MergeRequestFinishedState: String, Codable, Error {
    case merged, closed

    init?(_ request: GitLabMergeRequest?) {
        guard let state = request?.state else { return nil }
        self.init(rawValue: state.rawValue)
    }

    var badge: LocalizedStringResource { self == .merged ? .MRLifecycle.merged : .MRLifecycle.closed }
    var status: LocalizedStringResource { self == .merged ? .MRLifecycle.mergedStatus : .MRLifecycle.closedStatus }
}

/// The visible text and attention treatment shared by the Mac card and phone snapshot.
@MainActor
struct MRCardPresentation {
    struct Chip: Codable, Equatable, Sendable {
        let title: LocalizedStringResource
        let symbol: String
        var timelineElement: RemoteCardStepStyle.Element?
        var timelineFailure: RemoteCardStepStyle.PreviousFailure?
    }

    enum BoardStatus: Codable, Equatable, Sendable {
        case working(message: MRCardMessage, started: Date?, effect: MRActionEffect?, detail: MRCardMessage?)
        case refreshFailure([RefreshFailure])
        case waiting(otherRequirements: [LocalizedStringResource], people: MRCardPeople?)
        case people(MRCardPeople)
        case neutral(LocalizedStringResource)
    }
    enum MergeStage: String, Codable, Equatable, Sendable {
        case merging, inTrain, queued

        var title: LocalizedStringResource {
            switch self {
            case .merging: .AutomationProgress.progressMerging
            case .inTrain: .MergeActions.mergeActionsInTrain
            case .queued: .MergeActions.mergeActionsQueued
            }
        }

        var submission: MergeSubmissionState? {
            switch self {
            case .merging: nil
            case .inTrain: .inTrain
            case .queued: .queued
            }
        }
    }

    struct ConfirmationOffers {
        let publishableDraftIDs: [Int]
        let approve: Bool
        let confirmReReview: Bool
        let finishCommentReview: Bool

        init(evidence: MergeRequestAttentionMonitor.Item, offersPublishShortcut: Bool,
             contextMatches: Bool = true, blocked: Bool = false) {
            // A phone command needs a head-bound list of draft IDs.
            let canBindDrafts = evidence.mergeRequest?.sha != nil && !evidence.requiresDiscussionRecheck
                && evidence.drafts.allSatisfy { $0.id != nil && AutomaticPublicationPolicy.safeForAutomaticPublication($0) }
            publishableDraftIDs = offersPublishShortcut && contextMatches && !blocked && canBindDrafts
                ? evidence.publishAllDrafts.compactMap(\.id) : []
            approve = contextMatches && !blocked && evidence.canApprove
            confirmReReview = contextMatches && !blocked && evidence.canConfirmReReview
            finishCommentReview = !blocked && evidence.canFinishCommentReview
        }
    }

    enum CardActivity {
        enum Work { case confirmation, assistantJob, merging, pipeline, conflict, automaticReview, reviewResult, reviewStatus }

        struct ReadCheck {
            let refresh: Bool
            enum Visibility { case shown, quiet, supersededByWork }
            let visibility: Visibility
            let busy: Bool
            let reconciliation: Bool

            var isActive: Bool { refresh || busy || reconciliation }
            var isQuiet: Bool { visibility == .quiet && (refresh || busy) }
            var showsWork: Bool { busy || reconciliation || (refresh && visibility == .shown) }
        }

        case finished
        case working(Work, busy: Bool, blocksActions: Bool = true)
        case waitingOnCLI(AssistantCLIHealthIssue.Kind, ReadCheck, hasActiveJob: Bool)
        case readCheck(ReadCheck, hasActiveJob: Bool)
        case blockedByJob
        case idle

        var busy: Bool {
            switch self {
            case .working(_, let busy, _): busy
            case .waitingOnCLI(_, let check, _), .readCheck(let check, _): check.busy
            default: false
            }
        }

        var quietReadCheck: Bool {
            switch self {
            case .waitingOnCLI(_, let check, _), .readCheck(let check, _): check.isQuiet
            default: false
            }
        }

        var working: Bool {
            switch self {
            case .working: true
            case .readCheck(let check, _): check.showsWork
            default: false
            }
        }

        var actionsBlocked: Bool {
            switch self {
            case .finished, .blockedByJob: true
            case .working(_, _, let blocksActions): blocksActions
            case .waitingOnCLI(_, let check, let queued), .readCheck(let check, let queued):
                check.refresh || check.busy || queued
            case .idle: false
            }
        }
    }

    let row: MergeRequestBoardSnapshot.Row
    let preservedHumanAction: MRHumanAction?
    let isRefreshingAttention: Bool
    let showsReadProgress: Bool
    let refreshFailures: [RefreshFailure]
    let retryMessages: [MRCardMessage]
    var retryNotices: [String] { retryMessages.map(\.rendered) }
    var refreshFailed: Bool { !refreshFailures.isEmpty }
    /// Names the failed check inline; several failures collapse to a count with details on hover.
    var refreshFailureLabel: String? { RefreshFailure.label(refreshFailures) }
    var refreshFailureHelp: String? { RefreshFailure.help(refreshFailures) }
    let reviewingContext: ReviewingContext
    let allowsRemoval: Bool
    let assistantReady: Bool
    let assistant: AutomationAssistant
    let confirmationState: MergeRequestAttentionMonitor.ConfirmationState?
    let automaticallyPublishedDraftIDs: Set<Int>
    let automaticConflictProgress: Bool
    let conflictReceipts: Set<MergeConflictReceipt>
    let automaticPipelineProgress: Bool
    let automaticMergeProgress: Bool
    let mergeControls: MRManualMergePresentation
    let confirmedSubmission: MergeSubmissionState?
    let mergeStage: MergeStage?
    let showsReviewAlongsideMerge: Bool
    let cardActivity: CardActivity
    let timelinePolicy: TimelinePolicy
    let timelineReviewReasons: [ReviewLaunchReason]
    private(set) var reviewTimeline: ReviewTimelineContext?
    private(set) var activeReviewScope: ActiveReviewScope?
    private(set) var scheduledRetry: AssistantAutomaticRetryPolicy.Plan?
    private let workerStartedAt: Date?
    let automaticMergePolicyHold: LocalizedStringResource?
    private var item: MergeRequestAttentionMonitor.ItemPresentation { row.presented }
    private var finishedState: MergeRequestFinishedState? { .init(row.displayRequest) }

    init(row: MergeRequestBoardSnapshot.Row, reviewingContext: ReviewingContext,
         allowsRemoval: Bool, assistantReady: Bool,
         confirmationState: MergeRequestAttentionMonitor.ConfirmationState? = nil,
         automaticallyPublishedDraftIDs: Set<Int> = [], automaticConflictProgress: Bool = false,
         automaticPipelineProgress: Bool = false, conflictReceipts: Set<MergeConflictReceipt> = [],
         preservedHumanAction: MRHumanAction? = nil, isRefreshingAttention: Bool = false, refreshFailures: [RefreshFailure] = [],
         showsReadProgress: Bool = true, automaticMergeProgress: Bool = false,
         cliHoldKind: AssistantCLIHealthIssue.Kind? = nil, assistant: AutomationAssistant = .codex,
         mergeStatus: AuthoredMergeRequestStatus? = nil, showsAutomaticMergePolicyHold: Bool = true,
         hasCurrentMergeCatalog: Bool = true, workerStartedAt: Date? = nil, retryMessages: [MRCardMessage] = [],
         timelinePolicy: TimelinePolicy? = nil, workflows: [MergeWorkflowActivityEntry] = [],
         activeReviewScope: ActiveReviewScope? = nil) {
        self.row = row; self.reviewingContext = reviewingContext; self.allowsRemoval = allowsRemoval
        self.timelinePolicy = timelinePolicy ?? .init(enabled: !row.isDraft)
        if let job = row.latestJob, job.operationalExecution?.state.isActive == true {
            timelineReviewReasons = job.reviewReasons(workflows: workflows, intents: row.intents)
            if let request = row.displayRequest, let head = request.sha, job.expectedHeadSHA == head,
               job.key.work.projectID == request.projectID, job.key.work.iid == request.iid,
               job.mergeRequestURL == row.displayURL {
                if job.reviewTimeline?.head == head { reviewTimeline = job.reviewTimeline }
                if job.operationalExecution?.state == .running, activeReviewScope?.head == head {
                    self.activeReviewScope = activeReviewScope
                }
            }
        } else {
            timelineReviewReasons = reviewingContext.reviewReasons
            if let head = row.displayRequest?.sha, reviewingContext.queuedReviewTimeline?.head == head {
                reviewTimeline = reviewingContext.queuedReviewTimeline
            }
        }
        self.preservedHumanAction = preservedHumanAction; self.isRefreshingAttention = isRefreshingAttention
        self.refreshFailures = refreshFailures
        if MergeRequestFinishedState(row.displayRequest) == nil {
            let item = row.presented
            var notices = retryMessages
            if let feedback = item.authorFeedbackStatus, feedback.phase == .failed, let retryAt = feedback.readRetryAt {
                let failure = RefreshFailure(check: .reviewerFeedback, cause: feedback.failureCause)
                notices.append(.retry(.refreshFailure(failure), attempts: ReadOnlyAssessmentRetry.maximumAttempts, at: retryAt))
            }
            notices.append(contentsOf: [item.draftProofRecoveryRetryMessage, item.reReviewRetryMessage].compactMap { $0 })
            self.retryMessages = notices
        } else {
            self.retryMessages = []
        }
        self.showsReadProgress = showsReadProgress
        self.automaticMergeProgress = automaticMergeProgress
        let controls = MRManualMergePresentation(item: row.item, candidate: mergeStatus,
            evidenceMatchesCatalogContext: row.evidenceMatchesCatalogContext, hasCurrentCatalog: hasCurrentMergeCatalog)
        self.mergeControls = controls
        self.confirmedSubmission = controls.status?.displayedSubmissionState
        mergeStage = Self.mergeStage(for: row, submission: confirmedSubmission, merging: automaticMergeProgress)
        // A queue belongs to the whole request. It says nothing about this reviewer's progress.
        showsReviewAlongsideMerge = allowsRemoval && !row.item.isAuthored && !reviewingContext.hasCurrentViewerApproval
            && (mergeStage == .queued || mergeStage == .inTrain)
        self.automaticMergePolicyHold = showsAutomaticMergePolicyHold ? controls.status?.automaticMergePolicyHold : nil
        self.assistant = assistant
        self.assistantReady = assistantReady; self.confirmationState = confirmationState
        self.automaticallyPublishedDraftIDs = automaticallyPublishedDraftIDs
        self.automaticConflictProgress = automaticConflictProgress
        self.automaticPipelineProgress = automaticPipelineProgress
        self.conflictReceipts = conflictReceipts
        self.workerStartedAt = workerStartedAt
        let activity = Self.activity(for: row, reviewing: reviewingContext, allowsRemoval: allowsRemoval,
            confirmation: confirmationState, merging: automaticMergeProgress, pipeline: automaticPipelineProgress,
            conflict: automaticConflictProgress, isRefreshing: isRefreshingAttention, showsReadProgress: showsReadProgress,
            cliHold: cliHoldKind)
        // A quiet refresh normally keeps the last status. A review completed after that
        // read makes its "Review required" message stale until the next observation.
        if case .readCheck(let read, false) = activity, read.refresh, !read.busy, !read.reconciliation,
           allowsRemoval, refreshFailures.isEmpty {
            if reviewingContext.nextStep == .runReview, reviewingContext.status == .reviewNeeded, Self.reviewFinishedAfterRead(row) {
                cardActivity = .working(.reviewResult, busy: true)
            } else if showsReviewAlongsideMerge, !row.needsAttention, !row.hasIndependentStoppedWork, !row.waitsForAssignmentClaim,
                      !row.evidenceMatchesCatalogContext || reviewingContext.status == .activityUnknown {
                cardActivity = .working(.reviewStatus, busy: true)
            } else {
                cardActivity = activity
            }
        } else {
            cardActivity = activity
        }
    }

    init(row: MergeRequestBoardSnapshot.Row, monitor: TodoMonitorService, allowsRemoval: Bool) {
        let input = monitor.boardRowInput(for: row)
        self.init(row: row, monitor: monitor, allowsRemoval: allowsRemoval, input: input)
    }

    init(row: MergeRequestBoardSnapshot.Row, monitor: TodoMonitorService, allowsRemoval: Bool,
         input: MRBoardProjector.RowInput) {
        let ready = input.assistantReady
        let target = monitor.scopeTarget(projectID: row.id.projectID, iid: row.id.iid, url: row.item.url)
        let automatic = row.evidenceMatchesCatalogContext ? target.map {
            row.item.draftIDsHandledAutomatically(automation: input.automation, target: $0,
                assistantPreparing: ready || input.assistantChecking,
                publicationPolicy: monitor.settings.publicationPolicy(for: $0))
        } ?? [] : []
        let mergeStatus: AuthoredMergeRequestStatus?
        if monitor.authoredMergeRequests.hasSyncedCurrentCatalog, row.evidenceMatchesCatalogContext {
            mergeStatus = MRManualMergePresentation.candidate(for: row.item, in: monitor.authoredMergeRequests.requests)
        } else {
            mergeStatus = nil
        }
        let showsAutomaticMergePolicyHold = if let target, let request = row.displayRequest, mergeStatus?.automaticMergePolicyHold != nil {
            monitor.settings.permitsAutomaticAction(.merge, for: request, target: target)
        } else { false }
        var retries: [MRCardMessage] = []
        if let target, monitor.automaticRetryCoordinator?.exhaustedTargets.contains(target) == true {
            retries.append(.localized(.AssistantRetry.assistantRetryExhausted(AssistantAutomaticRetryPolicy.maximumRetries)))
        }
        if input.workflowReadFailed {
            retries.append(.retry(.localized(RefreshFailure.Check.workflow.title), attempts: nil, at: nil))
        }
        if input.aiOriginReadFailed, input.publicationRequiresAI ?? input.automation.needsAIAssessment {
            retries.append(.joined([.retry(.localized(RefreshFailure.Check.commentOrigin.title),
                attempts: ReadOnlyAssessmentRetry.maximumAttempts, at: nil), .localized(.AssistantRetry.assistantRetryAfterCooldown)], .space))
        }
        if let approval = monitor.attention.approvalRetryMessage(for: row.item) { retries.append(approval) }
        if let feedback = monitor.feedbackRetryMessage(for: row.item) { retries.append(feedback) }
        let reviewing = MRBoardProjector.reviewingContext(for: row, input: input)
        let currentJob = row.latestJob.flatMap { job in
            job.key.automationTarget == target && (job.accountUserID == nil || job.accountUserID == monitor.glab.authenticatedUserID)
                ? job : nil
        }
        self.init(row: row, reviewingContext: reviewing, allowsRemoval: allowsRemoval,
            assistantReady: ready, confirmationState: monitor.attention.confirmationStates[row.id],
            automaticallyPublishedDraftIDs: automatic,
            automaticConflictProgress: input.conflictProcessing,
            automaticPipelineProgress: input.pipelineProcessing,
            conflictReceipts: monitor.settings.conflictReceipts,
            preservedHumanAction: monitor.confirmedHumanAction(for: row),
            isRefreshingAttention: MRBoardProjector.isRecheckingAttention(for: row, input: input, reviewing: reviewing),
            refreshFailures: MRBoardProjector.attentionRefreshFailures(for: row, input: input),
            showsReadProgress: monitor.showsRefreshProgress(for: row.id),
            automaticMergeProgress: row.displayRequest.map { monitor.authoredMergeRequests.isMerging($0) } ?? false,
            cliHoldKind: MREffectivePolicyPresentation.cliHold(for: row, monitor: monitor),
            assistant: input.automation.assistant, mergeStatus: mergeStatus,
            showsAutomaticMergePolicyHold: showsAutomaticMergePolicyHold,
            hasCurrentMergeCatalog: monitor.authoredMergeRequests.hasSyncedCurrentCatalog,
            workerStartedAt: row.latestJob?.progressStartedAt(processStarts: monitor.settings.assistantProcessStarts), retryMessages: retries,
            timelinePolicy: .init(row: row, target: target, settings: monitor.settings,
                                  viewerID: monitor.glab.authenticatedUserID), workflows: input.workflowEntries,
            activeReviewScope: currentJob.flatMap { monitor.settings.activeReviewScopes[$0.id] })
        if currentJob == nil && row.latestJob?.operationalExecution?.state.isActive == true {
            reviewTimeline = nil
        }
        if let job = currentJob, row.stoppedJobNeedsAttention {
            scheduledRetry = monitor.automaticRetryCoordinator?.scheduledPlan(for: job)
        }
    }

    private static func mergeStage(for row: MergeRequestBoardSnapshot.Row, submission: MergeSubmissionState?,
                                   merging: Bool) -> MergeStage? {
        guard let request = row.displayRequest, request.isOpen, !row.isDraft else { return nil }
        if merging { return .merging }
        switch submission ?? (request.hasQueuedMerge ? .queued : .none) {
        case .inTrain: return .inTrain
        case .queued: return .queued
        default: return nil
        }
    }

    var showsMergeProgress: Bool {
        mergeStage == .merging && row.latestJob?.execution?.state.isActive != true
            && progressTitle == .AutomationProgress.progressMerging
    }

    var busy: Bool { cardActivity.busy }
    private var quietReadCheck: Bool { cardActivity.quietReadCheck }
    var working: Bool { cardActivity.working }
    var actionsBlocked: Bool { cardActivity.actionsBlocked }

    private var waitingOnCLI: Bool {
        if case .waitingOnCLI = cardActivity { return true }
        return false
    }

    static func completedJob(for row: MergeRequestBoardSnapshot.Row) -> AssistantAutomationRunner.Handoff? {
        guard let job = row.latestJob, job.operationalExecution?.state == .succeeded,
              let request = row.displayRequest, let head = request.sha, !head.isEmpty,
              job.expectedHeadSHA == head, job.mergeRequestURL == request.webURL,
              job.key.work.projectID == row.id.projectID, job.key.work.iid == row.id.iid,
              request.webURL.isGitLabMergeRequest(host: job.key.work.host, iid: row.id.iid) else { return nil }
        return job
    }

    private static func reviewFinishedAfterRead(_ row: MergeRequestBoardSnapshot.Row) -> Bool {
        guard row.evidenceMatchesCatalogContext, !row.item.isAuthored, !row.needsAttention,
              !row.waitsForReviewStart, !row.hasIndependentStoppedWork, row.presented.reviewingProgress == .needsReview,
              let read = row.item.discussionReadStartedAt, let job = completedJob(for: row),
              let finished = job.execution?.finishedAt, read < finished else { return false }
        return AssistantAutomationRunner.recordsReviewVerdict(for: job)
    }

    private static func activity(for row: MergeRequestBoardSnapshot.Row, reviewing: ReviewingContext,
                                 allowsRemoval: Bool, confirmation: MergeRequestAttentionMonitor.ConfirmationState?,
                                 merging: Bool, pipeline: Bool, conflict: Bool, isRefreshing: Bool,
                                 showsReadProgress: Bool, cliHold: AssistantCLIHealthIssue.Kind?) -> CardActivity {
        guard MergeRequestFinishedState(row.displayRequest) == nil else { return .finished }
        if confirmation?.isBusy == true { return .working(.confirmation, busy: true) }
        if merging { return .working(.merging, busy: true) }
        if pipeline { return .working(.pipeline, busy: true) }

        let item = row.presented
        let execution = row.latestJob?.execution?.state
        let activeJob = execution?.isActive == true
        let recovering = item.draftProofRecoveryChecking || row.isCheckingReadOnlyReconciliation
        let recoveryWaitsForHuman = recovering && row.hasIndependentStoppedWork
        let checkingFeedback = item.authorFeedbackStatus?.phase == .checking
        let reviewingAutomatically = !recoveryWaitsForHuman && allowsRemoval && reviewing.isAutomaticProcessing
        let busy = (!recoveryWaitsForHuman && (checkingFeedback || item.draftProofRecoveryChecking))
            || item.reReviewReadiness == .checking || item.aiOriginChecking || reviewingAutomatically
        let operationalJob = row.latestJob?.operationalExecution?.state.isActive == true
        let startsReview = !recoveryWaitsForHuman && allowsRemoval && reviewing.nextStep == .automaticReview
        let visibility: CardActivity.ReadCheck.Visibility = operationalJob || startsReview ? .supersededByWork
            : showsReadProgress ? .shown : .quiet
        let reads = CardActivity.ReadCheck(refresh: isRefreshing, visibility: visibility, busy: busy,
            reconciliation: item.draftProofRecoveryChecking || checkingFeedback
                || row.attentionIntents.contains(where: \.isAwaitingFollowUpVerification))
        if conflict { return .working(.conflict, busy: busy || !activeJob) }

        if let cliHold, execution != .running, execution == .queued
            || (allowsRemoval && [.runReview, .automaticReview, .verifying, .setupAgent].contains(reviewing.nextStep))
            || row.attentionIntents.contains(where: { ($0.kind == .review || $0.kind == .followUp) && $0.state == .pending }) {
            return .waitingOnCLI(cliHold, reads, hasActiveJob: activeJob)
        }
        let blocksActions = activeJob || isRefreshing || busy
        if operationalJob {
            return .working(.assistantJob, busy: busy, blocksActions: blocksActions)
        }
        if startsReview {
            return .working(.automaticReview, busy: busy, blocksActions: blocksActions)
        }
        if reads.isActive { return .readCheck(reads, hasActiveJob: activeJob) }
        return activeJob ? .blockedByJob : .idle
    }
    private var checkingFollowUp: Bool {
        item.authorFeedbackStatus?.phase == .checking || row.attentionIntents.contains(where: \.isAwaitingFollowUpVerification)
    }
    private var activeJob: AssistantAutomationRunner.Handoff? {
        guard let job = row.latestJob, job.operationalExecution?.state.isActive == true else { return nil }
        return job
    }
    var activityStartedAt: Date? {
        guard working, !showsMergeProgress, activeJob?.operationalExecution?.state == .running else { return nil }
        return workerStartedAt
    }
    func reviewLaunchReason(workflows: [MergeWorkflowActivityEntry], intents: [MRTodoIntent]) -> String? {
        reviewLaunchMessage(workflows: workflows, intents: intents)?.rendered
    }

    func reviewLaunchMessage(workflows: [MergeWorkflowActivityEntry], intents: [MRTodoIntent]) -> MRCardMessage? {
        guard working else { return nil }
        if let job = activeJob {
            let reasons = job.reviewReasons(workflows: workflows, intents: intents)
            return reasons.isEmpty ? nil : .reviewReasons(reasons)
        }
        guard case .working(.automaticReview, _, _) = cardActivity else { return nil }
        if case .drafts = reviewingContext.status { return nil }
        let reasons = reviewingContext.reviewReasons
        return .reviewReasons(reasons.isEmpty ? [.reasonUnavailable] : reasons)
    }
    var reviewActionReason: String? { reviewActionMessage?.rendered }
    var reviewActionMessage: MRCardMessage? {
        guard !working, finishedState == nil else { return nil }
        if let intent = humanAction?.retryIntent {
            let reasons = intent.reviewLaunchReasons
            return reasons.isEmpty ? nil : .reviewReasons(reasons)
        }
        guard humanAction == nil, allowsRemoval,
              reviewingContext.postApproval == .unverified || (assistantReady && reviewingContext.nextStep == .runReview) else { return nil }
        let reasons = reviewingContext.reviewReasons
        return reasons.isEmpty ? nil : .reviewReasons(reasons)
    }
    private var preservesConfirmedAttention: Bool {
        (isRefreshingAttention || refreshFailed) && row.needsAttention && preservedHumanAction != nil
            && row.latestJob?.operationalExecution?.state.isActive != true
            && confirmationState?.isBusy != true
            && !automaticConflictProgress && !automaticPipelineProgress && !automaticMergeProgress
    }
    var humanAction: MRHumanAction? {
        guard finishedState == nil else { return nil }
        if preservesConfirmedAttention { return preservedHumanAction }
        guard row.needsAttention, !busy,
              !(allowsRemoval && reviewingContext.nextStep == .setupAgent && !item.requiresCommentReview) else { return nil }
        return MRHumanAction(row: row, assistantReady: assistantReady, confirmationState: confirmationState,
                             automaticallyPublishedDraftIDs: automaticallyPublishedDraftIDs,
                             automaticMergePolicyHold: automaticMergePolicyHold)
    }
    var draftPublicationShortcut: MRHumanAction.DraftPublicationShortcut? {
        humanAction?.draftPublicationShortcut(for: item.drafts)
    }

    func pendingDrafts(for style: RemoteCardStepStyle?) -> MRPendingDraftsSummary? {
        guard finishedState == nil, !working else { return nil }
        return .init(item: row.item, countAlreadyShown: displayedDraftCount(for: style))
    }

    func displayedDraftCount(for style: RemoteCardStepStyle?) -> Int? {
        let human = humanAction
        if human?.kind == .verificationFailure, style?.replaces.contains(.attention) == true {
            return item.draftCount
        }
        return human?.draftCountInMessage
    }

    var confirmationOffers: ConfirmationOffers {
        .init(evidence: row.item, offersPublishShortcut: draftPublicationShortcut == .publishAll,
            contextMatches: row.evidenceMatchesCatalogContext, blocked: actionsBlocked)
    }

    var assignmentClaimRequest: GitLabMergeRequest? {
        guard row.waitsForAssignmentClaim, let request = row.displayRequest, request.isOpen else { return nil }
        return request
    }

    var assignmentClaimConfirmation: Chip? {
        guard row.assignmentClaimState == .confirmed else { return nil }
        return .init(title: .Board.boardAssignmentClaimConfirmed, symbol: "person.crop.circle.badge.checkmark")
    }

    /// Shortcuts on an open MR. Details keeps the complete set of eligible commands.
    enum BoardPrimary {
        case claim, stop, workflow, merge, markReady, feedback, none
    }

    var boardPrimary: BoardPrimary {
        guard finishedState == nil else { return .none }
        if row.latestJob?.execution?.state.isActive == true { return .stop }
        if assignmentClaimRequest != nil { return .claim }
        guard !actionsBlocked || preservesConfirmedAttention else { return .none }
        if mergeControls.action != nil, humanAction == nil || humanAction?.action == .reviewMerge
            || humanAction?.action == .reviewDecision { return .merge }
        if humanAction?.action == .reviewMerge { return .none }
        if humanAction != nil { return .workflow }
        if allowsRemoval {
            guard !busy, actionLabel != nil else { return .none }
            if reviewingContext.nextStep == .monitoring && reviewingContext.approvalFindingBlock == nil
                && !discussionsHoldAutoApproval {
                return .none
            }
            return .workflow
        }
        if row.isDraft && row.item.isAuthored { return .markReady }
        if case .feedback = mergeControls.blocker, !working, !refreshFailed { return .feedback }
        return .none
    }

    var showsAdditionalCommentReview: Bool {
        boardPrimary == .claim && item.requiresCommentReview && item.drafts.isEmpty
    }

    var showsRunAlongsideRetry: Bool {
        boardPrimary == .workflow && humanAction?.action == .retryRun
    }

    var waitingStatus: MRWaitingStatus? {
        // A quiet background read keeps the settled waiting list; only a shown refresh replaces it.
        guard mergeStage == nil, !busy, !working, !waitingOnCLI, !(isRefreshingAttention && showsReadProgress), !refreshFailed,
              humanAction == nil, confirmationState != .failed, confirmationState != .changed else { return nil }
        return MRWaitingStatus(row: row)
    }
    private var generalNeutralStatus: LocalizedStringResource? {
        if let finishedState { return finishedState.status }
        if case .waitingOnCLI(let hold, _, _) = cardActivity {
            return hold == .loginRequired ? .AutomationProgress.progressPausedLogin : .AutomationProgress.progressPausedLimit
        }
        if busy || (isRefreshingAttention && showsReadProgress) { return progressTitle }
        if let mergeStage, !showsReviewAlongsideMerge { return mergeStage.title }
        if showsReviewAlongsideMerge, !row.evidenceMatchesCatalogContext || reviewingContext.status == .activityUnknown {
            return .ReviewingContext.reviewingActivityUnknown
        }
        if let waitingStatus { return waitingStatus.title }
        if let automaticMergePolicyHold { return automaticMergePolicyHold }
        guard allowsRemoval else {
            return row.isDraft ? .AutomationProgress.progressOwnDraft : .AutomationProgress.progressMonitoring
        }
        return nil
    }
    var neutralStatus: LocalizedStringResource? {
        if let generalNeutralStatus { return generalNeutralStatus }
        return reviewingContext.status == .activityUnknown ? reviewingContext.presenceMessage : reviewingContext.statusMessage
    }
    var showsReviewApprovalOutline: Bool {
        allowsRemoval && reviewingContext.hasCurrentViewerApproval
    }
    var reviewCompletionInDetailsOnly: Bool {
        guard allowsRemoval, !working, !refreshFailed, generalNeutralStatus == nil,
              humanAction == nil, reviewingContext.approvalFindingBlock == nil else { return false }
        return reviewingContext.hasCompletedApprovals || (reviewingContext.awaitingOtherApprovals
            && MRWaitingStatus.awaitsApprovals(row.displayItem.approvalProgress))
    }
    var cardNeutralStatus: LocalizedStringResource? {
        guard !reviewCompletionInDetailsOnly else { return nil }
        if showsReviewAlongsideMerge { return neutralStatus }
        guard mergeStage == nil, confirmedSubmission == nil || confirmedSubmission == MergeSubmissionState.none else { return nil }
        return neutralStatus
    }
    var cardWaitingRequirements: MRWaitingStatus? {
        guard humanAction == nil, cardNeutralStatus != nil, let waitingStatus,
              !waitingStatus.requirements.isEmpty else { return nil }
        return waitingStatus
    }
    var cardNextStep: String? { cardNextMessage?.rendered }
    var cardNextMessage: MRCardMessage? {
        guard !reviewCompletionInDetailsOnly, let nextMessage, nextMessage.rendered != message else { return nil }
        return nextMessage
    }
    var showsManualApprovalShortcut: Bool {
        boardPrimary == .workflow && allowsRemoval && !actionsBlocked && !refreshFailed && humanAction == nil
            && reviewingContext.approvalFindingBlock != nil
    }
    var nextStepExplainsReviewStatus: Bool {
        guard !working, !refreshFailed, humanAction == nil, generalNeutralStatus == nil else { return false }
        if reviewingContext.approvalFindingBlock != nil { return true }
        return switch (reviewingContext.status, reviewingContext.nextStep) {
        case (.reviewNeeded, .runReview), (.openThreads, .monitoring), (.waitingForOtherDiscussions, .monitoring): true
        default: false
        }
    }
    var statusPeopleMessage: RemotePeopleMessage? { statusPeople?.remote }
    var statusPeople: MRCardPeople? {
        guard !working, !refreshFailed, humanAction == nil, generalNeutralStatus == nil else { return nil }
        return reviewingContext.status == .activityUnknown ? reviewingContext.presencePeople : reviewingContext.statusPeople
    }

    func boardStatus(activityDetail: MRCardMessage?) -> BoardStatus? {
        guard finishedState == nil else { return nil }
        if working, !showsMergeProgress, let message = statusMessage {
            return .working(message: message, started: activityStartedAt, effect: activityEffect, detail: activityDetail)
        }
        if refreshFailed { return .refreshFailure(refreshFailures) }
        if let waiting = cardWaitingRequirements {
            let people = waiting.reviewerPeople
            let remaining = people == nil ? waiting.requirements : Array(waiting.requirements.dropFirst())
            return .waiting(otherRequirements: remaining, people: people)
        }
        if let people = statusPeople { return .people(people) }
        if humanAction == nil, let neutral = cardNeutralStatus { return .neutral(neutral) }
        return nil
    }
    var message: String {
        guard let human = humanAction else { return "" }
        return human.explanation
    }
    var status: String? { statusMessage?.rendered }
    var statusMessage: MRCardMessage? {
        if let finishedState { return .localized(finishedState.status) }
        if waitingOnCLI { return neutralStatus.map(MRCardMessage.localized) }
        if let job = row.latestJob, job.execution?.state.isActive == true {
            return .assistant(job.progressTitle(intents: row.intents, conflictReceipts: conflictReceipts), job.key.assistant)
        }
        if working {
            return activityEffect == nil ? .localized(progressTitle) : .assistant(progressTitle, assistant)
        }
        return humanAction == nil ? neutralStatus.map(MRCardMessage.localized) : nil
    }
    var activityEffect: MRActionEffect? {
        guard working else { return nil }
        if row.latestJob?.operationalExecution?.state.isActive == true { return .agent }
        return progress.effect
    }
    private var progressTitle: LocalizedStringResource { progress.title }
    private var progress: (title: LocalizedStringResource, effect: MRActionEffect?) {
        if case .working(.reviewResult, _, _) = cardActivity { return (.AutomationTimeline.checkingReviewResult, nil) }
        if case .working(.reviewStatus, _, _) = cardActivity { return (.ReviewingContext.reviewingCheckingReviewAndApproval, nil) }
        if confirmationState == .publishing { return (.AutomationProgress.progressPublishing, nil) }
        if confirmationState == .approving { return (.AutomationProgress.progressApproving, nil) }
        if confirmationState == .removingApproval { return (.Board.boardApprovalsRemoving, nil) }
        if confirmationState == .deleting { return (.CommentReview.commentReviewDeleting, nil) }
        if confirmationState == .finishingCommentReview { return (.CommentReview.commentReviewFinishing, nil) }
        if automaticMergeProgress { return (.AutomationProgress.progressMerging, nil) }
        if item.draftProofRecoveryChecking, !row.hasIndependentStoppedWork { return (.AutomationProgress.progressReplies, .aiCheck) }
        if item.aiOriginChecking { return (.AutomationProgress.progressAIAssistance, .aiCheck) }
        if item.draftProofRecoveryChecking { return (.AutomationProgress.progressReplies, .aiCheck) }
        if checkingFollowUp { return (.AutomationProgress.progressFeedbackCheck, .aiCheck) }
        if item.reReviewReadiness == .checking { return (.AutomationProgress.progressReviewReadiness, .aiCheck) }
        if automaticPipelineProgress { return (.AutomationProgress.progressPipeline, nil) }
        if automaticConflictProgress { return (.AutomationProgress.progressConflictPreparing, .agent) }
        if allowsRemoval, reviewingContext.nextStep == .verifying { return (.AutomationProgress.progressReviewCheck, nil) }
        if allowsRemoval, reviewingContext.nextStep == .automaticReview { return (.AutomationProgress.progressReviewPreparing, .agent) }
        return (isRefreshingAttention ? .AutomationProgress.progressRefreshing : .AutomationProgress.progressProcessing, nil)
    }
    var nextStep: String? { nextMessage?.rendered }
    var nextMessage: MRCardMessage? {
        guard finishedState == nil else { return nil }
        if item.manualReplies != nil, item.drafts.isEmpty { return .localized(item.commentReviewMessage) }
        if item.requiresCommentReview || item.draftCount > 0 {
            guard canShowTimeline, let kind = humanAction?.kind, kind == .publication || kind == .commentReview else { return nil }
            return .localized(item.isAuthored ? .CommentReview.commentReviewAfterOwn : .CommentReview.commentReviewAfterReviewed)
        }
        if showsReviewAlongsideMerge, !row.evidenceMatchesCatalogContext { return nil }
        if let reviewActionMessage { return reviewActionMessage }
        return finishedState == nil && allowsRemoval && humanAction == nil && !busy
            && !(quietReadCheck && reviewingContext.status == .activityUnknown)
            ? .localized(reviewingContext.nextStepMessage) : nil
    }
    var actionLabel: LocalizedStringResource? {
        guard finishedState == nil else { return nil }
        if waitingOnCLI && humanAction == nil && reviewingContext.nextStep != .setupAgent { return nil }
        guard !actionsBlocked || preservesConfirmedAttention else { return nil }
        if humanAction == nil, allowsRemoval, reviewingContext.nextStep == .runReview, !assistantReady {
            return .Board.boardCompactSetupCli
        }
        return humanAction?.actionLabel ?? (allowsRemoval ? reviewingContext.actionLabel : nil)
    }
    func chips(for timeline: RemoteCardStepStyle?) -> [Chip] {
        guard let timeline else { return chips }
        return chips.filter { !timeline.covers($0.timelineElement, failure: $0.timelineFailure) }
    }

    var chips: [Chip] {
        guard finishedState == nil else { return [] }
        var result: [Chip] = []
        if row.displayRequest?.mergeTrainConflict != nil {
            result.append(.init(title: .MergeActions.mergeActionsTrainRebaseConflict, symbol: "arrow.triangle.branch"))
        } else if row.displayRequest?.hasMergeConflict == true || (row.evidenceMatchesCatalogContext && item.hasConflict) {
            result.append(.init(title: .Board.boardCompactConflict, symbol: "arrow.triangle.branch", timelineFailure: .conflict))
        }
        let pipeline = row.currentPipelineRequest?.headPipeline
        if let pipeline,
           [.running, .pending, .created, .preparing, .waitingForResource].contains(pipeline.status) {
            result.append(.init(title: .Board.boardCompactPipelineRunning, symbol: "clock", timelineElement: .pipeline))
        } else if automaticPipelineProgress {
            result.append(.init(title: .PipelineAutomation.pipelineHandling, symbol: "gearshape", timelineElement: .pipeline))
        } else if item.failedPipeline || pipeline?.status == .failed {
            result.append(.init(title: .Board.boardCompactPipelineFailed, symbol: "xmark.circle", timelineElement: .pipeline))
        }
        var visible = Array(result.prefix(2))
        if let assignmentClaimConfirmation { visible.append(assignmentClaimConfirmation) }
        return visible
    }
}
