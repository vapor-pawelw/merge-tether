import Foundation
import MergeTetherRemote

extension MRCardPresentation {
    struct ReviewSummary: Codable, Equatable, Sendable {
        let kind: RemoteReviewSummary.Kind
        let title: MRCardMessage
        var detail: MRCardMessage?
        var detailIsQuote = false
        var context: MRCardMessage?
        var noteID: Int?
        var showsChangesLink = false

        var remote: RemoteReviewSummary {
            .init(kind: kind, title: title.rendered, detail: detail?.rendered,
                  detailIsQuote: detailIsQuote, context: context?.rendered, noteID: noteID,
                  showsChangesLink: showsChangesLink)
        }
    }

    struct BoardFocus {
        let chain: StepChain?
        let review: ReviewSummary?
        let approvalChange: ReviewSummary?
        let pendingDrafts: MRPendingDraftsSummary?
        var summary: RemoteReviewSummary? { review?.remote }
        var approvalNotice: RemoteReviewSummary? { approvalChange?.remote }
    }

    func boardFocus(held: Bool = false) -> BoardFocus {
        let steps = held ? nil : stepChain
        let summary = held ? nil : reviewSummary(replacing: steps)
        return .init(chain: summary == nil ? steps : nil, review: summary, approvalChange: approvalChange(alongside: summary),
                     pendingDrafts: pendingDrafts(for: steps?.style))
    }

    /// A legacy no-objections review can still be waiting for unresolved discussions.
    /// A thread count alone says nothing about approval eligibility.
    var discussionsHoldAutoApproval: Bool {
        timelinePolicy.approval && row.evidenceMatchesCatalogContext && row.presented.approvalWaitingForReadiness
            && row.presented.reviewingProgress == .waitingForOtherDiscussions
            && reviewingContext.status == .waitingForOtherDiscussions
            && reviewingContext.activity?.isComplete == true && (reviewingContext.activity?.otherOpenThreadCount ?? 0) > 0
    }

    var suggestsApprovalRemoval: Bool { humanAction?.action == .reviewApprovalRemoval }

    private var countedRegression: ReviewSummary? {
        guard let finding = row.presented.evidence.reviewingAssessment?.approvalBlocker else { return nil }
        return .init(kind: .blocker, title: .localized(.ReviewingContext.reviewingApprovalDeltaBlocked),
                     detail: .postApprovalFinding(finding), context: .localized(.ReviewingContext.reviewingApprovalDeltaRemove))
    }

    /// Keep a change of approval visible without displacing an active review or its controls.
    private func approvalChange(alongside summary: ReviewSummary?) -> ReviewSummary? {
        guard allowsRemoval, !row.item.isAuthored, row.displayRequest?.isOpen == true,
              row.evidenceMatchesCatalogContext, !refreshFailed else { return nil }
        let scope: MRCardMessage? = activeReviewScope?.approval == nil ? nil : .localized(.AutomationTimeline.afterApprovalScope)
        if let loss = reviewingContext.approvalLoss {
            let reason: MRCardMessage = switch loss.reason {
            case .withdrawn: .localized(.ReviewingContext.reviewingApprovalWithdrawn)
            case .reset: .localized(.ReviewingContext.reviewingApprovalReset)
            case .unknown: .localized(.ReviewingContext.reviewingApprovalLost)
            }
            if let finding = loss.finding {
                let withdrawn = loss.reason == .withdrawn
                let title: LocalizedStringResource = withdrawn ? .ReviewingContext.reviewingApprovalWithdrawnAfterRegression
                    : .ReviewingContext.reviewingApprovalDeltaBlocked
                let fix = MRCardMessage.localized(.ReviewingContext.reviewingApprovalAwaitingFix)
                return .init(kind: .blocker, title: .localized(title), detail: .postApprovalFinding(finding),
                             context: withdrawn ? fix : .joined([reason, fix], .bullet))
            }
            return .init(kind: .context, title: reason, context: scope)
        }
        if let regression = countedRegression { return summary == regression ? nil : regression }
        if reviewingContext.postApproval == .unverified, reviewingContext.status == .verifying {
            return .init(kind: .context, title: .localized(.ReviewingContext.reviewingApprovalReviewScope),
                         context: .localized(.ReviewingContext.reviewingApprovalStillCounts))
        }
        if let scope {
            return .init(kind: .context, title: .localized(.ReviewingContext.reviewingApprovalReviewScope), context: scope)
        }
        return nil
    }

    /// Keep a known review prompt in place while the background check blocks starting work.
    var showsDisabledReviewStart: Bool {
        guard case .readCheck(let read, false) = cardActivity, read.refresh, !working, !refreshFailed,
              showsReviewAlongsideMerge, row.evidenceMatchesCatalogContext, !row.hasIndependentStoppedWork,
              !row.waitsForAssignmentClaim, humanAction == nil else { return false }
        return reviewingContext.status == .reviewNeeded && reviewingContext.nextStep == .runReview
    }

