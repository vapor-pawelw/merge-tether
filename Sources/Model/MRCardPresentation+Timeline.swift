import Foundation
import MergeTetherRemote

private extension ReviewLaunchReason {
    /// Only an observed change or request belongs in the previous step.
    var timelineLabel: LocalizedStringResource? {
        switch self {
        case .headChanged, .headChangedSameDiff: .AutomationTimeline.newCommit
        case .pushedDuringReview: .AutomationTimeline.pushDuringReview
        case .authorReplied: .AutomationTimeline.authorReplied
        case .discussionsChanged: .AutomationTimeline.discussionsChanged
        case .metadataChanged: .AutomationTimeline.titleOrDescriptionChanged
        case .targetChanged: .AutomationTimeline.updatedTarget
        case .reviewRequested: .AutomationTimeline.reviewRequested
        case .approvalRequested: .ReviewingContext.reviewingApprovalRequested
        case .fullReview: .AutomationProgress.reviewReasonFullReview
        default: nil
        }
    }
}

extension MRCardPresentation {
    /// The board can describe the next check, but cannot authorize a write or predict its outcome.
    struct TimelinePolicy {
        let enabled: Bool
        let approval: Bool
        let merge: Bool
        let publication: Bool
        let allowsDrafts: Bool

        init(enabled: Bool, approval: Bool = false, merge: Bool = false, publication: Bool = false,
             allowsDrafts: Bool = true) {
            self.enabled = enabled
            self.approval = approval
            self.merge = merge
            self.publication = publication
            self.allowsDrafts = allowsDrafts
        }

        @MainActor
        init(row: MergeRequestBoardSnapshot.Row, target: MRAutomationScope.Target?, settings: SettingsManager, viewerID: Int?) {
            guard let target, settings.automaticActionsAllowed, settings.permitsBoardAutomation(row.displayURL, target: target),
                  settings.hasConfiguredAutomation(for: target),
                  settings.configuredAutomation.scope.resolve(target, isDraft: row.isDraft).active else {
                self.init(enabled: false)
                return
            }
            func permits(_ action: MRAutomaticAction) -> Bool {
                guard let request = row.displayRequest else { return false }
                return settings.permitsAutomaticAction(action, for: request, target: target, ignoringGlobalSuspension: true)
            }
            func mayPublishDrafts() -> Bool {
                guard !row.item.drafts.isEmpty, let request = row.displayRequest, let viewerID,
                      permits(.commentPublication), row.item.duplicateDraftIDs.isEmpty else { return false }
                let policy = settings.publicationPolicy(for: target)
                return row.item.drafts.allSatisfy {
                    policy.couldAllow($0, request: request, userID: viewerID, host: target.host)
                }
            }
            let allowsDrafts = settings.automation.publicationMode != .disabled
                && (row.latestJob?.operationalExecution?.state.isActive != true
                    || row.latestJob?.permitsCommentDrafts(under: settings.automation) == true)
            self.init(enabled: true, approval: !row.item.isAuthored && permits(.approval),
                      merge: row.item.isAuthored && permits(.merge), publication: mayPublishDrafts(), allowsDrafts: allowsDrafts)
        }
    }

    /// One observed event, the current step, and at most one continuation.
    struct StepChain: Codable, Equatable, Sendable {
        struct Details {
            var previous: StepDetail?
            var current: StepDetail?
            var next: StepDetail?
        }

        let steps: [LocalizedStringResource]
        let current: Int
        let phase: RemoteCardStepStyle.Phase
        let badge: LocalizedStringResource
        let time: Date?
        let replaces: [RemoteCardStepStyle.Element]
        let previousFailure: RemoteCardStepStyle.PreviousFailure?
        let needsVerification: Bool
        let showsNextStep: Bool
        let titleIncludesStatus: Bool
        let detail: MRCardMessage?
        private var stepDetails: [StepDetail?]?
        var labels: [String] { steps.map { String(localized: $0) } }

        var style: RemoteCardStepStyle {
            var style = RemoteCardStepStyle(phase: phase,
                badge: time?.formatted(date: .omitted, time: .shortened) ?? String(localized: badge),
                replaces: replaces, previousFailure: previousFailure, needsVerification: needsVerification,
                showsNextStep: showsNextStep, titleIncludesStatus: titleIncludesStatus, detail: detail?.rendered)
            style.stepDetails = stepDetails?.map { $0?.remote }
            return style
        }

