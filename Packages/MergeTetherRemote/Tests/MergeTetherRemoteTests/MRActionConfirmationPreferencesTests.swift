import Foundation
import Testing
@testable import MergeTetherRemote

struct MRActionConfirmationPreferencesTests {
    @Test func recoveryRequiresAFreshExplicitChoiceEvenWhenRetryWasRemembered() throws {
        var action = RemoteAction(id: "job:1", kind: .retryJob, token: "job", confirmationID: "retryRun.review")
        let initial = RemoteCard(id: "mr:1:2", title: "Review", project: "g/p", url: nil, actions: [action])
        #expect(initial.offers(action, shownOn: initial, argument: nil))
        #expect(!initial.offers(action, shownOn: initial, argument: RemoteJobRecovery.suggested))
        action.jobRecovery = .init(acceptTitle: "Done", normalTitle: "Retry",
            destinations: [.init(id: "t3Code", title: "T3 Code")])
        var card = initial
        card.actions = [action]
        let current = try JSONDecoder().decode(RemoteCard.self, from: JSONEncoder().encode(card))
        #expect(action.suppressibleConfirmationID == nil)
        #expect(!current.offers(action, shownOn: card, argument: nil))
        #expect(!current.offers(action, shownOn: card, argument: "discuss:codexCLI"))
        #expect(!current.offers(action, shownOn: card, argument: "use another plan"))
        #expect(current.offers(action, shownOn: card, argument: RemoteJobRecovery.suggested))
        #expect(current.offers(action, shownOn: card, argument: RemoteJobRecovery.normal))
        #expect(current.offers(action, shownOn: card, argument: "discuss:t3Code"))
        #expect(!initial.offers(action, shownOn: card, argument: RemoteJobRecovery.suggested))
    }

    @Test func finishingDraftReviewDoesNotConfirmThatTheOwnerReplied() {
        let drafts = RemoteAction(id: "finishCommentReview", kind: .finishCommentReview, token: "drafts")
        let reply = RemoteAction(id: drafts.id, kind: drafts.kind, token: "reply",
            label: "I’ve replied. Continue", confirmationID: "finishCommentReview.manual-replies")
        #expect(drafts.suppressibleConfirmationID == "finishCommentReview")
        #expect(reply.suppressibleConfirmationID == "finishCommentReview.manual-replies")
        var olderMac = reply
        olderMac.confirmationID = nil
        #expect(olderMac.suppressibleConfirmationID != drafts.suppressibleConfirmationID)
    }

    @Test func remembersOnlyTheAcceptedActionWhenRequested() throws {
        let name = "MRActionConfirmationPreferencesTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = MRActionConfirmationPreferences(defaults: defaults)

        #expect(preferences.requiresConfirmation(for: "verifyFeedback"))
        preferences.accept("verifyFeedback", remember: false)
        #expect(preferences.requiresConfirmation(for: "verifyFeedback"))

        preferences.accept("verifyFeedback", remember: true)
        let reopened = MRActionConfirmationPreferences(defaults: try #require(UserDefaults(suiteName: name)))
        #expect(!reopened.requiresConfirmation(for: "verifyFeedback"))
        #expect(reopened.requiresConfirmation(for: "verifyReReview"))
        #expect(reopened.requiresConfirmation(for: "verifyFeedback.retry"))
    }

    @Test func confirmationIdentityKeepsDifferentActionsAndReviewModesSeparate() throws {
        let first = RemoteAction(id: "job:first", kind: .retryJob, token: "first", confirmationID: "retryRun.pipeline")
        let second = RemoteAction(id: "job:second", kind: .retryJob, token: "second", confirmationID: "retryRun.pipeline")
        let review = RemoteAction(id: "job:review", kind: .retryJob, token: "review", confirmationID: "retryRun.review.manual")
        let automaticReview = RemoteAction(id: "runReview", kind: .runReview, token: "review", confirmationID: "runReview.all")
        let manualReview = RemoteAction(id: "runReview", kind: .runReview, token: "review", confirmationID: "runReview.manual")

        #expect(first.suppressibleConfirmationID == second.suppressibleConfirmationID)
        #expect(first.suppressibleConfirmationID != review.suppressibleConfirmationID)
        #expect(automaticReview.suppressibleConfirmationID != manualReview.suppressibleConfirmationID)
        #expect(RemoteAction(id: "approve", kind: .approve, token: "approve").suppressibleConfirmationID == nil)

        let legacy = try JSONDecoder().decode(RemoteAction.self, from: Data("""
            {"id":"verifyDrafts","kind":"verify","token":"legacy"}
            """.utf8))
        #expect(legacy.suppressibleConfirmationID == "verify.verifyDrafts")
    }
}
