import Foundation
import MergeTetherRemote

extension MRCardPresentation {
    struct BoardFocus {
        let chain: StepChain?
        let summary: RemoteReviewSummary?
        let pendingDrafts: MRPendingDraftsSummary?
    }

    func boardFocus(held: Bool = false) -> BoardFocus {
        let steps = held ? nil : stepChain
        let summary = held ? nil : reviewSummary(replacing: steps)
        return .init(chain: summary == nil ? steps : nil, summary: summary, pendingDrafts: pendingDrafts(for: steps?.style))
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

    /// Only the Reviewing lane replaces the detailed status with one board headline.
    private func reviewSummary(replacing steps: StepChain?) -> RemoteReviewSummary? {
        guard allowsRemoval, !row.item.isAuthored, row.evidenceMatchesCatalogContext,
              !refreshFailed, !working, !row.waitsForAssignmentClaim, confirmationState?.failureMessage == nil,
              scheduledRetry == nil else { return nil }
        if suggestsApprovalRemoval, let finding = row.presented.evidence.reviewingAssessment?.approvalBlocker {
            return .init(kind: .blocker, title: String(localized: .ReviewingContext.reviewingApprovalDeltaBlocked),
                         detail: finding.detail, context: String(localized: .ReviewingContext.reviewingApprovalDeltaRemove))
        }
        if reviewingContext.postApproval == .unverified, reviewingContext.status == .reviewNeeded,
           humanAction == nil, !row.hasIndependentStoppedWork {
            return .init(kind: .action, title: String(localized: .ReviewingContext.reviewingApprovalDeltaUnverified),
                         context: reviewActionReason, showsChangesLink: true)
        }
        if showsReviewApprovalOutline, humanAction == nil, !row.hasIndependentStoppedWork,
           reviewingContext.nextStep == .monitoring, let activity = reviewingContext.activity, activity.isComplete,
           activity.openThreadCount + activity.otherOpenThreadCount > 0 {
            return .init(kind: .context, title: activity.afterApproval(blocksMerge: reviewingContext.discussionsBlockMerge))
        }
        guard boardPrimary == .workflow else { return nil }
        if let human = humanAction {
            switch human.kind {
            case .publication:
                guard let count = human.draftCountInMessage, human.summary == nil else { return nil }
                return .init(kind: .action, title: String(localized: .AutomationTimeline.draftDecision(count)),
                    context: timelinePolicy.approval ? String(localized: .AutomationTimeline.draftsBeforeApproval) : nil)
            case .approval:
                guard case .checked(true, false, false, nil) = row.presented.approvalObservation,
                      !showsReviewApprovalOutline, row.presented.reviewingProgress != .needsReview,
                      row.presented.metApprovalThreshold == nil || thresholdMatchesDiscussions else { return nil }
                return .init(kind: .action, title: String(localized: .AutomationTimeline.readyToApprove),
                             context: approvalContext)
            case .uncheckedDrafts, .duplicateDrafts, .verificationFailure:
                // Retain a specific failure or a rejected reply instead of replacing its explanation.
                guard let steps, steps.style.replaces.contains(.attention) else { return nil }
                return .init(kind: .action, title: steps.labels[steps.current],
                             context: human.kind == .duplicateDrafts ? String(localized: .AutomationTimeline.replyPublished) : nil)
            case .commentReview:
                guard row.item.manualReplies == nil else { return nil }
                return .init(kind: .action, title: human.explanation)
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
            return .init(kind: .blocker, title: String(localized: .AutomationTimeline.discussionsBlockApproval),
                         detail: String(localized: activity.openThreadLabel),
                         context: reviewingContext.discussionsBlockMerge ? String(localized: .ReviewingContext.reviewingDiscussionsBlockMerge) : nil,
                         noteID: activity.otherOpenThreadCount == 1 ? activity.otherOpenRootIDs.first : nil)
        }
        return nil
    }

    private var reviewPrompt: RemoteReviewSummary {
        .init(kind: .action, title: String(localized: .ReviewingContext.reviewingReviewNeeded), context: reviewActionReason)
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

    private var approvalContext: String? {
        var parts = [String]()
        if let activity = reviewingContext.activity, activity.isComplete {
            let count = activity.openThreadCount + activity.otherOpenThreadCount
            if count > 0 {
                parts.append(String(localized: activity.openThreadLabel))
                if thresholdMatchesDiscussions {
                    let roots = activity.openRootIDs.union(activity.otherOpenRootIDs)
                    let suggestion = count == 1 && row.presented.remainingApprovalFindings.contains {
                        $0.noteID.map(roots.contains) == true && ($0.level == .minorCode || $0.level == .nonCode)
                    }
                    parts.append(String(localized: suggestion ? .AutomationTimeline.nonBlockingSuggestion
                        : .AutomationTimeline.nonBlockingThreads))
                }
            }
        }
        if reviewingContext.discussionsBlockMerge { parts.append(String(localized: .ReviewingContext.reviewingDiscussionsBlockMerge)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    func waitingForReplyDetail(others: Int) -> String? {
        var parts = [String]()
        if others > 0 {
            parts.append(String(localized: .AutomationTimeline.otherOpenThreads(others)))
            if timelinePolicy.approval && thresholdMatchesDiscussions {
                let meaning: LocalizedStringResource = switch others {
                case 1: .AutomationTimeline.threadAllowsApproval
                case 2: .AutomationTimeline.bothAllowApproval
                default: .AutomationTimeline.threadsAllowApproval
                }
                parts.append(String(localized: meaning))
            }
        }
        if reviewingContext.discussionsBlockMerge { parts.append(String(localized: .ReviewingContext.reviewingDiscussionsBlockMerge)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

private extension ReviewingActivity {
    func afterApproval(blocksMerge: Bool) -> String {
        let count = openThreadCount + otherOpenThreadCount
        var parts = [String]()
        if ownOpenThreadCount > 0 {
            parts.append(String(localized: .AutomationTimeline.yourThreadsOpen(ownOpenThreadCount)))
            if count > ownOpenThreadCount {
                parts.append(String(localized: .AutomationTimeline.otherOpenThreads(count - ownOpenThreadCount)))
            }
        } else {
            parts.append(String(localized: openThreadLabel))
        }
        if blocksMerge { parts.append(String(localized: .AutomationTimeline.blocksMerge)) }
        return parts.joined(separator: " · ")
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
    func summary(in review: ReviewingContext) -> RemoteReviewSummary {
        let single = issues.count == 1 ? issues.first : nil
        let title: LocalizedStringResource = switch single?.owner {
        case .viewer: .AutomationTimeline.yourFindingBlocksApproval
        case .reviewer(_, let name): .AutomationTimeline.findingBlocksApproval(name)
        case .unknown: .AutomationTimeline.findingsBlockApproval
        case nil: .AutomationTimeline.issuesBlockApproval(issues.count)
        }
        var context = [String]()
        if let activity = review.activity, activity.isComplete {
            if activity.openThreadCount > 0, activity.authorReplyCount == 0, activity.otherReplyCount == 0 {
                context.append(String(localized: single?.owner == .viewer
                    ? .AutomationTimeline.awaitingAuthorReply : .AutomationTimeline.noReplyYet))
            }
            let others = activity.otherOpenRootIDs.subtracting(issues.compactMap(\.noteID)).count
            if others > 0 { context.append(String(localized: .AutomationTimeline.otherOpenThreads(others))) }
        }
        if review.discussionsBlockMerge { context.append(String(localized: .ReviewingContext.reviewingDiscussionsBlockMerge)) }
        return .init(kind: .blocker, title: String(localized: title),
                     detail: single == nil ? attribution : single?.excerpt, detailIsQuote: single?.excerpt != nil,
                     context: context.isEmpty ? nil : context.joined(separator: " · "), noteID: single?.noteID)
    }

    /// Lead with the viewer's findings and bound the author list on busy reviews.
    private var attribution: String? {
        let groups = Dictionary(grouping: issues, by: \.owner)
        var parts = [String]()
        if let own = groups[.viewer] { parts.append(String(localized: .AutomationTimeline.issuesFromYou(own.count))) }
        var seen = Set<Issue.Owner>()
        for issue in issues where parts.count < 2 {
            guard case .reviewer(_, let name) = issue.owner, seen.insert(issue.owner).inserted,
                  let count = groups[issue.owner]?.count else { continue }
            parts.append(String(localized: .AutomationTimeline.issuesFrom(count, name)))
        }
        let remainder = issues.filter { $0.owner != .viewer && !seen.contains($0.owner) }.count
        guard !parts.isEmpty else { return nil }
        if remainder > 0 { parts.append(String(localized: .AutomationTimeline.moreIssues(remainder))) }
        return parts.joined(separator: " · ")
    }
}