        var withoutCommentExcerpts: Self {
            var copy = self
            copy.stepDetails = stepDetails?.map { value in
                guard var value, !value.comments.isEmpty else { return value }
                value.comments = []
                value.showsDiscussions = true
                return value
            }
            return copy
        }

        init?(_ phase: RemoteCardStepStyle.Phase, _ title: LocalizedStringResource,
              previous: LocalizedStringResource? = nil, next: LocalizedStringResource? = nil,
              badge: LocalizedStringResource? = nil, time: Date? = nil,
              replaces: [RemoteCardStepStyle.Element] = [.status],
              previousFailure: RemoteCardStepStyle.PreviousFailure? = nil,
              needsVerification: Bool = false, showsNextStep: Bool = false, titleIncludesStatus: Bool = false,
              detail: MRCardMessage? = nil, details: Details? = nil) {
            guard previous != nil || next != nil else { return nil }
            steps = [previous, title, next].compactMap { $0 }
            current = previous == nil ? 0 : 1
            self.phase = phase
            self.badge = badge ?? Self.defaultBadge(for: phase)
            self.time = time
            self.replaces = replaces
            self.previousFailure = previousFailure
            self.needsVerification = needsVerification
            self.showsNextStep = showsNextStep
            self.titleIncludesStatus = titleIncludesStatus || phase == .waiting
            self.detail = detail
            if let details {
                var visible = [details.current]
                if previous != nil { visible.insert(details.previous, at: 0) }
                if next != nil { visible.append(details.next) }
                if visible.contains(where: { $0 != nil }) { stepDetails = visible }
            }
        }

        private static func defaultBadge(for phase: RemoteCardStepStyle.Phase) -> LocalizedStringResource {
            switch phase {
            case .action: .AutomationTimeline.yourTurn
            case .active: .AutomationTimeline.active
            case .waiting: .AutomationTimeline.waiting
            case .queued: .AutomationTimeline.queued
            case .paused: .AutomationTimeline.paused
            case .failed: .AutomationTimeline.failure
            }
        }
    }

    var canShowTimeline: Bool {
        timelinePolicy.enabled && row.evidenceMatchesCatalogContext && !refreshFailed
            && !row.waitsForAssignmentClaim && confirmationState?.failureMessage == nil
    }

    /// Keep independent merge blockers visible even when the main action has a timeline.
    func explainedBlockers(_ style: RemoteCardStepStyle?) -> [ManualMergeBlocker] {
        var result: [ManualMergeBlocker] = []
        if displayedDraftCount(for: style) != nil || humanAction?.kind == .commentReview {
            result += [.prerequisite(.unpublishedDrafts), .prerequisite(.commentReview)]
        }
        if style?.replaces.contains(.pipeline) == true { result.append(.prerequisite(.pipeline)) }
        if style?.previousFailure == .conflict { result.append(.prerequisite(.conflicts)) }
        if style?.previousFailure == .pipeline { result.append(.pipelineHandoff) }
        if style?.replaces.contains(.attention) == true, humanAction?.kind == .feedback {
            result.append(.feedback(.reply))
        }
        return result
    }

    var stepChain: StepChain? {
        guard canShowTimeline else { return nil }
        switch cardActivity {
        case .finished, .blockedByJob, .working(.reviewStatus, _, _): return nil
        case .working(.assistantJob, _, _), .waitingOnCLI:
            return workerSteps
        case .working(.confirmation, _, _):
            guard confirmationState == .publishing || confirmationState == .finishingCommentReview else { return nil }
            return .init(.active, confirmationState == .publishing ? .AutomationProgress.progressPublishing
                : .CommentReview.commentReviewFinishing, previous: completedTask, next: afterComments)
        case .working(.merging, _, _):
            return .init(.active, .AutomationProgress.progressMerging, next: .AutomationTimeline.checkResult,
                         replaces: [.status, .mergeStage])
        case .working(.pipeline, _, _):
            return .init(.active, .AutomationTimeline.pipeline, next: .AutomationTimeline.checkResult)
        case .working(.conflict, _, _):
            if row.latestJob?.operationalExecution?.state.isActive == true { return workerSteps }
            return .init(.active, .AutomationProgress.progressConflictPreparing, next: .AutomationTimeline.conflicts,
                         badge: assistant.displayName)
        case .working(.reviewResult, _, _):
            return .init(.active, .AutomationTimeline.checkingReviewResult, previous: .AutomationTimeline.review,
                         titleIncludesStatus: true, details: .init(current: resultDetail(readOnly: false)))
        case .working(.automaticReview, _, _):
            if case .drafts = reviewingContext.status {
                if row.item.aiOriginChecking || row.item.draftProofRecoveryChecking { return checkSteps }
                return .init(.queued, .AutomationTimeline.verifyDrafts, previous: completedTask,
                             next: timelinePolicy.publication ? .AutomationTimeline.autoPublishIfEligible : afterComments)
            }
            return reviewSteps(.queued, .AutomationTimeline.waitForAgent, next: .AutomationTimeline.review,
                               reasons: timelineReviewReasons)
        case .readCheck(let check, _):
            if check.showsWork { return checkSteps }
            fallthrough
        case .idle:
            if let human = humanAction { return attentionSteps(human) }
            if let stage = mergeStage, !showsReviewAlongsideMerge {
                return .init(.waiting, stage.title, previous: .AutomationTimeline.mergeRequested,
                             replaces: [.status, .mergeStage])
            }
            if boardPrimary == .merge { return mergeDecisionSteps }
            if reviewingContext.status == .reviewNeeded, reviewingContext.nextStep == .runReview {
                return manualReviewSteps(reasons: timelineReviewReasons)
            }
            return waitingSteps
        }
    }

