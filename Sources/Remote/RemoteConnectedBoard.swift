import Foundation
import MergeTetherRemote

extension TodoMonitorService {
    var remoteAccount: String { "\(glab.currentUsername ?? "")@\(glab.resolvedHost ?? "")" }
}

/// Capture the accounts visible to the phone independently of the Mac's filter.
/// The gate invalidates old commands on any login change, including A → B → A.
@MainActor
struct RemoteConnectedBoard {
    struct Identity: Equatable {
        let provider: CodeHost
        let account: String
        let revision: UInt64
        let user: Int?
    }

    let enabled: [TodoMonitorService]
    let filter: CodeHost?
    let monitors: [TodoMonitorService]

    init(_ monitor: TodoMonitorService, filter: CodeHost?) {
        let enabled = monitor.boardServices
        self.enabled = enabled
        if let filter, enabled.count > 1, let selected = enabled.first(where: { $0.provider == filter }) {
            self.filter = filter
            monitors = [selected]
        } else {
            self.filter = nil
            monitors = enabled
        }
    }

    var identities: [Identity] {
        monitors.map { .init(provider: $0.provider, account: $0.remoteAccount,
                             revision: $0.glab.accountRevision, user: $0.glab.authenticatedUserID) }
    }
    var account: String { monitors.map(\.remoteAccount).joined(separator: " | ") }
    var refreshed: Bool { !monitors.isEmpty && monitors.allSatisfy { $0.lastRefresh != nil } }
    var refreshing: Bool { monitors.contains { $0.isLoading || $0.attention.isLoading || $0.authoredMergeRequests.isLoading } }
    var inbox: RemoteInboxReadSelection? { .init(monitors.flatMap(\.inboxItems)) }
    func owner(of id: String) -> TodoMonitorService? {
        monitors.first { $0.provider == CodeHost.service(forCardID: id) }
    }

    func project(session: UUID, order: Bool, actions: Bool, reviews: Bool, ownHide: Bool = false,
                 businessDecisions: Bool = false) -> RemoteBoard {
        var boards = monitors.map { monitor in
            var board = RemoteBoardAdapter.board(monitor: monitor, session: session, account: monitor.remoteAccount,
                includesBoardOrder: order, includesCardActions: actions, includesReviewBoard: reviews, includesOwnHide: ownHide,
                includesBusinessDecisions: businessDecisions)
            if monitor.provider == .gitHub {
                for lane in board.lanes.indices {
                    board.lanes[lane].cards = board.lanes[lane].cards.map { Self.scoped($0, provider: .gitHub) }
                }
                board.hiddenReviews = board.hiddenReviews?.map { Self.scoped($0, provider: .gitHub) }
                board.hiddenOwn = board.hiddenOwn?.map { Self.scoped($0, provider: .gitHub) }
            }
            return board
        }
        guard !boards.isEmpty else {
            var empty = RemoteBoard(hostSession: session, account: "", partial: true, lanes: [])
            empty.connectedServices = []
            return empty
        }
        var result = boards.removeFirst()
        result.account = account
        result.connectedServices = enabled.map(\.provider)
        result.serviceFilter = filter
        guard !boards.isEmpty else { return result }
        for other in boards {
            result.partial = result.partial || other.partial
            if other.refreshing == true { result.refreshing = true }
            result.updatedAt = [result.updatedAt, other.updatedAt].compactMap { $0 }.min()
            if let hidden = other.hiddenReviews { result.hiddenReviews = (result.hiddenReviews ?? []) + hidden }
            if let hidden = other.hiddenOwn { result.hiddenOwn = (result.hiddenOwn ?? []) + hidden }
            for lane in other.lanes {
                if let index = result.lanes.firstIndex(where: { $0.id == lane.id }) {
                    result.lanes[index].cards += lane.cards
                } else { result.lanes.append(lane) }
            }
        }
        let combined = ConnectedBoard(monitors: monitors)
        var groups: [String: RemoteBoardOrderGroup] = [:]
        if order {
            for (moveGroup, entries) in Dictionary(grouping: combined.manualOrderEntries, by: \.moveGroup) {
                let ids = entries.compactMap { item -> String? in
                    guard let owner = monitors.first(where: { $0.glab.resolvedHost == item.target.host }) else { return nil }
                    return owner.provider.scopedCardID(RemoteBoardAdapter.boardOrderCardID(item.target))
                }
                let group = moveGroup.group
                let revision = RemoteBoardOrderGroup(lane: group.reviewing ? .reviewed : .own,
                    automationEnabled: group.automationEnabled, pinned: group.pinned, cardIDs: ids)
                for id in ids { groups[id] = revision }
            }
        }
        for index in result.lanes.indices {
            let rows: [MergeRequestBoardSnapshot.Row]
            switch result.lanes[index].id {
            case .own: rows = combined.own
            case .reviewed: rows = combined.reviewed
            default: continue
            }
            let positions = Dictionary(rows.enumerated().map { row in
                let id = row.element.displayURL.requestProvider.scopedCardID("mr:\(row.element.id.projectID):\(row.element.id.iid)")
                return (id, row.offset)
            }, uniquingKeysWith: min)
            if order {
                for card in result.lanes[index].cards.indices {
                    let id = result.lanes[index].cards[card].id
                    result.lanes[index].cards[card].orderGroup = groups[id]
                }
            }
            result.lanes[index].cards.sort { positions[$0.id, default: .max] < positions[$1.id, default: .max] }
        }
        result.inboxReadAction = result.partial ? nil : inbox?.action(hostSession: session, account: account)
        return result
    }

    static func scoped(_ card: RemoteCard, provider: CodeHost) -> RemoteCard {
        var copy = card
        copy.id = provider.scopedCardID(card.id)
        return copy
    }

    static func local(_ card: RemoteCard) -> RemoteCard {
        var copy = card
        copy.id = card.localID
        return copy
    }
}
