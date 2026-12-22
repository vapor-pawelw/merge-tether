import Foundation
import MergeTetherRemote

extension MRCardPresentation {
    struct StepDetail: Codable, Equatable, Sendable {
        struct Fact: Codable, Equatable, Sendable {
            let label: LocalizedStringResource
            let value: MRCardMessage

            init(_ label: LocalizedStringResource, _ value: MRCardMessage) {
                self.label = label
                self.value = value
            }

            init(_ label: LocalizedStringResource, _ value: String) {
                self.init(label, .source(value))
            }

            static func commit(_ label: LocalizedStringResource, _ sha: String) -> Self {
                .init(label, String(sha.prefix(8)))
            }
        }

        struct Comment: Codable, Equatable, Sendable {
            let noteID: Int
            let author: String?
            let label: LocalizedStringResource
            let excerpt: String
        }

        let title: MRCardMessage
        var explanation: MRCardMessage?
        var facts: [Fact] = []
        var comments: [Comment] = []
        var showsDiscussions = false

        init(title: MRCardMessage, explanation: MRCardMessage? = nil, facts: [Fact] = [],
             comments: [Comment] = [], showsDiscussions: Bool = false) {
            self.title = title
            self.explanation = explanation
            self.facts = facts
            self.comments = comments
            self.showsDiscussions = showsDiscussions
        }

        init(_ title: LocalizedStringResource, text: LocalizedStringResource? = nil, facts: [Fact] = [],
             showsDiscussions: Bool = false) {
            self.init(title: .localized(title), explanation: text.map(MRCardMessage.localized),
                      facts: facts, showsDiscussions: showsDiscussions)
        }

        var remote: RemoteCardStepDetail {
            .init(title: title.rendered, explanation: explanation?.rendered, facts: facts.map {
                .init(label: String(localized: $0.label), value: $0.value.rendered)
            }, comments: comments.map {
                .init(noteID: $0.noteID, author: $0.author, label: String(localized: $0.label), excerpt: $0.excerpt)
            }, showsDiscussions: showsDiscussions)
        }
    }

    private typealias Info = StepDetail

    func reviewStepDetails(phase: RemoteCardStepStyle.Phase, trigger: ReviewLaunchReason?,
                           reasons: [ReviewLaunchReason]) -> StepChain.Details {
        let job = row.latestJob.flatMap { $0.operationalExecution?.state.isActive == true ? $0 : nil }
        let readOnly = job?.readOnlyReview == true
        let scope = reviewScopeDetail(reasons: reasons, readOnly: readOnly)
        let previous = trigger.flatMap { reviewTriggerDetail($0) }
        switch phase {
        case .queued, .paused:
            let wait = phase == .queued ? LocalizedStringResource.AutomationTimeline.queueExplanation
                : .AutomationTimeline.pauseExplanation
            let current = Info(.AutomationTimeline.review, text: wait,
                               facts: [.init(.AutomationTimeline.reviewer, .localized((job?.key.assistant ?? assistant).displayName))])
            return .init(previous: previous, current: current, next: scope)
        default:
            return .init(previous: previous, current: scope, next: resultDetail(readOnly: readOnly))
        }
    }

    private var reviewHead: String? { activeReviewScope?.head ?? row.displayRequest?.sha }
    private var targetBranch: String? { activeReviewScope?.targetBranch ?? row.displayRequest?.targetBranch }

