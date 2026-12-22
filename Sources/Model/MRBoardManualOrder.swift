import Foundation

enum MRBoardOrderingMethod: String {
    case manual, automatic
}

/// Saved positions and the last observed attention status belong to each authenticated MR.
struct MRBoardManualOrder: Codable, Equatable {
    typealias Target = MRAutomationScope.Target

    struct Group: Hashable {
        let reviewing: Bool
        let activity: MRBoardActivity
        let pinned: Bool

        var automationEnabled: Bool { activity.grouping == .withoutAutomation && activity.group == .regular }
    }

    struct Entry {
        let target: Target
        let group: Group
        let needsAttention: Bool
        var isNew = false

        /// Only the automation split promotes paused new reviews out of the lower section.
        var promotedReview: Bool { isNew && group.activity.group == .inactive }
        var activityGroup: MRBoardActivity.Group { promotedReview ? .regular : group.activity.group }

        // An ordinary snapshot belongs to a single account. Only the combined board
        // explicitly groups cards across its exact, currently visible sessions.
        var sessions: [CodeHostSession]? = nil
        enum Scope: Hashable {
            case single(CodeHostAccount)
            case connected([CodeHostSession])
        }

        struct MoveGroup: Hashable {
            let scope: Scope
            let group: Group
            let promotedReview: Bool
        }

        var moveGroup: MoveGroup {
            let scope: Scope
            if let sessions, sessions.contains(where: { $0.account.matches(target.account) }) {
                scope = .connected(sessions)
            } else {
                scope = .single(target.account)
            }
            return .init(scope: scope, group: group, promotedReview: promotedReview)
        }
    }

    private struct Card: Codable, Equatable {
        let target: Target
        var needsAttention: Bool
    }

    private var cards: [Card] = []

    func ranked(_ entries: [Entry]) -> [Entry] {
        let positions = Dictionary(cards.enumerated().map { ($0.element.target, $0.offset) },
            uniquingKeysWith: { first, _ in first })
        func rank(_ entry: Entry) -> (Int, Int, Int, Int, Int) {
            (entry.activityGroup.rawValue, entry.group.pinned ? 0 : 1,
             positions[entry.target] ?? Int.max, entry.target.projectID, entry.target.iid ?? 0)
        }
        return entries.sorted { rank($0) < rank($1) }
    }

    mutating func observe(_ entries: [Entry], promotesAttention: Bool) {
        let previous = Dictionary(cards.map { ($0.target, $0.needsAttention) },
            uniquingKeysWith: { first, _ in first })
        appendNewCards(entries)
        let current = Dictionary(entries.map { ($0.target, $0.needsAttention) },
            uniquingKeysWith: { first, _ in first })
        for index in cards.indices {
            if let needsAttention = current[cards[index].target] {
                cards[index].needsAttention = needsAttention
            }
        }

        guard promotesAttention else { return }
        let promoted = Set(entries.filter { $0.needsAttention && previous[$0.target] != true }.map(\.target))
        guard !promoted.isEmpty else { return }
        // Each group reads only its own cards from this list, so peers in other groups retain their order.
        cards = cards.filter { promoted.contains($0.target) } + cards.filter { !promoted.contains($0.target) }
    }

    mutating func move(_ source: Target, to destination: Target, in entries: [Entry]) -> Bool {
        guard source != destination,
              let dragged = entries.first(where: { $0.target == source }),
              let droppedOn = entries.first(where: { $0.target == destination }),
              dragged.moveGroup == droppedOn.moveGroup else { return false }

        appendNewCards(entries)
        guard let start = cards.firstIndex(where: { $0.target == source }),
              let end = cards.firstIndex(where: { $0.target == destination }) else { return false }
        let card = cards.remove(at: start)
        cards.insert(card, at: end)
        return true
    }

    /// Arrivals go below the cards that already need attention, on top of everything else.
    private mutating func appendNewCards(_ entries: [Entry]) {
        var known = Set(cards.map(\.target))
        var arrivals: [Card] = []
        var others: [Card] = []
        for entry in entries where known.insert(entry.target).inserted {
            let card = Card(target: entry.target, needsAttention: entry.needsAttention)
            if entry.isNew { arrivals.append(card) } else { others.append(card) }
        }
        let top = cards.firstIndex { !$0.needsAttention } ?? cards.count
        cards.insert(contentsOf: arrivals, at: top)
        cards.append(contentsOf: others)
    }
}
