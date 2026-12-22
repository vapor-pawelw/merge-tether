import Foundation

public struct RemoteBoardCardTraits: Codable, Equatable, Sendable {
    public var needsAttention: Bool
    public var isNew: Bool
    /// Membership in the lower section, titled Drafts when the lane groups drafts.
    public var isInactive: Bool

    public init(needsAttention: Bool, isNew: Bool, isInactive: Bool) {
        self.needsAttention = needsAttention
        self.isNew = isNew
        self.isInactive = isInactive
    }
}

public struct RemoteBoardLaneFilter: Equatable, Sendable {
    public enum Card: Hashable, Sendable { case needsAttention, new, pinned }
    public enum Section: CaseIterable, Hashable, Sendable { case regular, inactive }

    public var cards: Set<Card>
    public var sections: Set<Section>
    public var isActive: Bool { !cards.isEmpty || !sections.isEmpty }

    public init(cards: Set<Card> = [], sections: Set<Section> = []) {
        self.cards = cards
        self.sections = sections
    }

    public func matches(_ card: RemoteCard) -> Bool {
        matches(needsAttention: card.boardTraits?.needsAttention ?? (card.needsAttention == true),
            isNew: card.boardTraits?.isNew == true, isPinned: card.pinned ?? (card.orderGroup?.pinned == true),
            isInactive: card.boardTraits?.isInactive == true)
    }

    public func matches(needsAttention: Bool, isNew: Bool, isPinned: @autoclosure () -> Bool,
                        isInactive: @autoclosure () -> Bool) -> Bool {
        let matchesCard = cards.isEmpty || (cards.contains(.needsAttention) && needsAttention)
            || (cards.contains(.new) && isNew) || (cards.contains(.pinned) && isPinned())
        return matchesCard && (sections.isEmpty || sections.contains(isInactive() ? .inactive : .regular))
    }
}

public enum BoardOrderInsertion: Equatable, Sendable {
    case before, after

    public func destination<ID: Equatable>(moving source: ID, beside anchor: ID, in order: [ID]) -> ID? {
        guard let start = order.firstIndex(of: source), let neighbor = order.firstIndex(of: anchor) else { return nil }
        let gap = self == .before ? neighbor : neighbor + 1
        // The existing move inserts the source at the destination's old index.
        let index = gap - (start < gap ? 1 : 0)
        return index == start ? nil : order[index]
    }
}

public struct RemoteBoardOrderGroup: Codable, Equatable, Sendable {
    public let automationEnabled: Bool
    public let pinned: Bool
    public let revision: String

    public init?(lane: RemoteLaneID, automationEnabled: Bool, pinned: Bool, cardIDs: [String],
                 isDraftSection: Bool? = nil) {
        // A whole group can switch sections without changing its members or their order.
        let section = isDraftSection.map { $0 ? "drafts" : "ready" } ?? String(automationEnabled)
        guard let revision = try? RemoteDigest.token(
            [lane.rawValue, section, String(pinned)] + cardIDs
        ) else { return nil }
        self.automationEnabled = automationEnabled
        self.pinned = pinned
        self.revision = revision
    }
}

public struct RemoteBoardOrderMove: Codable, Equatable, Sendable {
    public struct Source: Codable, Equatable, Sendable {
        public let cardID: String
        public let account: String
        public let hostSession: UUID
        public let revision: String
    }

    public let source: Source
    public let destinationID: String

    public init(source: Source, destinationID: String) {
        self.source = source
        self.destinationID = destinationID
    }
}

extension RemoteBoard {
    public func orderMove(from source: RemoteBoardOrderMove.Source, beside anchor: String,
                          insertion: BoardOrderInsertion) -> RemoteBoardOrderMove? {
        guard !partial, source.account == account, source.hostSession == hostSession,
              let lane = lanes.first(where: { $0.cards.contains { $0.id == source.cardID } }),
              let group = lane.cards.first(where: { $0.id == source.cardID })?.orderGroup,
              group.revision == source.revision else { return nil }
        let order = lane.cards.filter { $0.orderGroup == group }.map(\.id)
        return insertion.destination(moving: source.cardID, beside: anchor, in: order)
            .map { .init(source: source, destinationID: $0) }
    }

    public func orderSource(for card: RemoteCard) -> RemoteBoardOrderMove.Source? {
        guard !partial, let group = card.orderGroup,
              lanes.contains(where: { lane in
                  lane.cards.contains { $0.id != card.id && $0.orderGroup == group }
                      && lane.cards.contains { $0.id == card.id && $0.orderGroup == group }
              }) else { return nil }
        return .init(cardID: card.id, account: account, hostSession: hostSession, revision: group.revision)
    }

    public func permitsOrderMove(_ move: RemoteBoardOrderMove) -> Bool {
        let source = move.source
        guard !partial, source.account == account, source.hostSession == hostSession,
              source.cardID != move.destinationID else { return false }
        return lanes.contains { lane in
            guard let group = lane.cards.first(where: { $0.id == source.cardID })?.orderGroup,
                  group.revision == source.revision else { return false }
            return lane.cards.contains { $0.id == move.destinationID && $0.orderGroup == group }
        }
    }
}