    private var afterComments: LocalizedStringResource {
        row.item.isAuthored ? .AutomationTimeline.reviewReadiness : .AutomationTimeline.discussions
    }

    private var completedTask: LocalizedStringResource? {
        guard let job = Self.completedJob(for: row) else { return nil }
        if !row.item.isAuthored, row.presented.reviewingProgress != .needsReview,
           AssistantAutomationRunner.recordsReviewVerdict(for: job) {
            return .AutomationTimeline.review
        }
        if row.item.isAuthored, job.isAuthorFeedback { return .AutomationTimeline.feedback }
        return nil
    }

    private func reviewSteps(_ phase: RemoteCardStepStyle.Phase, _ title: LocalizedStringResource,
                             next: LocalizedStringResource, badge: LocalizedStringResource? = nil,
                             reasons: [ReviewLaunchReason]) -> StepChain? {
        // A restart prepends a retry reason to the original review triggers.
        let trigger = reasons.first { $0.timelineLabel != nil }
        var replaces: [RemoteCardStepStyle.Element] = [.status]
        if phase == .action, humanAction != nil { replaces.append(.attention) }
        if trigger != nil || reasons.isEmpty || reasons == [.reasonUnavailable] { replaces.append(.launchReason) }
        let detail = trigger.flatMap { selected in
            let remaining = reasons.filter {
                $0 != selected && $0 != .automaticRetry && $0 != .retryReview && $0 != .reasonUnavailable
            }
            return remaining.isEmpty ? nil : MRCardMessage.reviewReasons(remaining)
        }
        return .init(phase, title, previous: trigger?.timelineLabel, next: next, badge: badge, replaces: replaces,
                     showsNextStep: phase == .action && trigger == nil && reviewActionReason != nil, detail: detail,
                     details: reviewStepDetails(phase: phase, trigger: trigger, reasons: reasons))
    }

    private var workerSteps: StepChain? {
        guard let job = row.latestJob, let execution = job.operationalExecution, execution.state.isActive,
              !row.obsoletePipelineJobIDs.contains(job.id) else { return nil }
        // A superseded worker can still be stopped, but it no longer predicts this MR's next step.
        if let url = job.mergeRequestURL, url != row.displayURL { return nil }
        if let expected = job.expectedHeadSHA, let head = row.displayRequest?.sha, expected != head { return nil }
        let task = job.progressTask(intents: row.intents, conflictReceipts: conflictReceipts)
        let title: LocalizedStringResource
        switch task {
        case .review: title = .AutomationTimeline.review
        case .feedback: title = .AutomationTimeline.feedback
        case .pipeline: title = .AutomationTimeline.pipeline
        case .conflicts: title = .AutomationTimeline.conflicts
        case .other: return nil
        }
        func step(_ phase: RemoteCardStepStyle.Phase, _ current: LocalizedStringResource,
                  next: LocalizedStringResource, badge: LocalizedStringResource? = nil) -> StepChain? {
            if task == .review {
                return reviewSteps(phase, current, next: next, badge: badge, reasons: timelineReviewReasons)
            }
            return .init(phase, current, next: next, badge: badge)
        }
        if case .waitingOnCLI(let hold, _, _) = cardActivity {
            let pause: LocalizedStringResource = hold == .loginRequired
                ? .AutomationTimeline.afterLogin(String(localized: job.key.assistant.displayName)) : .AutomationTimeline.awaitLimit
            return step(.paused, pause, next: title)
        }
        if execution.state == .queued {
            return step(.queued, execution.diskAdmissionIssue?.waitingTitle ?? .AutomationTimeline.waitForAgent, next: title)
        }
        return step(.active, task == .review ? .AutomationTimeline.reviewInProgress : title,
                    next: task == .conflicts ? .AutomationTimeline.verifyChanges : .AutomationTimeline.checkResult,
                    badge: job.key.assistant.displayName)
    }

