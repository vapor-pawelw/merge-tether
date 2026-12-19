import Foundation

/// Immutable display values, never evidence for a command.
@MainActor
struct CommandCenterDisplayFrame {
    struct Inbox {
        let items: [MergeRequestBoardSnapshot.OtherCard]
        let triage: [MergeRequestBoardSnapshot.OtherCard]
        let jobs: [MergeRequestBoardSnapshot.OtherCard]
        let updates: [MergeRequestBoardSnapshot.OtherCard]
        // A GitHub thread can receive another event without changing its card ID.
        let notifications: [MergeRequestBoardSnapshot.OtherCard]

        init(items: [MergeRequestBoardSnapshot.OtherCard]) {
            self.items = items
            var triage: [MergeRequestBoardSnapshot.OtherCard] = []
            var jobs: [MergeRequestBoardSnapshot.OtherCard] = []
            var updates: [MergeRequestBoardSnapshot.OtherCard] = []
            var notifications: [MergeRequestBoardSnapshot.OtherCard] = []
            for item in items {
                switch item.content {
                case .proposal: triage.append(item)
                case .todo:
                    triage.append(item)
                    notifications.append(item)
                case .job: jobs.append(item)
                case .completion, .hiddenReview:
                    updates.append(item)
                    notifications.append(item)
                }
            }
            self.triage = triage
            self.jobs = jobs
            self.updates = updates
            self.notifications = notifications
        }
    }

    struct Detail {
        let row: MergeRequestBoardSnapshot.Row?
        let item: MergeRequestAttentionMonitor.Item
        let isReviewed: Bool

        init(item: MergeRequestAttentionMonitor.Item, board: MergeRequestBoardSnapshot, host: String?, username: String?) {
            let row = board.row(matching: item, host: host, username: username)
            let selected = row?.item ?? item
            self.row = row
            self.item = selected
            isReviewed = row != nil && board.isReviewed(selected)
        }
    }

    let board: MergeRequestBoardSnapshot
    let inbox: Inbox

    init(board: MergeRequestBoardSnapshot, jobs: [AssistantAutomationRunner.Handoff],
         host: String?, username: String?, pinnedCards: Set<BoardCardPin>) {
        self.board = board
        inbox = .init(items: board.otherCards(jobs: jobs, host: host, username: username, pinnedCards: pinnedCards))
    }
}

/// Only presentation values are combined. Numeric IDs belong to the session that produced a row.
@MainActor
struct ConnectedBoard {
    typealias Row = MergeRequestBoardSnapshot.Row
    let own: [Row]
    let reviewed: [Row]
    let otherMergeRequests: [Row]
    let inbox: CommandCenterDisplayFrame.Inbox
    let state: BoardRefreshState
    let inboxState: BoardRefreshState

    init(monitors: [TodoMonitorService]) {
        let frames = monitors.map(\.commandCenterDisplayFrame)
        let boards = frames.map(\.board)
        let settings = monitors.first?.settings
        func owner(of row: Row) -> TodoMonitorService? {
            monitors.first { session in
                guard let host = session.glab.resolvedHost, session.provider == row.displayURL.requestProvider else { return false }
                return row.displayURL.belongsToCodeHost(host)
            }
        }
        let sessions: [CodeHostSession] = monitors.compactMap { owner in
            guard let host = owner.glab.resolvedHost, let username = owner.glab.currentUsername,
                  owner.boardRefreshState == .current else { return nil }
            return .init(host: host, username: username, userID: owner.glab.authenticatedUserID, revision: owner.glab.accountRevision)
        }
        func rows(_ key: KeyPath<MergeRequestBoardSnapshot, [Row]>) -> [Row] {
            var ordered = Self.combinedRows(boards.map { $0[keyPath: key] },
                manualOrder: settings?.boardOrderingMethod == .manual ? settings?.boardManualOrder : nil,
                activity: { row in
                    owner(of: row)?.boardActivityGroup(for: row) ?? .regular
                }, pinned: { row in
                    guard let owner = owner(of: row),
                          let pin = BoardCardPin.mergeRequest(host: owner.glab.resolvedHost, username: owner.glab.currentUsername,
                            projectID: row.id.projectID, iid: row.id.iid) else { return false }
                    return owner.settings.boardPins.contains(pin)
                })
            if sessions.count > 1 {
                for index in ordered.indices { ordered[index].manualOrderEntry?.sessions = sessions }
            }
            return ordered
        }
        own = rows(\.own)
        reviewed = rows(\.reviewed)
        otherMergeRequests = rows(\.otherMergeRequests)
        inbox = .init(items: frames.flatMap(\.inbox.items))
        let states = monitors.map(\.boardRefreshState)
        state = states.contains(.current) ? .current : states.contains(.syncing) ? .syncing : .unavailable
        let inboxStates = monitors.map(\.inboxRefreshState)
        if inboxStates.contains(.unavailable) { inboxState = .unavailable }
        else if inboxStates.contains(.syncing) { inboxState = .syncing }
        else if inboxStates.contains(.partial) { inboxState = .partial }
        else { inboxState = .current }
    }

    var manualOrderEntries: [MRBoardManualOrder.Entry] {
        own.compactMap(\.manualOrderEntry) + reviewed.compactMap(\.manualOrderEntry)
    }

    static func combinedRows(_ lists: [[Row]], manualOrder: MRBoardManualOrder?,
                             activity: (Row) -> MRBoardActivity.Group, pinned: (Row) -> Bool) -> [Row] {
        let rows = lists.flatMap { $0 }
        guard lists.count > 1 else { return rows }
        if let manualOrder {
            let entries = rows.compactMap(\.manualOrderEntry)
            if entries.count == rows.count {
                let byTarget = Dictionary(zip(entries.map(\.target), rows), uniquingKeysWith: { first, _ in first })
                return manualOrder.ranked(entries).compactMap { byTarget[$0.target] }
            }
        }
        // Keep the relative order inside each service for ties.
        return rows.map { row in
            (row, (activity(row).rawValue, pinned(row) ? 0 : 1, row.needsAttention ? 0 : 1))
        }.sorted { $0.1 < $1.1 }.map(\.0)
    }
}

extension TodoMonitorService {
    var connectedBoard: ConnectedBoard { ConnectedBoard(monitors: visibleServices) }
    var showsConnectedRefreshProgress: Bool { boardServices.contains(where: \.showsGlobalRefreshProgress) }
    var connectedMenuStatus: GitLabMenuBarStatus {
        let statuses = boardServices.map(\.menuBarGitLabStatus)
        return statuses.first(where: \.hasWarning) ?? (statuses.contains(.syncing) ? .syncing : statuses.first ?? .setup)
    }

    func observeConnectedDrafts() async {
        await withTaskGroup(of: Void.self) { group in
            for monitor in boardServices {
                group.addTask { await monitor.attention.observePendingDrafts() }
            }
        }
    }
}
