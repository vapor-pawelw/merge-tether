import Foundation
import Testing
@testable import MergeTetherRemote

@Suite struct AgentContextTests {
    private func board(_ service: CodeHost) throws -> RemoteBoard {
        let url = service == .gitHub ? "https://github.example.org/org/app/pull/42"
            : "https://gitlab.example.org/org/app/-/merge_requests/42"
        var card = RemoteCard(id: service.scopedCardID("mr:1:42"), title: "Migration", project: "org/app",
            url: try #require(URL(string: url)), actions: [.init(id: RemoteCardChange.actionID, kind: .editCard, token: "current")])
        card.hasAgentContext = true
        return .init(hostSession: UUID(), account: "me@gitlab.example.org | me@github.example.org",
                     lanes: [.init(id: .reviewed, cards: [card])])
    }

    @Test(arguments: CodeHost.allCases)
    func contextIsNegotiatedAndBoundToTheCurrentAccountAndRequest(_ service: CodeHost) throws {
        let board = try board(service)
        let older = board.forClient(supportsCommentReview: true, supportsCardActions: true)
        #expect(older.cards[0].hasAgentContext == nil)
        #expect(older.cards[0].agentContextAction == nil)
        #expect(older.cards[0].detailContextDigest == board.cards[0].detailContextDigest)
        let modern = board.forClient(supportsCommentReview: true, supportsCardActions: true, supportsAgentContext: true)
        let target = try #require(RemoteAgentContextTarget(board: modern, card: modern.cards[0]))
        let request = RemoteMessage(type: .agentContextRequest, challenge: UUID(), agentContextTarget: target)
        let decoded = try JSONDecoder().decode(RemoteMessage.self, from: JSONEncoder().encode(request))
        #expect(decoded.agentContextTarget == target)
        #expect(target.card(in: modern)?.agentContextAction?.token == "current")
        #expect(target.card(in: older) == nil)
        var changed = board
        changed.hostSession = UUID()
        #expect(target.card(in: changed) == nil)
        changed = board
        changed.account = "another@example.org"
        #expect(target.card(in: changed) == nil)
        changed = board
        changed.partial = true
        #expect(target.card(in: changed) == nil)
        changed = board
        changed.lanes[0].cards[0].id = "mr:1:43"
        #expect(target.card(in: changed) == nil)
        changed = board
        changed.lanes[0].cards[0].url = URL(string: "https://other.example.org/org/app/pull/42")
        #expect(target.card(in: changed) == nil)
    }

    @Test func contextFitsTheEncryptedEnvelopeAndStaysOutOfReceipts() throws {
        let board = try board(.gitHub)
        let card = board.cards[0]
        let action = try #require(card.agentContextAction)
        let text = String(repeating: "\u{0001}", count: MRAgentContextSnapshot.maximumBytes)
        let context = MRAgentContextSnapshot(text: text, revision: UUID(), activityID: "current-review")
        let response = RemoteMessage(type: .agentContextResponse, challenge: UUID(), agentContext: context)
        let bytes = try JSONEncoder().encode(response)
        #expect(bytes.count <= RemoteCipher.maximumPayloadBytes)
        #expect(try JSONDecoder().decode(RemoteMessage.self, from: bytes).agentContext == context)

        let edit = RemoteAgentContextChange(text: text, expected: context, decision: .restart)
        let argument = try #require(edit.argument)
        #expect(RemoteAgentContextChange(argument: argument) == edit)
        let command = RemoteCommand(hostSession: board.hostSession, account: board.account, cardID: card.id,
            actionID: action.id, token: action.token, argument: argument)
        #expect(try JSONEncoder().encode(RemoteMessage(type: .command, command: command)).count <= RemoteCipher.maximumPayloadBytes)
        let receipt = command.receiptIdentity
        #expect(receipt.argument?.hasPrefix("sha256:") == true)
        #expect(receipt.argument?.utf8.count == 71)
        #expect(receipt.receiptIdentity == receipt)
        var different = command
        different.argument = RemoteAgentContextChange(text: "", expected: context, decision: .saveOnly).argument
        #expect(different.receiptIdentity != receipt)
    }

    @Test func invalidActivityConsentAndOversizedInputAreRejectedByBothPeers() throws {
        let idle = MRAgentContextSnapshot(text: "", revision: UUID(), activityID: nil)
        let busy = MRAgentContextSnapshot(text: "", revision: UUID(), activityID: "review")
        let invalid = [
            RemoteAgentContextChange(text: "x", expected: .init(text: "", revision: nil, activityID: nil), decision: .apply),
            RemoteAgentContextChange(text: "x", expected: idle, decision: .restart),
            RemoteAgentContextChange(text: "x", expected: idle, decision: .saveOnly),
            RemoteAgentContextChange(text: "x", expected: busy, decision: .apply),
            RemoteAgentContextChange(text: String(repeating: "ą", count: MRAgentContextSnapshot.maximumBytes / 2 + 1),
                expected: idle, decision: .apply)
        ]
        for edit in invalid {
            #expect(edit.argument == nil)
            let forged = String(decoding: try JSONEncoder().encode(edit), as: UTF8.self)
            #expect(RemoteAgentContextChange(argument: forged) == nil)
        }
    }

    @Test func contextMarkersCannotBreakAnOtherwiseValidBoardAtTheRelayLimit() throws {
        var board = try board(.gitLab)
        board.lanes[0].cards[0].hasAgentContext = nil
        let size = try JSONEncoder().encode(RemoteMessage(type: .snapshot, board: board)).count
        board.lanes[0].cards[0].detail = String(repeating: "x", count: RemoteCipher.maximumPayloadBytes - size)
        var oversized = board
        oversized.lanes[0].cards[0].hasAgentContext = true
        let result = RemoteMessage(type: .snapshot, board: oversized).fittingSnapshotMetadata()
        #expect(result.board == board)
        #expect(try JSONEncoder().encode(result).count <= RemoteCipher.maximumPayloadBytes)
    }
}