    private func reviewScopeDetail(reasons: [ReviewLaunchReason], readOnly: Bool) -> Info {
        let prior = reviewTimeline?.comparisonHead
        let explanation: LocalizedStringResource
        let approval = activeReviewScope?.approval
        if approval != nil {
            explanation = .AutomationTimeline.afterApprovalScope
        } else if readOnly {
            explanation = .AutomationTimeline.readOnlyScope
        } else if reasons.contains(.fullReview) {
            explanation = .AutomationTimeline.fullScope
        } else if reasons.contains(.targetChanged) {
            explanation = .AutomationTimeline.targetScope
        } else if reviewTimeline?.focus == .confirm {
            explanation = .AutomationTimeline.confirmScope
        } else if reviewTimeline?.focus == .discussions {
            explanation = .AutomationTimeline.discussionScope
        } else if let prior, prior != reviewHead {
            explanation = .AutomationTimeline.incrementalScope
        } else if reviewTimeline?.focus == .metadata || reasons.contains(.metadataChanged) || reasons.contains(.metadataCoverageMissing) {
            explanation = .AutomationTimeline.metadataScope
        } else if prior != nil || reasons.contains(.authorReplied) || reasons.contains(.discussionsChanged) {
            explanation = .AutomationTimeline.discussionScope
        } else {
            explanation = .AutomationTimeline.currentScope
        }
        var facts = [Info.Fact]()
        if let head = reviewHead { facts.append(.commit(.AutomationTimeline.reviewCommit, head)) }
        if let prior, prior != reviewHead, prior != approval?.head {
            facts.append(.commit(.AutomationTimeline.comparedWith, prior))
        }
        if let approved = approval?.head {
            facts.append(.commit(.AutomationTimeline.approvedRevision, approved))
        } else if let date = approval?.date {
            facts.append(.init(.AutomationTimeline.lastApproval, .date(date)))
        }
        if let source = activeReviewScope?.sourceBranch ?? row.displayRequest?.sourceBranch {
            facts.append(.init(.AutomationTimeline.sourceBranch, source))
        }
        if let targetBranch { facts.append(.init(.AutomationTimeline.targetBranch, targetBranch)) }
        if let base = activeReviewScope.map(\.base) ?? row.displayRequest?.evidenceTarget?.base {
            facts.append(.commit(.AutomationTimeline.diffBase, base))
        }
        return Info(.AutomationTimeline.reviewScope, text: explanation, facts: facts)
    }

    private func reviewTriggerDetail(_ trigger: ReviewLaunchReason) -> Info? {
        var facts = [Info.Fact]()
        let title: LocalizedStringResource
        let explanation: LocalizedStringResource?
        switch trigger {
        case .authorReplied, .discussionsChanged:
            title = trigger == .authorReplied ? .AutomationTimeline.authorReplied : .AutomationTimeline.discussionsChanged
            explanation = trigger == .authorReplied ? .AutomationTimeline.replyReason : .AutomationTimeline.discussionReason
        case .headChanged, .headChangedSameDiff, .pushedDuringReview:
            title = trigger == .pushedDuringReview ? .AutomationTimeline.pushDuringReview : .AutomationTimeline.newCommit
            explanation = trigger == .headChangedSameDiff ? .AutomationTimeline.replayedPatch
                : trigger == .pushedDuringReview ? .AutomationTimeline.interruptedByPush : .AutomationTimeline.codeReason
            if let prior = reviewTimeline?.comparisonHead, prior != reviewHead {
                facts.append(.commit(.AutomationTimeline.comparedWith, prior))
            }
            if let head = reviewHead { facts.append(.commit(.AutomationTimeline.reviewCommit, head)) }
        case .targetChanged:
            title = .AutomationTimeline.updatedTarget
            explanation = .AutomationTimeline.targetScope
            if let targetBranch { facts.append(.init(.AutomationTimeline.targetBranch, targetBranch)) }
        case .metadataChanged:
            title = .AutomationTimeline.titleOrDescriptionChanged
            explanation = .AutomationTimeline.metadataScope
        case .reviewRequested, .approvalRequested:
            title = trigger == .reviewRequested ? .AutomationTimeline.reviewRequested : .ReviewingContext.reviewingApprovalRequested
            explanation = .AutomationTimeline.requestReason
        case .fullReview:
            title = .AutomationProgress.reviewReasonFullReview
            explanation = .AutomationTimeline.fullReason
        default:
            return nil
        }
        let discussions = trigger == .authorReplied || trigger == .discussionsChanged
        guard let changes = reviewTimeline?.comments else {
            return Info(title, text: explanation, facts: facts, showsDiscussions: discussions)
        }
        let counts: MRCardMessage
        let total: Int
        let period: MRCardMessage?
        switch changes.summary {
        case .sinceReview(let added, let edited):
            let labels: [MRCardMessage?] = [
                added > 0 ? .localized(.AutomationTimeline.newComments(added)) : nil,
                edited > 0 ? .localized(.AutomationTimeline.editedComments(edited)) : nil
            ]
            counts = .joined(labels.compactMap { $0 }, .bullet)
            total = added + edited
            period = .localized(.AutomationTimeline.sinceReview)
        case .authorReplies(let threads, let replies):
            counts = .localized(.ReviewingContext.reviewingAuthorReplied(threads))
            total = replies
            period = nil
        }
        let comments = changes.samples.prefix(3).compactMap { sample -> Info.Comment? in
            guard let preview = activeReviewScope?.previews.first(where: { $0.id == sample.id }) else { return nil }
            let label: LocalizedStringResource = switch sample.kind {
            case .replyToYou: .AutomationTimeline.replyToYou
            case .newThread: .AutomationTimeline.newThread
            case .added: .AutomationTimeline.newComment
            case .edited: .AutomationTimeline.editedComment
            }
            return Info.Comment(noteID: preview.id, author: preview.author, label: label, excerpt: preview.excerpt)
        }
        if !discussions { facts.append(.init(.AutomationTimeline.discussions, counts)) }
        return .init(title: discussions ? counts : .localized(title),
                     explanation: discussions ? period : explanation.map(MRCardMessage.localized),
                     facts: facts, comments: comments, showsDiscussions: comments.count < total)
    }