    private var checkSteps: StepChain? {
        let item = row.presented
        guard !row.hasIndependentStoppedWork, !isRefreshingAttention || busy else { return nil }
        if item.draftProofRecoveryChecking, item.draftCount > 0, !item.aiOriginChecking {
            return verificationSteps(count: item.draftCount, phase: .active)
        }
        if item.draftProofRecoveryChecking || item.aiOriginChecking {
            return .init(.active, item.aiOriginChecking ? .AutomationProgress.progressAIAssistance : .AutomationTimeline.verifyDrafts,
                         previous: completedTask, next: .AutomationTimeline.checkResult, badge: assistant.displayName)
        }
        if item.authorFeedbackStatus?.phase == .checking || row.attentionIntents.contains(where: \.isAwaitingFollowUpVerification) {
            return .init(.active, .AutomationTimeline.verifyFeedback, previous: completedTask,
                         next: .AutomationTimeline.checkResult, badge: assistant.displayName)
        }
        if item.reReviewReadiness == .checking {
            return .init(.active, .AutomationTimeline.reviewReadiness, previous: completedTask,
                         next: .AutomationTimeline.checkResult, badge: assistant.displayName)
        }
        guard allowsRemoval, reviewingContext.nextStep == .verifying else { return nil }
        if case .checked(true, _, _, nil) = item.approvalObservation {
            return .init(.active, .AutomationTimeline.discussions, previous: completedTask,
                         next: timelinePolicy.approval ? .AutomationTimeline.approveIfClear : nil)
        }
        return .init(.active, .AutomationTimeline.checkReview, previous: completedTask, next: .AutomationTimeline.reviewIfNeeded)
    }

    private func attentionSteps(_ human: MRHumanAction) -> StepChain? {
        let item = row.presented
        switch human.kind {
        case .uncheckedDrafts:
            guard let count = human.draftCountInMessage else { return nil }
            return verificationSteps(count: count, phase: .action)
        case .verificationFailure:
            guard human.action == .retryDraftVerification, human.summary == nil, !item.draftProofRecoveryReadFailure,
                  item.draftCount > 0 else { return nil }
            return verificationSteps(count: item.draftCount, phase: .failed)
        case .duplicateDrafts:
            guard let count = human.draftCountInMessage, count == item.duplicateDraftIDs.count else { return nil }
            return .init(.action, .AutomationTimeline.duplicateDrafts(count), previous: .AutomationTimeline.replyPublished,
                         replaces: [.attention])
        case .blockedRun, .interruptedRun:
            guard let plan = scheduledRetry, let job = human.retryJob, job.id == plan.parentJobID,
                  let head = row.displayRequest?.sha, !head.isEmpty, job.expectedHeadSHA == head,
                  job.mergeRequestURL == row.displayURL, !row.obsoletePipelineJobIDs.contains(job.id) else { return nil }
            return .init(.queued, .AutomationTimeline.retry(plan.attempt, AssistantAutomaticRetryPolicy.maximumRetries),
                         previous: .AutomationTimeline.runStopped, next: .AutomationTimeline.recheckMR, time: plan.dueAt,
                         replaces: human.summary == nil ? [.attention] : [], previousFailure: .run, details: retryDetails(plan))
        case .feedback:
            return verifiedReplySteps(human)
        case .reviewDecision:
            guard item.isAuthored, human.action == .reviewDecision, item.canConfirmReReview,
                  item.reReviewReadiness == .manual, !item.reReviewUnconfirmed,
                  human.summary == nil, human.detail == nil, boardPrimary == .workflow else { return nil }
            return .init(.action, .AutomationTimeline.confirmReadiness, previous: .AutomationTimeline.feedbackChecked,
                         next: .AutomationTimeline.requestReReview, replaces: [.attention])
        case .pipelineHandoff:
            guard item.isAuthored, hasCurrentCIFailure, !item.hasConflict,
                  row.displayRequest?.hasMergeConflict != true else { return nil }
            return .init(.action, .AutomationTimeline.confirmHandoff, previous: .AutomationTimeline.ciFailed,
                         next: .AutomationTimeline.investigateCI, replaces: [.attention, .pipeline], previousFailure: .pipeline,
                         details: .init(previous: pipelineDetail))
        case .merge:
            return mergeDecisionSteps
        case .publication:
            guard let count = human.draftCountInMessage else { return nil }
            let title: LocalizedStringResource = human.summary == nil ? .AutomationTimeline.reviewDrafts(count) : .AutomationTimeline.reviewComments
            return .init(.action, title, previous: completedTask,
                         next: afterComments, replaces: human.summary == nil ? [.attention] : [])
        case .commentReview:
            if item.manualReplies != nil {
                return .init(.action, .CommentReview.commentReviewManualRepliesStep, previous: completedTask, replaces: [])
            }
            return .init(.action, .AutomationTimeline.reviewComments, previous: completedTask,
                         next: afterComments, replaces: [.attention])
        case .approval:
            guard case .checked(true, false, false, nil) = item.approvalObservation else { return nil }
            let previous: LocalizedStringResource = item.remainingApprovalFindings.isEmpty && item.metApprovalThreshold == nil
                ? .AutomationTimeline.noFindings : .AutomationTimeline.review
            return .init(.action, .AutomationTimeline.manualApproval, previous: previous,
                         replaces: [.attention])
        case .intent:
            return intentSteps(human)
        case .setupAssistant: return nil
        }
    }

