import Foundation
import Observation
import os
import Testing
@testable import MergeTether

@MainActor
struct BoardAttentionPresenterTests {
    private let account = GitLabAccountSession(host: "host", username: "me", revision: 1)
    private let nextSession = GitLabAccountSession(host: "host", username: "me", revision: 2)
    @Test(arguments: ["reply", "question"], ["current", "head", "body", "discussion", "catalog", "account"])
    func semanticOnlyAttentionRequiresTheCurrentAccountAndFeedbackContext(_ kind: String, _ context: String) throws {
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(#"{"project_id":1,"iid":2,"author":{"id":3,"username":"me","name":"Me"},"title":"Feature","web_url":"https://host/group/repo/-/merge_requests/2","state":"opened","draft":false,"sha":"head","source_branch":"feature","target_branch":"main","labels":[]}"#.utf8))
        var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: request.title,
            url: request.webURL, mergeRequest: request, isAuthored: true)
        item.observedDiscussionFingerprint = "conversation"
        item.authorFeedbackStatus = .init(head: context == "head" ? "old" : "head",
            fingerprint: context == "discussion" ? "old" : "conversation",
            semanticContextFingerprint: context == "body" ? "old" : request.semanticContextFingerprint,
            phase: .complete,
            codeReviewRequests: kind == "question" ? [.init(sourceNoteID: 20, sourceQuote: "Cover retries",
                kind: .potentialDefect, summary: "Check retry identity", question: "Does retrying preserve identity?")] : [],
            replyNoteIDs: kind == "reply" ? [20] : [])
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [],
            evidenceMatchesCatalogContext: context != "catalog")
        let result = BoardAttentionPresenter.project(.init(account: account, host: "host",
            username: context == "account" ? "other" : "me", rows: [
                .init(row: row, item: row.presented, confirmationState: nil, busy: false, automaticDraftIDs: [],
                    checking: false, automaticIntentIDs: [])
            ], proposals: [], otherTodos: [], inboxLoading: false, assessingMentionNoteIDs: [],
            assistantReady: true, assistantPreparing: true))
        #expect(UserAttentionSnapshot(candidates: result.candidates).hasAttention == (context == "current"))
    }

    @Test func confirmedAttentionIsObservableAndCannotCrossAnAccountEpoch() {
        let presenter = BoardAttentionPresenter()
        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = presenter.userAttention(account: account) } onChange: {
            changed.withLock { $0 = true }
        }
        presenter.updateAttention(.init(account: account, candidates: [
            .init(id: "mr", title: "Example", actions: [.init(reason: .drafts, token: "draft")])
        ]))
        #expect(changed.withLock { $0 })
        let confirmed = presenter.userAttention(account: account)
        presenter.updateAttention(.init(account: account, candidates: [
            .init(id: "mr", title: "Example", actions: [], working: true)
        ], checkingIDs: ["mr"]))
        #expect(presenter.userAttention(account: account) == confirmed)
        #expect(!presenter.userAttention(account: nextSession).hasAttention)
        #expect(!presenter.userAttention(account: nil).hasAttention)
        presenter.updateAttention(.init(account: nextSession))
        #expect(!presenter.userAttention(account: account).hasAttention)
    }

    @Test func unchangedAndStillCheckingAttentionDoNotWakeTheBoard() {
        let presenter = BoardAttentionPresenter()
        var input = ConfirmedAttentionSnapshot.Input(account: account, candidates: [
            .init(id: "mr", title: "Example", actions: [.init(reason: .drafts, token: "draft")])
        ])
        presenter.updateAttention(input)
        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = presenter.userAttention(account: account) } onChange: {
            changed.withLock { $0 = true }
        }
        presenter.updateAttention(input)
        #expect(!changed.withLock { $0 })
        input.candidates = [.init(id: "mr", title: "Checking", actions: [], working: true)]
        input.checkingIDs = ["mr"]
        presenter.updateAttention(input)
        #expect(!changed.withLock { $0 })
        input.checkingIDs = []
        presenter.updateAttention(input)
        #expect(changed.withLock { $0 })
        #expect(!presenter.userAttention(account: account).hasAttention)
    }

    @Test func aChangedExplanationInvalidatesTheCardWithoutReissuingAttention() throws {
        let presenter = BoardAttentionPresenter()
        var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: "Example",
            url: URL(string: "https://host/group/repo/-/merge_requests/2")!)
        item.drafts = attentionFixtureDrafts(1)
        func input(_ failure: String) throws -> ConfirmedAttentionSnapshot.Input {
            item.draftProofRecoveryFailure = failure
            let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [],
                attentionPresentation: .init(evidence: item, humanActionRequired: true, verifiesFeedback: false))
            let action = try #require(MRHumanAction(row: row, assistantReady: true))
            return .init(account: account, candidates: [
                .init(id: "mr", title: "Example", actions: [.init(reason: .drafts, token: "same")])
            ], humanActions: ["mr": action])
        }
        presenter.updateAttention(try input("Missing evidence"))
        let snapshot = OSAllocatedUnfairLock(initialState: false)
        let card = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = presenter.userAttention(account: account) } onChange: {
            snapshot.withLock { $0 = true }
        }
        withObservationTracking { _ = presenter.confirmedHumanAction(key: "mr", account: account) } onChange: {
            card.withLock { $0 = true }
        }
        presenter.updateAttention(try input("Missing evidence"))
        #expect(!card.withLock { $0 })
        presenter.updateAttention(try input("Verification failed"))
        #expect(card.withLock { $0 })
        #expect(!snapshot.withLock { $0 })
        #expect(presenter.confirmedHumanAction(key: "mr", account: nextSession) == nil)
    }

    @Test func projectionKeepsDraftContentIdentityAndAlreadyDecidedAutomaticOwnership() throws {
        var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: "Example",
            url: URL(string: "https://host/group/repo/-/merge_requests/2")!)
        item.mergeRequest = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(#"{"project_id":1,"iid":2,"author":{"id":3,"username":"author","name":"Author"},"title":"Example","web_url":"https://host/group/repo/-/merge_requests/2","state":"opened","draft":false,"sha":"head","source_branch":"feature","target_branch":"main","labels":[]}"#.utf8))
        item.drafts = [.init(id: 11, authorID: 7, note: "First reply", discussionID: "thread", position: nil)]
        func input(automatic: Set<Int> = [], checking: Bool = false, busy: Bool = false) -> BoardAttentionPresenter.ProjectionInput {
            .init(account: account, host: "host", username: "me", rows: [
                .init(row: .init(item: item, latestJob: nil, intents: []), item: item.presentingVerifiedAuthorFeedback(),
                    confirmationState: nil, busy: busy, automaticDraftIDs: automatic,
                    checking: checking, automaticIntentIDs: [])
            ], proposals: [], otherTodos: [], inboxLoading: false, assessingMentionNoteIDs: [],
                assistantReady: true, assistantPreparing: true)
        }
        let presenter = BoardAttentionPresenter()
        presenter.updateAttention(BoardAttentionPresenter.project(input()))
        let confirmed = presenter.userAttention(account: account)
        #expect(confirmed.hasAttention)
        #expect(!UserAttentionSnapshot(candidates: BoardAttentionPresenter.project(input(automatic: [11])).candidates).hasAttention)
        #expect(!UserAttentionSnapshot(candidates: BoardAttentionPresenter.project(input(busy: true)).candidates).hasAttention)
        item.drafts = [.init(id: 11, authorID: 7, note: "Edited reply", discussionID: "thread", position: nil)]
        presenter.updateAttention(BoardAttentionPresenter.project(input(checking: true)))
        #expect(presenter.userAttention(account: account) == confirmed)
        presenter.updateAttention(BoardAttentionPresenter.project(input()))
        #expect(presenter.userAttention(account: account).items.first?.signature != confirmed.items.first?.signature)
    }

    @Test func executionOwnsProgressWhileReadFailureKeepsTheConfirmedProjection() {
        var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: "Example",
            url: URL(string: "https://host/group/repo/-/merge_requests/2")!)
        item.draftProofRecoveryReadFailure = true
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [])
        let refreshing = BoardAttentionPresenter.RefreshState(catalogLoading: true, catalogReadFailed: true)
        #expect(BoardAttentionPresenter.attentionRefreshFailed(row: .init(row: row), refresh: refreshing))
        #expect(BoardAttentionPresenter.isRecheckingAttention(row: .init(row: row), refresh: refreshing))
        let executing = BoardAttentionPresenter.RowState(row: row, confirmationBusy: true)
        #expect(!BoardAttentionPresenter.attentionRefreshFailed(row: executing, refresh: refreshing))
        #expect(!BoardAttentionPresenter.isRecheckingAttention(row: executing, refresh: refreshing))
    }


    @Test func eachFailedReadIsNamedSoTheCardCanSayWhatFailed() {
        var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: "Example",
            url: URL(string: "https://host/group/repo/-/merge_requests/2")!)
        var feedback = AuthorFeedbackStatus(head: "a", fingerprint: "f", phase: .failed)
        feedback.isReadOnlyFailure = true
        feedback.failureCause = .assistantUnavailable
        feedback.failureReason = "unavailable"
        item.authorFeedbackStatus = feedback
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [])

        let single = BoardAttentionPresenter.attentionRefreshFailures(row: .init(row: row), refresh: .init())
        #expect(single.map(\.check) == [.reviewerFeedback])
        #expect(RefreshFailure.label(single) == String(localized: .AutomationProgress.progressRefreshFailedWithCause(
            String(localized: .AutomationProgress.progressRefreshFailedFeedback),
            String(localized: .AutomationProgress.progressFailureCauseAssistantUnavailable))))

        let several = BoardAttentionPresenter.attentionRefreshFailures(row: .init(row: row),
            refresh: .init(catalogReadFailed: true, workflowReadFailed: true))
        #expect(several.map(\.check) == [.reviewerFeedback, .workflow, .mergeRequests])
        #expect(RefreshFailure.label(several) == String(localized: .AutomationProgress.progressRefreshFailedCount(3)))
        let help = RefreshFailure.help(several) ?? ""
        #expect(help.contains(String(localized: .AutomationProgress.progressRefreshFailedWorkflow)))
        #expect(help.contains(String(localized: .AutomationProgress.progressRefreshFailedMergeRequests)))
        #expect(help.contains("unavailable"))
    }

    @Test func failureCausesAreClassifiedWithoutRawErrorText() {
        #expect(RefreshFailure.Cause(GlabError.timedOut) == .gitLabUnreachable)
        #expect(RefreshFailure.Cause(GlabError.network("dial tcp")) == .gitLabUnreachable)
        #expect(RefreshFailure.Cause(GlabError.notAuthenticated) == .gitLabSignIn)
        #expect(RefreshFailure.Cause(ReReviewVerifier.VerificationError.unavailable) == .assistantUnavailable)
        #expect(RefreshFailure.Cause(ReReviewVerifier.VerificationError.failed) == .assistantFailed)
        #expect(RefreshFailure.Cause(GlabError.decoding("x")) == nil)
    }
}
