import Foundation
import Testing
@testable import MergeTetherRemote

struct RemoteBusinessDecisionTests {
    private func board() -> RemoteBoard {
        var card = RemoteCard(id: "mr:1:2:gh", title: "PR", project: "group/app",
            url: URL(string: "https://github.com/group/app/pull/2"))
        card.businessDecisions = .init(revision: "current", state: .compare, pending: 1, total: 2)
        return RemoteBoard(hostSession: UUID(), account: "me@host", lanes: [.init(id: .own, cards: [card])])
    }

    @Test func editorIsNegotiatedAndCannotFollowAChangedAccountOrRequest() throws {
        let board = board()
        let card = board.cards[0]
        let target = try #require(RemoteBusinessDecisionTarget(board: board, card: card))
        let action = try #require(card.businessDecisionAction)
        #expect(!card.actions.contains(action))
        #expect(card.commandActions.contains(action))
        #expect(target.card(in: board.forClient(supportsCommentReview: true)) == nil)
        #expect(target.card(in: board.forClient(supportsCommentReview: true, supportsBusinessDecisions: true)) != nil)
        for modify: (inout RemoteBoard) -> Void in [
            { $0.partial = true }, { $0.account = "other" }, { $0.hostSession = UUID() },
            { $0.lanes[0].cards[0].id = "mr:1:2" }, { $0.lanes[0].cards[0].url = URL(string: "https://example.test/other") }
        ] {
            var changed = board
            modify(&changed)
            #expect(target.card(in: changed) == nil)
        }
    }

    @Test func answerOnlyTravelsInTheCommandAndCannotApplyToANewerQuestion() throws {
        let board = board()
        var card = board.cards[0]
        let action = try #require(card.businessDecisionAction)
        let change = RemoteBusinessDecisionChange(recordID: UUID(), operation: .save(option: 2,
            detail: "private selection", activityID: "worker", restart: true))
        let argument = try #require(change.argument)
        #expect(RemoteBusinessDecisionChange(argument: argument) == change)
        #expect(card.offers(action, shownOn: card, argument: argument))
        let command = RemoteCommand(hostSession: board.hostSession, account: board.account, cardID: card.id,
            actionID: action.id, token: action.token, argument: argument)
        let receipt = command.receiptIdentity
        #expect(receipt.receiptIdentity == receipt)
        #expect(receipt.argument?.hasPrefix("sha256:") == true)
        #expect(!String(decoding: try JSONEncoder().encode(receipt), as: UTF8.self).contains("private selection"))
        card.businessDecisions = .init(revision: "changed", state: .review, pending: 1, total: 2)
        #expect(!card.offers(action, shownOn: board.cards[0], argument: argument))
        for operation: RemoteBusinessDecisionChange.Operation in [
            .save(option: -1, detail: nil, activityID: nil, restart: false),
            .save(option: 4, detail: nil, activityID: nil, restart: false),
            .save(option: nil, detail: " \n", activityID: nil, restart: false),
            .save(option: 1, detail: nil, activityID: nil, restart: true),
            .save(option: nil, detail: String(repeating: "a", count: 2_001), activityID: nil, restart: false)
        ] {
            let invalid = RemoteBusinessDecisionChange(recordID: UUID(), operation: operation)
            #expect(invalid.argument == nil)
            let raw = String(decoding: try JSONEncoder().encode(invalid), as: UTF8.self)
            #expect(RemoteBusinessDecisionChange(argument: raw) == nil)
        }
    }

    @Test func pagesFitRelayFramesAndNeverMixTwoRevisions() throws {
        let original = board()
        let target = try #require(RemoteBusinessDecisionTarget(board: original, card: original.cards[0]))
        let contents = Data(repeating: 42, count: RemoteBusinessDecisionPage.pageBytes + 1)
        let first = try #require(RemoteBusinessDecisionPage(request: .init(target: target), contents: contents))
        let wire = try JSONEncoder().encode(RemoteMessage(type: .businessDecisionPage, challenge: UUID(), businessDecisionPage: first))
        #expect(wire.count < RemoteCipher.maximumPayloadBytes)
        #expect(try JSONDecoder().decode(RemoteMessage.self, from: wire).businessDecisionPage == first)
        let next = RemoteBusinessDecisionRequest(target: target, offset: RemoteBusinessDecisionPage.pageBytes)
        let last = try #require(RemoteBusinessDecisionPage(request: next, contents: contents))
        let changed = try #require(RemoteBusinessDecisionPage(request: next, contents: contents + Data([1])))
        var buffer = Data()
        #expect(!last.appending(to: &buffer, expectedDigest: nil))
        #expect(first.appending(to: &buffer, expectedDigest: nil))
        #expect(!changed.appending(to: &buffer, expectedDigest: first.digest))
        #expect(last.appending(to: &buffer, expectedDigest: first.digest))
        #expect(buffer == contents)
        for offset in [-1, 1, contents.count, Int.max] {
            #expect(RemoteBusinessDecisionPage(request: .init(target: target, offset: offset), contents: contents) == nil)
        }
    }
}