    private func verificationSteps(count: Int, phase: RemoteCardStepStyle.Phase) -> StepChain? {
        let previous = completedTask ?? (row.item.draftCount >= count ? .AutomationTimeline.draftsSaved : nil)
        let next: LocalizedStringResource? = timelinePolicy.publication && row.item.draftCount >= count
            ? .AutomationTimeline.autoPublishIfEligible : nil
        let details = verificationDetails(phase: phase, canPublish: next != nil)
        switch phase {
        case .action:
            return .init(.action, .AutomationTimeline.commentsToVerify(count), previous: previous, next: next,
                         badge: .AutomationTimeline.needsVerification, replaces: [.attention],
                         needsVerification: true, titleIncludesStatus: true, details: details)
        case .active:
            return .init(.active, .AutomationTimeline.verifyingComments(count), previous: previous,
                         next: next ?? .AutomationTimeline.checkResult, badge: .AutomationTimeline.verifying,
                         titleIncludesStatus: true, details: details)
        case .failed:
            return .init(.failed, .AutomationTimeline.verificationFailed(count), previous: previous,
                         next: .AutomationTimeline.retryVerification, badge: .AutomationTimeline.checkFailed,
                         replaces: [.attention], titleIncludesStatus: true, details: details)
        default: return nil
        }
    }

    private func manualReviewSteps(reasons: [ReviewLaunchReason]) -> StepChain? {
        guard allowsRemoval, !row.item.isAuthored, assistantReady, boardPrimary == .workflow,
              !row.hasIndependentStoppedWork, !reasons.contains(.retryReview) else { return nil }
        return reviewSteps(.action, .AutomationTimeline.review, next: .AutomationTimeline.checkResult, reasons: reasons)
    }

    private var mergeDecisionSteps: StepChain? {
        guard !row.isEligibleForAutomaticMerge, boardPrimary == .merge,
              let action = mergeControls.action, automaticMergePolicyHold == nil,
              !row.hasIndependentStoppedWork, !row.item.reReviewUnconfirmed else { return nil }
        return .init(.action, .AutomationTimeline.mergeDecision, previous: action == .mergeNow
                     ? .AutomationTimeline.checksPassed : .AutomationTimeline.readyToQueue,
                     replaces: humanAction == nil ? [.status] : [.attention])
    }

    private func verifiedReplySteps(_ human: MRHumanAction) -> StepChain? {
        guard human.action == .handleFeedback, let request = row.displayRequest,
              let status = row.item.verifiedFeedback.assessment, status.phase == .complete,
              let finding = status.primaryFinding, finding.verifiedFixAwaitingReply, finding.manualDecision == nil,
              finding.sourceNoteID == human.sourceNoteID, status.replyNoteIDs == [finding.id], status.codeReviewRequests.isEmpty,
              !finding.reviewerUsername.isEmpty, !row.item.requiresDiscussionRecheck else { return nil }
        let people = request.personDirectory(approvals: row.displayItem.approvalProgress, notes: row.item.feedback)
        let name = people.displayName(username: finding.reviewerUsername)
        return .init(.action, .AutomationTimeline.replyTo(name), previous: .AutomationTimeline.fixVerified,
                     next: .AutomationTimeline.checkReadiness, replaces: [.attention])
    }

