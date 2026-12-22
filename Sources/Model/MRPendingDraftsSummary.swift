import Foundation
import MergeTetherRemote

/// Unpublished drafts on an MR and the people whose threads they answer. Display only:
/// it never grants publication or resolution permission.
struct MRPendingDraftsSummary: Codable, Equatable, Sendable {
    let count: Int
    private let showsCount: Bool
    /// Other participants of threads that only have a draft reply so far, in thread order.
    let awaitingReply: [PersonIdentity]

    init?(item: MergeRequestAttentionMonitor.Item, countAlreadyShown: Int? = nil) {
        let count = max(item.draftCount, item.drafts.count)
        guard count > 0 else { return nil }
        self.count = count
        showsCount = count != countAlreadyShown
        var seen: Set<String> = []
        awaitingReply = item.drafts.compactMap(\.discussionID).flatMap { item.replyRecipients[$0] ?? [] }.filter {
            guard let key = $0.normalizedUsername?.lowercased() else { return false }
            return seen.insert(key).inserted
        }
        guard showsCount || !awaitingReply.isEmpty else { return nil }
    }

    private var draftCountMessage: LocalizedStringResource {
        count == 1 ? .Board.boardPendingDraftsSingle : .Board.boardPendingDrafts(count)
    }

    var peopleMessage: RemotePeopleMessage? {
        let prefix: LocalizedStringResource = showsCount
            ? .Board.boardPendingDraftsForPeoplePrefix(String(localized: draftCountMessage))
            : .AutomationTimeline.awaitingReply
        return .init(prefix, people: awaitingReply)
    }

    var message: LocalizedStringResource { peopleMessage?.resource ?? draftCountMessage }
}