    func resultDetail(readOnly: Bool) -> StepDetail {
        if readOnly { return Info(.AutomationTimeline.checkResult, text: .AutomationTimeline.readOnlyResult) }
        var facts = [Info.Fact]()
        if timelinePolicy.allowsDrafts {
            facts.append(.init(.AutomationTimeline.newDrafts, .localized(.AutomationTimeline.checkDraftsFirst)))
        }
        facts.append(.init(.AutomationTimeline.blockingFindings, .localized(.AutomationTimeline.approvalOnHold)))
        if timelinePolicy.approval {
            facts.append(.init(.AutomationTimeline.autoApproval, .localized(.AutomationTimeline.approvalChecks)))
        }
        return Info(.AutomationTimeline.checkResult, text: .AutomationTimeline.resultChecks, facts: facts)
    }

    var waitingForReplyDetails: StepChain.Details? {
        guard let activity = reviewingContext.activity, activity.isComplete, activity.hasOwnOpenThread else { return nil }
        let comments = activity.unansweredComments.map {
            Info.Comment(noteID: $0.id, author: $0.author, label: .AutomationTimeline.latestComment,
                         excerpt: $0.excerpt)
        }
        let previous = Info(title: .localized(.AutomationTimeline.youCommented), comments: comments,
                            showsDiscussions: comments.count < activity.ownOpenThreadCount)
        let current = Info(.AutomationTimeline.yourThreadsOpen(activity.ownOpenThreadCount),
                           text: .AutomationTimeline.awaitingReplyExplanation, showsDiscussions: true)
        return .init(previous: previous, current: current)
    }

    func verificationDetails(phase: RemoteCardStepStyle.Phase, canPublish: Bool) -> StepChain.Details {
        let current = Info(.AutomationTimeline.verifyDrafts, text: .AutomationTimeline.verificationScope)
        let next: Info
        if phase == .failed {
            next = Info(.AutomationTimeline.retryVerification, text: .AutomationTimeline.retryVerificationScope)
        } else if canPublish {
            next = Info(.AutomationTimeline.autoPublishIfEligible, text: .AutomationTimeline.publicationChecks)
        } else {
            next = Info(.AutomationTimeline.checkResult, text: .AutomationTimeline.verificationResult)
        }
        return .init(previous: Info(.AutomationTimeline.draftsSaved, text: .AutomationTimeline.privateDrafts),
                     current: current, next: next)
    }

    var pipelineDetail: StepDetail? {
        guard let request = row.currentPipelineRequest, let pipeline = request.headPipeline,
              let id = pipeline.id, let head = pipeline.sha, head == request.sha, head == row.displayRequest?.sha else { return nil }
        return Info(.AutomationTimeline.pipeline, facts: [
            .init(.AutomationTimeline.pipelineNumber, "#\(id)"),
            .init(.AutomationTimeline.sourceBranch, request.sourceBranch),
            .commit(.AutomationTimeline.pipelineCommit, head)
        ])
    }

    func retryDetails(_ plan: AssistantAutomaticRetryPolicy.Plan) -> StepChain.Details {
        let current = Info(.AutomationTimeline.retry(plan.attempt, AssistantAutomaticRetryPolicy.maximumRetries),
                           facts: [.init(.AutomationTimeline.scheduledTime, .date(plan.dueAt))])
        return .init(current: current, next: Info(.AutomationTimeline.recheckMR, text: .AutomationTimeline.retryConditions))
    }
}