    private var hasCurrentCIFailure: Bool {
        guard !row.clearedPipelineFailure else { return false }
        guard let pipeline = row.currentPipelineRequest?.headPipeline else { return row.presented.failedPipeline }
        return pipeline.status == .failed && (pipeline.sha == nil || pipeline.sha == row.displayRequest?.sha)
    }

    private func intentSteps(_ human: MRHumanAction) -> StepChain? {
        let item = row.presented
        if let intent = human.retryIntent {
            guard intent.state == .pending, !intent.isDeferredReview, intent.error == nil,
                  intent.request.webURL == row.displayURL, intent.headSHA == row.displayRequest?.sha else { return nil }
            if intent.kind == .review { return manualReviewSteps(reasons: intent.reviewLaunchReasons) }
            guard intent.kind == .conflict else { return nil }
        } else if human.action != .reviewIssue { return nil }
        if item.hasConflict || row.displayRequest?.hasMergeConflict == true {
            guard !item.failedPipeline, !hasCurrentCIFailure, !item.needsPipelineHandoff,
                  row.displayRequest?.mergeTrainConflict == nil, row.displayRequest?.mergeTrainEvidenceUnavailable != true,
                  mergeControls.status?.blockers.contains(.conflictTaskFailed) != true else { return nil }
            let resolves = human.retryIntent?.kind == .conflict
            return .init(.action, resolves ? .AutomationTimeline.conflicts : .AutomationTimeline.reviewIssue,
                         previous: .AutomationTimeline.mergeConflict, next: resolves ? .AutomationTimeline.verifyChanges : nil,
                         replaces: [.attention], previousFailure: .conflict)
        }
        guard human.action == .reviewIssue, hasCurrentCIFailure else { return nil }
        return .init(.failed, .AutomationTimeline.failedCI, next: .AutomationTimeline.inspectCI,
                     replaces: [.attention, .pipeline], details: .init(current: pipelineDetail))
    }

    private var waitingSteps: StepChain? {
        guard !row.hasIndependentStoppedWork, !showsReviewApprovalOutline else { return nil }
        if !row.item.isAuthored, reviewingContext.approvalFindingBlock == nil,
           !row.item.requiresCommentReview, row.item.drafts.isEmpty {
            if let others = reviewingContext.otherOpenThreadsWhileAwaitingReply {
                return .init(.waiting, .AutomationTimeline.waitingForReply, previous: .AutomationTimeline.youCommented,
                             detail: waitingForReplyDetail(others: others), details: waitingForReplyDetails)
            }
        }
        // An open thread can also be shown after an ordinary review without a no-objections verdict.
        if !row.item.isAuthored, row.presented.reviewingProgress == .waitingForOtherDiscussions,
           reviewingContext.status == .waitingForOtherDiscussions,
           reviewingContext.approvalFindingBlock == nil {
            return .init(.waiting, reviewingContext.statusMessage, previous: .AutomationTimeline.noFindings,
                         next: timelinePolicy.approval ? .AutomationTimeline.approveIfClear : nil)
        }
        guard row.item.isAuthored else { return nil }
        if let waiting = cardWaitingRequirements {
            guard waiting.requirements.count == 1, !waiting.hasCurrentDependencyHold,
                  mergeControls.status?.blockers.allSatisfy(waiting.coveredBlockers.contains) != false else { return nil }
            return .init(.waiting, waiting.title, previous: row.item.reReviewRequested ? .AutomationTimeline.reviewRequested : nil,
                         next: timelinePolicy.merge ? .AutomationTimeline.checkMerge : nil,
                         replaces: [.status, .requirements])
        }
        guard timelinePolicy.merge, !MRWaitingStatus.awaitsApprovals(row.displayItem.approvalProgress),
              let request = row.currentPipelineRequest, !request.hasMergeConflict,
              let pipeline = request.headPipeline, pipeline.sha != nil, pipeline.sha == request.sha,
              pipeline.status == .running, mergeControls.status?.blockers.allSatisfy({ $0 == .pipeline }) != false,
              !row.item.failedPipeline, row.item.drafts.isEmpty, !row.item.requiresCommentReview else { return nil }
        return .init(.waiting, .AutomationTimeline.runningCI, next: .AutomationTimeline.checkAfterCI,
                     replaces: [.status, .pipeline], details: .init(current: pipelineDetail))
    }
}
