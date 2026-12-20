import Foundation
import MergeTetherRemote

extension MRCardPresentation {
    /// The board can describe the next check, but cannot authorize a write or predict its outcome.
    struct TimelinePolicy {
        let enabled: Bool
        let approval: Bool
        let merge: Bool

        init(enabled: Bool, approval: Bool = false, merge: Bool = false) {
            self.enabled = enabled
            self.approval = approval
            self.merge = merge
        }

        @MainActor
        init(row: MergeRequestBoardSnapshot.Row, target: MRAutomationScope.Target?, settings: SettingsManager) {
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
            self.init(enabled: true, approval: !row.item.isAuthored && permits(.approval),
                      merge: row.item.isAuthored && permits(.merge))
        }
    }

    /// One observed event, the current step, and at most one continuation.
    struct StepChain {
        let steps: [LocalizedStringResource]
        let current: Int
        let style: RemoteCardStepStyle
        var labels: [String] { steps.map { String(localized: $0) } }

        init?(_ phase: RemoteCardStepStyle.Phase, _ title: LocalizedStringResource,
              previous: LocalizedStringResource? = nil, next: LocalizedStringResource? = nil,
              badge: LocalizedStringResource? = nil, replaces: [RemoteCardStepStyle.Element] = [.status]) {
            guard previous != nil || next != nil else { return nil }
            steps = [previous, title, next].compactMap { $0 }
            current = previous == nil ? 0 : 1
            let defaultBadge: LocalizedStringResource = switch phase {
            case .action: .AutomationTimeline.yourTurn
            case .active: .AutomationTimeline.active
            case .waiting: .AutomationTimeline.waiting
            case .queued: .AutomationTimeline.queued
            case .paused: .AutomationTimeline.paused
            case .failed: .AutomationTimeline.failure
            }
            style = .init(phase: phase, badge: String(localized: badge ?? defaultBadge), replaces: replaces)
        }
    }

    var canShowTimeline: Bool {
        timelinePolicy.enabled && row.evidenceMatchesCatalogContext && !refreshFailed
            && !row.waitsForAssignmentClaim && confirmationState?.failureMessage == nil
    }

    /// Keep independent merge blockers visible even when the main action has a timeline.
    func explainedBlockers(_ style: RemoteCardStepStyle?) -> Set<MergeRequestBlocker> {
        var result: Set<MergeRequestBlocker> = []
        if let human = humanAction, human.draftCountInMessage != nil || human.kind == .commentReview {
            result.formUnion([.unpublishedDrafts, .commentReview])
        }
        if style?.replaces.contains(.pipeline) == true { result.insert(.pipeline) }
        return result
    }

    var stepChain: StepChain? {
        guard canShowTimeline else { return nil }
        switch cardActivity {
        case .finished, .blockedByJob: return nil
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
        case .working(.automaticReview, _, _):
            if case .drafts = reviewingContext.status {
                return .init(.active, .AutomationTimeline.verifyDrafts, previous: completedTask, next: afterComments)
            }
            return .init(.queued, .AutomationTimeline.waitForAgent, previous: reviewTrigger,
                         next: .AutomationTimeline.review, replaces: reviewReplacements)
        case .readCheck(let check, _):
            if check.showsWork { return checkSteps }
            fallthrough
        case .idle:
            if let human = humanAction { return attentionSteps(human) }
            if let stage = mergeStage {
                return .init(.waiting, stage.title, previous: .AutomationTimeline.mergeRequested,
                             replaces: [.status, .mergeStage])
            }
            return waitingSteps
        }
    }

    private var afterComments: LocalizedStringResource {
        row.item.isAuthored ? .AutomationTimeline.reviewReadiness : .AutomationTimeline.discussions
    }

    private var completedTask: LocalizedStringResource? {
        guard let job = row.latestJob, job.operationalExecution?.state == .succeeded,
              let request = row.displayRequest, let head = request.sha, !head.isEmpty,
              job.expectedHeadSHA == head, job.mergeRequestURL == request.webURL,
              job.key.work.projectID == row.id.projectID, job.key.work.iid == row.id.iid,
              request.webURL.isGitLabMergeRequest(host: job.key.work.host, iid: row.id.iid) else { return nil }
        if !row.item.isAuthored, row.presented.reviewingProgress != .needsReview,
           AssistantAutomationRunner.recordsReviewVerdict(for: job) {
            return .AutomationTimeline.review
        }
        if row.item.isAuthored, job.isAuthorFeedback { return .AutomationTimeline.feedback }
        return nil
    }

    private var reviewTrigger: LocalizedStringResource? {
        switch timelineReviewReasons.first {
        case .headChanged: .AutomationTimeline.newCommit
        case .authorReplied: .AutomationTimeline.authorReplied
        case .discussionsChanged: .AutomationTimeline.discussionsChanged
        case .targetChanged: .AutomationTimeline.updatedTarget
        case .reviewRequested: .AutomationTimeline.reviewRequested
        default: nil
        }
    }

    private var reviewReplacements: [RemoteCardStepStyle.Element] {
        if timelineReviewReasons.isEmpty || timelineReviewReasons == [.reasonUnavailable]
            || (timelineReviewReasons.count == 1 && reviewTrigger != nil) { return [.status, .launchReason] }
        return [.status]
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
        let previous = task == .review ? reviewTrigger : nil
        let replaces: [RemoteCardStepStyle.Element] = task == .review ? reviewReplacements : [.status]
        if case .waitingOnCLI(let hold, _, _) = cardActivity {
            let pause: LocalizedStringResource = hold == .loginRequired
                ? .AutomationTimeline.afterLogin(String(localized: job.key.assistant.displayName)) : .AutomationTimeline.awaitLimit
            return .init(.paused, pause, previous: previous, next: title, replaces: replaces)
        }
        if execution.state == .queued {
            return .init(.queued, execution.diskAdmissionIssue?.waitingTitle ?? .AutomationTimeline.waitForAgent,
                         previous: previous, next: title, replaces: replaces)
        }
        return .init(.active, title, previous: previous,
                     next: task == .conflicts ? .AutomationTimeline.verifyChanges : .AutomationTimeline.checkResult,
                     badge: job.key.assistant.displayName, replaces: replaces)
    }

    private var checkSteps: StepChain? {
        let item = row.presented
        guard !row.hasIndependentStoppedWork, !isRefreshingAttention || busy else { return nil }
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
        case .intent where human.action == .reviewIssue && item.failedPipeline && !item.hasConflict && !row.clearedPipelineFailure:
            return .init(.failed, .AutomationTimeline.failedCI, next: .AutomationTimeline.inspectCI,
                         replaces: [.attention, .pipeline])
        default: return nil
        }
    }

    private var waitingSteps: StepChain? {
        guard !row.hasIndependentStoppedWork else { return nil }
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
                     replaces: [.status, .pipeline])
    }
}
