import Foundation

/// Keep an open editor bound to its original account and request across board updates.
public struct RemoteAgentContextTarget: Codable, Equatable, Identifiable, Sendable {
    public let hostSession: UUID
    public let account: String
    public let cardID: String
    public let url: URL
    public var id: String { cardID }

    public init?(board: RemoteBoard, card: RemoteCard) {
        guard let url = card.url else { return nil }
        hostSession = board.hostSession
        account = board.account
        cardID = card.id
        self.url = url
        guard self.card(in: board) != nil else { return nil }
    }

    public func card(in board: RemoteBoard) -> RemoteCard? {
        guard !board.partial, hostSession == board.hostSession, account == board.account else { return nil }
        return board.cards.first { $0.id == cardID && $0.url == url && $0.agentContextAction != nil }
    }
}

public extension RemoteCard {
    /// Reuse the Mac's card token without adding a second copy of it to every board snapshot.
    var agentContextAction: RemoteAction? {
        guard hasAgentContext != nil, id.hasPrefix("mr:"),
              let edit = actions.first(where: { $0.kind == .editCard && $0.id == RemoteCardChange.actionID }) else { return nil }
        return .init(id: RemoteActionKind.editAgentContext.rawValue, kind: .editAgentContext, token: edit.token)
    }
}

public struct RemoteAgentContextChange: Codable, Equatable, Sendable {
    public let text: String
    public let revision: UUID?
    public let activityID: String?
    public let decision: MRAgentContextDecision

    public init(text: String, expected: MRAgentContextSnapshot, decision: MRAgentContextDecision) {
        self.text = text
        revision = expected.revision
        activityID = expected.activityID
        self.decision = decision
    }

    private var isValid: Bool {
        guard revision != nil, text.utf8.count <= MRAgentContextSnapshot.maximumBytes else { return false }
        if let activityID {
            return !activityID.isEmpty && activityID.utf8.count <= 512 && decision != .apply
        }
        return decision == .apply
    }

    public var argument: String? {
        guard isValid, let bytes = try? JSONEncoder().encode(self) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    public init?(argument: String?) {
        guard let argument, argument.utf8.count <= RemoteCipher.maximumPayloadBytes,
              let value = try? JSONDecoder().decode(Self.self, from: Data(argument.utf8)),
              value.isValid else { return nil }
        self = value
    }
}
