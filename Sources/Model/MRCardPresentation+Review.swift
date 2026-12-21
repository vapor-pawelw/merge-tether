import Foundation
import MergeTetherRemote

extension MRCardPresentation {
    /// Only the Reviewing lane replaces the detailed status with one board headline.
    var reviewSummary: RemoteReviewSummary? {
        guard allowsRemoval, !row.item.isAuthored, row.evidenceMatchesCatalogContext,
              !refreshFailed, !working, !row.waitsForAssignmentClaim, confirmationState?.failureMessage == nil,
              boardPrimary == .workflow, !row.hasIndependentStoppedWork else { return nil }
        guard humanAction == nil, !showsReviewApprovalOutline, timelinePolicy.approval,
              let block = reviewingContext.approvalFindingBlock else { return nil }
        return block.summary(in: reviewingContext)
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
                     detail: single == nil ? attribution : single?.summary,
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