    /// Only the Reviewing lane replaces the detailed status with one board headline.
    private func reviewSummary(replacing steps: StepChain?) -> ReviewSummary? {
        guard allowsRemoval, !row.item.isAuthored, row.evidenceMatchesCatalogContext,
              !refreshFailed, !working, !row.waitsForAssignmentClaim, confirmationState?.failureMessage == nil,
              scheduledRetry == nil else { return nil }
        if suggestsApprovalRemoval { return countedRegression }
        if reviewingContext.postApproval == .unverified, reviewingContext.status == .reviewNeeded,
           humanAction == nil, !row.hasIndependentStoppedWork {
            return .init(kind: .action, title: .localized(.ReviewingContext.reviewingApprovalDeltaUnverified),
                         context: reviewActionMessage, showsChangesLink: true)
        }
        if showsReviewApprovalOutline, humanAction == nil, !row.hasIndependentStoppedWork,
           reviewingContext.nextStep == .monitoring, let activity = reviewingContext.activity, activity.isComplete,
           activity.openThreadCount + activity.otherOpenThreadCount > 0 {
            return .init(kind: .context, title: activity.afterApproval(blocksMerge: reviewingContext.discussionsBlockMerge))
        }
        if showsDisabledReviewStart { return reviewPrompt }
        guard boardPrimary == .workflow else { return nil }
        if let human = humanAction {
            switch human.kind {
            case .publication:
                guard let count = human.draftCountInMessage, human.summary == nil else { return nil }
                return .init(kind: .action, title: .localized(.AutomationTimeline.draftDecision(count)),
                    context: timelinePolicy.approval ? .localized(.AutomationTimeline.draftsBeforeApproval) : nil)
            case .approval:
                guard case .checked(true, false, false, nil) = row.presented.approvalObservation,
                      !showsReviewApprovalOutline, row.presented.reviewingProgress != .needsReview,
                      row.presented.metApprovalThreshold == nil || thresholdMatchesDiscussions else { return nil }
                return .init(kind: .action, title: .localized(.AutomationTimeline.readyToApprove),
                             context: approvalContext)
            case .uncheckedDrafts, .duplicateDrafts, .verificationFailure:
                // Retain a specific failure or a rejected reply instead of replacing its explanation.
                guard let steps, steps.style.replaces.contains(.attention) else { return nil }
                return .init(kind: .action, title: .localized(steps.steps[steps.current]),
                             context: human.kind == .duplicateDrafts ? .localized(.AutomationTimeline.replyPublished) : nil)
            case .commentReview:
                guard row.item.manualReplies == nil else { return nil }
                return .init(kind: .action, title: human.explanationMessage)
            case .intent where human.retryIntent?.kind == .review && human.retryIntent?.state == .pending:
                return reviewPrompt
            default: return nil
            }
        }
        if reviewingContext.status == .reviewNeeded, reviewingContext.nextStep == .runReview, !row.isDraft {
            return reviewPrompt
        }
        guard !row.hasIndependentStoppedWork, !showsReviewApprovalOutline, timelinePolicy.approval else { return nil }
        if let block = reviewingContext.approvalFindingBlock { return block.summary(in: reviewingContext) }
        if discussionsHoldAutoApproval, let activity = reviewingContext.activity {
            return .init(kind: .blocker, title: .localized(.AutomationTimeline.discussionsBlockApproval),
                         detail: .localized(activity.openThreadLabel),
                         context: reviewingContext.discussionsBlockMerge ? .localized(.ReviewingContext.reviewingDiscussionsBlockMerge) : nil,
                         noteID: activity.otherOpenThreadCount == 1 ? activity.otherOpenRootIDs.first : nil)
        }
        return nil
    }

    private var reviewPrompt: ReviewSummary {
        .init(kind: .action, title: .localized(.ReviewingContext.reviewingReviewNeeded), context: reviewActionMessage)
    }

    /// These buttons open the existing decision screens. They never perform an approval or publish drafts.
    var reviewDecisionLabel: LocalizedStringResource? {
        if suggestsApprovalRemoval { return nil }
        return switch humanAction?.kind {
        case .approval: .AutomationTimeline.approveReview
        case .publication, .uncheckedDrafts, .duplicateDrafts: .AutomationTimeline.reviewDraftDecision
        default: nil
        }
    }

    private var thresholdMatchesDiscussions: Bool {
        let item = row.presented
        guard item.reviewingProgress == .current, item.metApprovalThreshold != nil,
              let fingerprint = item.metThresholdDiscussionFingerprint,
              case .checked(true, _, _, nil) = item.approvalObservation else { return false }
        return fingerprint == item.observedActiveDiscussionFingerprint
    }

    private var approvalContext: MRCardMessage? {
        var parts = [MRCardMessage]()
        if let activity = reviewingContext.activity, activity.isComplete {
            let count = activity.openThreadCount + activity.otherOpenThreadCount
            if count > 0 {
                parts.append(.localized(activity.openThreadLabel))
                if thresholdMatchesDiscussions {
                    let roots = activity.openRootIDs.union(activity.otherOpenRootIDs)
                    let suggestion = count == 1 && row.presented.remainingApprovalFindings.contains {
                        $0.noteID.map(roots.contains) == true && ($0.level == .minorCode || $0.level == .nonCode)
                    }
                    parts.append(.localized(suggestion ? .AutomationTimeline.nonBlockingSuggestion
                        : .AutomationTimeline.nonBlockingThreads))
                }
            }
        }
        if reviewingContext.discussionsBlockMerge { parts.append(.localized(.ReviewingContext.reviewingDiscussionsBlockMerge)) }
        return .joined(parts)
    }

    func waitingForReplyDetail(others: Int) -> MRCardMessage? {
        var parts = [MRCardMessage]()
        if others > 0 {
            parts.append(.localized(.AutomationTimeline.otherOpenThreads(others)))
            if timelinePolicy.approval && thresholdMatchesDiscussions {
                let meaning: LocalizedStringResource = switch others {
                case 1: .AutomationTimeline.threadAllowsApproval
                case 2: .AutomationTimeline.bothAllowApproval
                default: .AutomationTimeline.threadsAllowApproval
                }
                parts.append(.localized(meaning))
            }
        }
        if reviewingContext.discussionsBlockMerge { parts.append(.localized(.ReviewingContext.reviewingDiscussionsBlockMerge)) }
        return .joined(parts)
    }
}

private extension ReviewingActivity {
    func afterApproval(blocksMerge: Bool) -> MRCardMessage {
        let count = openThreadCount + otherOpenThreadCount
        var parts = [MRCardMessage]()
        if ownOpenThreadCount > 0 {
            parts.append(.localized(.AutomationTimeline.yourThreadsOpen(ownOpenThreadCount)))
            if count > ownOpenThreadCount {
                parts.append(.localized(.AutomationTimeline.otherOpenThreads(count - ownOpenThreadCount)))
            }
        } else {
            parts.append(.localized(openThreadLabel))
        }
        if blocksMerge { parts.append(.localized(.AutomationTimeline.blocksMerge)) }
        return .joined(parts, .bullet)
    }

    var openThreadLabel: LocalizedStringResource {
        let count = openThreadCount + otherOpenThreadCount
        if count == 1 {
            if hasOwnOpenThread { return .AutomationTimeline.singleOwnThread }
            if let name = (openThreadPeople.first ?? otherOpenThreadPeople.first)?.messageName {
                return .AutomationTimeline.singleOpenThreadFrom(name)
            }
        }
        return .AutomationTimeline.openThreadsCount(count)
    }
}

private extension MergeRequestAttentionMonitor.ApprovalFindingBlock {
    @MainActor
    func summary(in review: ReviewingContext) -> MRCardPresentation.ReviewSummary {
        let single = issues.count == 1 ? issues.first : nil
        let title: LocalizedStringResource = switch single?.owner {
        case .viewer: .AutomationTimeline.yourFindingBlocksApproval
        case .reviewer(_, let name): .AutomationTimeline.findingBlocksApproval(name)
        case .unknown: .AutomationTimeline.findingsBlockApproval
        case nil: .AutomationTimeline.issuesBlockApproval(issues.count)
        }
        var context = [MRCardMessage]()
        if let activity = review.activity, activity.isComplete {
            if activity.openThreadCount > 0, activity.authorReplyCount == 0, activity.otherReplyCount == 0 {
                context.append(.localized(single?.owner == .viewer
                    ? .AutomationTimeline.awaitingAuthorReply : .AutomationTimeline.noReplyYet))
            }
            let others = activity.otherOpenRootIDs.subtracting(issues.compactMap(\.noteID)).count
            if others > 0 { context.append(.localized(.AutomationTimeline.otherOpenThreads(others))) }
        }
        if review.discussionsBlockMerge { context.append(.localized(.ReviewingContext.reviewingDiscussionsBlockMerge)) }
        return .init(kind: .blocker, title: .localized(title),
                     detail: single == nil ? attribution : single?.excerpt.map(MRCardMessage.source), detailIsQuote: single?.excerpt != nil,
                     context: .joined(context), noteID: single?.noteID)
    }

    /// Lead with the viewer's findings and bound the author list on busy reviews.
    private var attribution: MRCardMessage? {
        let groups = Dictionary(grouping: issues, by: \.owner)
        var parts = [MRCardMessage]()
        if let own = groups[.viewer] { parts.append(.localized(.AutomationTimeline.issuesFromYou(own.count))) }
        var seen = Set<Issue.Owner>()
        for issue in issues where parts.count < 2 {
            guard case .reviewer(_, let name) = issue.owner, seen.insert(issue.owner).inserted,
                  let count = groups[issue.owner]?.count else { continue }
            parts.append(.localized(.AutomationTimeline.issuesFrom(count, name)))
        }
        let remainder = issues.filter { $0.owner != .viewer && !seen.contains($0.owner) }.count
        guard !parts.isEmpty else { return nil }
        if remainder > 0 { parts.append(.localized(.AutomationTimeline.moreIssues(remainder))) }
        return .joined(parts, .bullet)
    }
}
