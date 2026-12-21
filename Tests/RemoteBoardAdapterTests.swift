import Foundation
import Testing
import MergeTetherRemote
@testable import MergeTether

@MainActor @Suite struct RemoteBoardAdapterTests {
    @Test(arguments: ["publication", "unchecked", "paused", "duplicate", "mixed", "recipient"])
    func draftAttentionShowsEachCountOnceWithoutHidingRecipientsOrWarnings(_ scenario: String) throws {
        let request = try MRDependencyPresentationTests().request(2, project: 1)
        var item = MergeRequestAttentionMonitor.Item(id: request.mergeRequestID, title: request.title,
            url: request.webURL, drafts: attentionFixtureDrafts(4), mergeRequest: request)
        if scenario == "unchecked" { item.requiresDiscussionRecheck = true }
        if scenario == "recipient" || scenario == "duplicate" {
            item.drafts[0] = .init(id: 1, authorID: 3, note: "Reply", discussionID: "thread", position: nil)
            if scenario == "recipient" {
                item.replyRecipients = ["thread": [.init(name: "Alex Example", username: "alex")]]
            } else {
                item.drafts = [item.drafts[0]]
                item.rememberPublishedReply(item.drafts[0])
            }
        }
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [],
            attentionPresentation: .init(evidence: item, humanActionRequired: true))
        let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row), allowsRemoval: true,
            assistantReady: true, automaticallyPublishedDraftIDs: scenario == "mixed" ? [1] : [],
            timelinePolicy: .init(enabled: scenario != "paused"))
        let card = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "me@host"), model: model)
        let text = try #require(card.presentation)
        #expect(card.needsAttention == true)
        #expect(card.detail == model.message)
        #expect(text.stepStyle == model.stepChain?.style)
        if scenario == "mixed" {
            #expect(text.steps?.first == "Review 3 drafts")
            #expect(text.pendingDrafts == "4 unpublished drafts")
        } else if scenario == "recipient" {
            #expect(text.pendingDraftsPeopleMessage?.people.first?.username == "alex")
            #expect(text.pendingDrafts?.contains("Alex Example") == true)
            #expect(text.pendingDrafts?.contains("4") == false)
        } else {
            #expect(text.pendingDrafts == nil)
        }
        if scenario == "unchecked" {
            #expect(card.detail == "4 comments still need verification before automatic publication.")
            #expect(text.steps == ["Drafts saved", "4 comments need verification"])
            #expect(text.timelineStyle?.titleIncludesStatus == true)
            #expect(text.timelineStyle?.badge == "Needs verification")
            #expect(text.timelineStyle?.replaces == [.attention])
            #expect(text.nextStep == nil)
            #expect(!card.actions.contains { $0.kind == .publish })
        }
        if scenario == "duplicate" {
            #expect(text.steps == ["Reply published", "1 duplicate draft"])
            #expect(text.timelineStyle?.replaces == [.attention])
            #expect(!card.actions.contains { $0.kind == .publish })
        }
        if scenario == "paused" {
            #expect(text.steps == nil && text.nextStep == nil)
        }
    }

    @Test(arguments: ["ready", "quickAction", "unchecked", "duplicate", "refresh", "neutral"])
    func phoneUsesMacCardActivityAndDraftOffer(_ scenario: String) throws {
        let request = try MRDependencyPresentationTests().request(2, project: 1)
        var evidence = MergeRequestAttentionMonitor.Item(id: request.mergeRequestID, title: request.title,
            url: request.webURL, drafts: attentionFixtureDrafts(1), mergeRequest: request)
        if scenario == "quickAction" { evidence.drafts[0] = evidence.drafts[0].replacingBody("/resolve") }
        if scenario == "unchecked" { evidence.requiresDiscussionRecheck = true }
        if scenario == "duplicate" {
            evidence.drafts[0] = .init(id: 1, authorID: 3, note: "Already sent", discussionID: "thread", position: nil)
            evidence.rememberPublishedReply(evidence.drafts[0])
        }
        let row = MergeRequestBoardSnapshot.Row(item: evidence, latestJob: nil, intents: [],
            attentionPresentation: .init(evidence: evidence, humanActionRequired: scenario != "neutral"))
        let mac = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: true, assistantReady: true, isRefreshingAttention: scenario == "refresh")
        let phone = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(evidence, account: "me@host"), model: mac)
        #expect(phone.presentation?.working == mac.working)
        #expect(phone.presentation?.status == mac.status)
        #expect(phone.actions.contains { $0.kind == .publish } == !mac.confirmationOffers.publishableDraftIDs.isEmpty)
        #expect(phone.actions.contains { $0.kind == .publish } == (scenario == "ready"))
        if mac.actionsBlocked { #expect(phone.actions.isEmpty) }
    }

    @Test(arguments: [false, true])
    func phoneOffersTheMacDraftShortcut(_ hasSideEffects: Bool) throws {
        let request = try MRDependencyPresentationTests().request(2, project: 1)
        var evidence = MergeRequestAttentionMonitor.Item(id: request.mergeRequestID, title: request.title,
            url: request.webURL, drafts: attentionFixtureDrafts(1), mergeRequest: request, isAuthored: true)
        if hasSideEffects { evidence.drafts[0] = evidence.drafts[0].replacingBody("/resolve") }
        let row = MergeRequestBoardSnapshot.Row(item: evidence, latestJob: nil, intents: [],
            attentionPresentation: .init(evidence: evidence, humanActionRequired: true))
        let original = RemoteBoardAdapter.card(evidence, account: "me@host")
        let phone = RemoteBoardAdapter.presentation(original, row: row)

        #expect(phone.primaryCTA?.title == String(localized: hasSideEffects
            ? .CommentReview.commentReviewReviewBeforePublishing : .CommentReview.commentReviewPublishAll))
        #expect(phone.primaryCTA?.actionID == (hasSideEffects ? nil : "publish"))
        #expect(phone.primaryCTA?.destination == (hasSideEffects ? .drafts : .actions))
    }

    @Test func startingAReceivedReviewBindsTheSamePendingIntentAsTheMac() {
        let intentID = UUID()
        let intent = RemoteAction(id: "intent:\(intentID)", kind: .prepare, token: "intent")
        let review = RemoteAction(id: "runReview", kind: .runReview, token: "manual")
        let card = RemoteCard(id: "mr:1:2", title: "MR", project: "repo", url: nil,
            actions: [intent, review], primaryCTA: .init(title: "Start review", destination: .actions))
        let phone = RemoteBoardAdapter.bindingPrimaryAction(card, humanAction: nil, nextStep: .runReview, pendingReviewID: intentID)
        #expect(phone.primaryCTA?.actionID == intent.id)
    }

    @Test func phoneKeepsRefreshFailureVisibleBesidePreservedAttention() throws {
        var evidence = try item()
        evidence.isAuthored = true
        let row = MergeRequestBoardSnapshot.Row(item: evidence, latestJob: nil, intents: [],
            attentionPresentation: .init(evidence: evidence, humanActionRequired: true))
        let mac = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: false, assistantReady: true,
            preservedHumanAction: MRHumanAction(row: row, assistantReady: true), refreshFailures: [.init(check: .mergeRequests)])
        let phone = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(evidence, account: "me@host"), model: mac)

        #expect(phone.needsAttention == true)
        #expect(phone.presentation?.status == mac.refreshFailureLabel)
    }

    @Test(arguments: ["assigned", "none", "unavailable"])
    func phoneCardCountsAssignedReviewersSeparatelyFromApprovalParticipants(_ scenario: String) throws {
        var item = try item()
        let request = try MRDependencyPresentationTests().request(2, project: 1, author: 30)
        let me = Todo.Author(id: 7, username: "me", name: "Reviewer", avatarURL: nil)
        let assigned = Todo.Author(id: 8, username: "assigned", name: "Assigned", avatarURL: nil)
        let outside = Todo.Author(id: 9, username: "outside", name: "Outside approver", avatarURL: nil)
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        if scenario != "unavailable" {
            json["reviewers"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(scenario == "assigned" ? [me, assigned, me] : []))
        } else { json.removeValue(forKey: "reviewers") }
        item.mergeRequest = try JSONDecoder().decode(GitLabMergeRequest.self, from: JSONSerialization.data(withJSONObject: json))
        item.approvalProgress = .init(completed: 2, required: 2, approvedBy: [me, outside])
        let card = RemoteBoardAdapter.card(item, account: "me@host")
        let projected = RemoteBoardAdapter.presentation(card, row: .init(item: item, latestJob: nil, intents: []))
        let expected: Int? = scenario == "assigned" ? 2 : (scenario == "none" ? 0 : nil)
        for candidate in [card, projected] {
            let encoded = try JSONEncoder().encode(candidate)
            let wire = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            let presentation = try #require(wire["presentation"] as? [String: Any])
            #expect(presentation["assignedReviewerCount"] as? Int == expected)
            #expect(try JSONDecoder().decode(RemoteCard.self, from: encoded).presentation?.assignedReviewerCount == expected)
        }
    }

    @Test(arguments: ["approved", "reset", "commented", "own", "unknown"])
    func phoneCardCarriesTheMacApprovalPeopleAndViewerState(_ scenario: String) throws {
        var item = try item()
        item.mergeRequest = try MRDependencyPresentationTests().request(2, project: 1, author: 30)
        item.isAuthored = scenario == "own"
        let viewer = Todo.Author(id: 7, username: "me", name: "Signed-in reviewer", avatarURL: URL(string: "https://gitlab.example.test/me.png"))
        let other = Todo.Author(id: 8, username: "other", name: "Other reviewer", avatarURL: nil)
        var progress = try #require(MergeRequestApprovalProgress(completed: scenario == "approved" || scenario == "own" ? 2 : 1,
            required: 2, approvedBy: scenario == "approved" || scenario == "own" ? [other, viewer] : [other]))
        progress.reviewHistory.activities[viewer.id] = .init(author: viewer,
            previouslyApproved: scenario == "reset", commented: scenario == "commented", changedAt: nil)
        item.approvalProgress = progress
        let card = RemoteBoardAdapter.card(item, account: scenario == "unknown" ? "@host" : "me@host")
        let wire = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(card)) as? [String: Any])
        let presentation = try #require(wire["presentation"] as? [String: Any])
        let people = try #require(presentation["approvalPeople"] as? [[String: Any]])
        let viewerFirst = scenario == "approved" || scenario == "reset"
        #expect(people.first?["id"] as? Int == (viewerFirst ? 7 : 8))
        #expect(presentation["viewerApprovalID"] as? Int == (viewerFirst ? 7 : nil))
        if viewerFirst {
            #expect(people.first?["status"] as? String == (scenario == "approved" ? "approved" : "previouslyApproved"))
        }
        #expect(card.approvals?.received == progress.completed)
        let presented = RemoteBoardAdapter.presentation(card, row: .init(item: item, latestJob: nil, intents: []))
        #expect(presented.presentation?.approvalPeople?.count == people.count)
        #expect(presented.presentation?.viewerApprovalID == (viewerFirst ? 7 : nil))
    }

    @Test func markReadyDoesNotDisconnectThePrimaryFeedbackAction() {
        let card = RemoteCard(id: "mr:1:2", title: "Draft: MR", project: "g/p", url: nil,
            actions: [.init(id: "prepare", kind: .prepare, token: "feedback"),
                      .init(id: "intent:conflict", kind: .prepare, token: "conflict"),
                      .init(id: "markReady", kind: .markReady, token: "ready")],
            primaryCTA: .init(title: "Handle feedback", destination: .feedback))
        let bound = RemoteBoardAdapter.bindingPrimaryAction(card, humanAction: .handleFeedback, actionID: "prepare", nextStep: .monitoring)
        #expect(bound.primaryCTA?.actionID == "prepare")
        #expect(bound.presentation?.secondaryCTA == nil)
        #expect(bound.actions == card.actions)
    }

    @Test func verificationRetriesHaveDistinctActionsWhenFailuresOverlap() throws {
        var item = try self.item()
        let request = try MRDependencyPresentationTests().request(2, project: 1)
        item.mergeRequest = request
        item.isAuthored = true
        item.authorFeedbackStatus = .init(head: request.sha!, fingerprint: "feedback", phase: .failed)
        item.draftProofRecoveryFailure = "Draft check failed"
        item.reReviewReadiness = .failed
        let card = RemoteBoardAdapter.card(item, account: "author7@\(request.webURL.host!)")
        let actions = card.actions.filter { $0.kind == .verify }

        #expect(Set(actions.map(\.id)) == ["verifyAuthorFeedback", "verifyDrafts", "verifyReReview"])
        #expect(Set(actions.compactMap(\.label)).count == 3)
        #expect(Set(actions.map(\.token)).count == 3)

        var presented = card
        presented.primaryCTA = .init(title: "Verify feedback again", destination: .feedback)
        let selected = RemoteBoardAdapter.bindingPrimaryAction(presented, humanAction: .verifyFeedback,
            actionID: "verifyAuthorFeedback", nextStep: .monitoring)
        #expect(selected.primaryCTA?.actionID == "verifyAuthorFeedback")

        item.draftProofRecoveryFailure = nil
        item.reReviewReadiness = nil
        let feedbackOnly = RemoteBoardAdapter.card(item, account: "author7@\(request.webURL.host!)")
        #expect(feedbackOnly.actions.filter { $0.kind == .verify }.map(\.id) == ["verifyAuthorFeedback"])
    }

    @Test(arguments: [AssistantJobExecution.State.succeeded, .failed])
    func failedFollowUpOffersBoundVerificationAndProjectsOnlyItsReviewComments(workerState: AssistantJobExecution.State) throws {
        let request = try MRDependencyPresentationTests().request(2, project: 1)
        let target = MRAutomationScope.Target(host: "gitlab.example.test", username: request.author.username, projectID: 1, iid: 2)
        let account = "\(target.username)@\(target.host)"
        var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: request.title,
            url: request.webURL, mergeRequest: request, isAuthored: true)
        item.observedDiscussionFingerprint = "observed"
        item.authorFeedbackStatus = .init(head: request.sha!, fingerprint: "observed",
            semanticContextFingerprint: request.semanticContextFingerprint, phase: .complete)
        var job = AssistantAutomationRunner.Handoff(id: UUID(), key: .init(assistant: .codex,
            work: .init(host: target.host, projectID: 1, iid: 2), username: target.username, workspace: "", access: .gitLabRead),
            title: "Handle feedback", prompt: "", createdAt: .now, allowsPush: false,
            feedbackNoteIDs: [42, 43],
            verifiedFeedbackNotes: [42: UserAttentionSnapshot.digest("9\nOriginal reviewer wording"),
                43: UserAttentionSnapshot.digest("9\ntoken: test-only-secret")],
            execution: .init(state: workerState), taskPrompt: "Handle feedback", mergeRequestURL: request.webURL, workflow: .followUp,
            expectedHeadSHA: request.sha)
        var intent = MRTodoIntent(id: UUID(), target: target, kind: .followUp, state: .failed,
            todoIDs: [5, 2], noteIDs: [42, 43], sourceEvents: [], request: request, headSHA: request.sha!, jobID: job.id,
            error: "The collected evidence was incomplete.\npassword: test-only-secret", updatedAt: .now)
        func recovery(_ item: MergeRequestAttentionMonitor.Item) throws -> MRHumanAction.FailedFollowUp {
            let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: job, intents: [intent])
            let action = try #require(MRHumanAction(row: row, assistantReady: true))
            return try #require(action.failedFollowUp(in: row, jobs: [job]))
        }
        let failed = try recovery(item)
        let card = RemoteBoardAdapter.card(item, account: account, failedFollowUp: failed)
        let verification = card.actions.first(where: \.isAuthorFeedbackVerification)
        let action = try #require(verification)
        #expect(action.label == String(localized: .AuthorFeedback.authorFeedbackRecheck))
        #expect(failed.prefersVerification == (workerState == .succeeded))
        #expect(failed.retryActionID == (workerState == .succeeded ? "intent:\(intent.id)" : "job:\(job.id)"))
        intent.updatedAt = intent.updatedAt.addingTimeInterval(1)
        let reread = RemoteBoardAdapter.card(item, account: account, failedFollowUp: try recovery(item))
        #expect(reread.actions.first(where: \.isAuthorFeedbackVerification)?.token == action.token)

        var details = RemoteMRDetails(checkedAt: .now, threads: [.init(id: "discussion/1", state: .open, notes: [
            .init(id: "42", author: "Reviewer", body: "Original reviewer wording", authorID: 9),
            .init(id: "43", author: "Reviewer", body: "token: test-only-secret", authorID: 9),
            .init(id: "44", author: "Reviewer", body: "Other feedback", authorID: 9)
        ])])
        details.discussionFingerprint = item.observedDiscussionFingerprint
        let projected = RemoteMRDetailSupplement.followUpRecovery(failed, details: details, request: request)
        #expect(projected.stage == (workerState == .succeeded ? .needsVerification : .stopped))
        #expect(projected.reason?.contains("test-only-secret") == false)
        #expect(projected.diagnostics?.contains("password: [redacted]") == true)
        #expect(projected.comments.map(\.id) == [42, 43])
        #expect(projected.comments.map(\.body) == ["Original reviewer wording", "token: [redacted]"])
        details.threads?[0].notes[0].body = "Edited wording"
        #expect(RemoteMRDetailSupplement.followUpRecovery(failed, details: details, request: request).comments[0].body == nil)
        details.discussionFingerprint = "different"
        #expect(RemoteMRDetailSupplement.followUpRecovery(failed, details: details, request: request).comments.allSatisfy { $0.body == nil })

        item.observedDiscussionFingerprint = "edited"
        let edited = try recovery(item)
        let updated = RemoteBoardAdapter.card(item, account: account, failedFollowUp: edited)
        #expect(updated.actions.first(where: \.isAuthorFeedbackVerification)?.token != action.token)
        #expect(RemoteBoardAdapter.intentActionToken(intent, item: item, account: account,
            configuration: "configuration", publication: "manual", failedFollowUp: failed)
            != RemoteBoardAdapter.intentActionToken(intent, item: item, account: account,
                configuration: "configuration", publication: "manual", failedFollowUp: edited))
        job.execution?.state = workerState == .succeeded ? .failed : .succeeded
        let changedJob = RemoteBoardAdapter.card(item, account: account, failedFollowUp: try recovery(item))
        #expect(changedJob.actions.first(where: \.isAuthorFeedbackVerification)?.token
            != updated.actions.first(where: \.isAuthorFeedbackVerification)?.token)
    }

    @Test func failedFollowUpUsesTheSelectedIntentDuringReadOnlyReconciliation() throws {
        let request = try MRDependencyPresentationTests().request(2, project: 1)
        let target = MRAutomationScope.Target(host: "gitlab.example.test", username: request.author.username, projectID: 1, iid: 2)
        var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: request.title,
            url: request.webURL, mergeRequest: request, isAuthored: true)
        item.observedDiscussionFingerprint = "current-discussion"
        item.authorFeedbackStatus = .init(head: request.sha!, fingerprint: "current-discussion",
            semanticContextFingerprint: request.semanticContextFingerprint, readOnlyReconciliation: true, phase: .checking)
        let reconciled = MRTodoIntent(id: UUID(), target: target, kind: .followUp, state: .failed,
            todoIDs: [], noteIDs: [42], sourceEvents: [], request: request, headSHA: request.sha!, jobID: nil, updatedAt: .now)
        let selected = MRTodoIntent(id: UUID(), target: target, kind: .followUp, state: .failed,
            todoIDs: [], noteIDs: [43], sourceEvents: [], request: request, headSHA: request.sha!, jobID: UUID(), updatedAt: .now)
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [reconciled, selected])
        let action = try #require(MRHumanAction(row: row, assistantReady: true))

        #expect(row.isReconciling(reconciled))
        #expect(action.retryIntent?.id == selected.id)
        #expect(action.failedFollowUp(in: row, jobs: [])?.intent.id == selected.id)
    }

    @Test func manualReReviewConfirmationIsLimitedToTheCurrentNonConcreteFailure() throws {
        var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: "MR",
            url: URL(string: "https://gitlab.example.test/g/p/-/merge_requests/2")!, isAuthored: true)
        item.mergeRequest = try MRDependencyPresentationTests().request(2, project: 1)
        item.reReviewFeedbackChecked = true
        item.reReviewFingerprint = "current"
        item.reReviewReadiness = .uncertain([.init(noteID: 42, reason: "The required test could not be verified.")])
        #expect(!RemoteBoardAdapter.card(item, account: "me").actions.contains { $0.kind == .reReview })

        item.reReviewReadiness = .failed
        let card = RemoteBoardAdapter.card(item, account: "me")
        let failed = try #require(card.actions.first { $0.kind == .reReview })
        #expect(failed.confirmationText?.contains(String(localized: .Menu.menuReReviewFailed)) == true)
        #expect(failed.confirmationText?.contains(String(localized: .Menu.menuReReviewConfirmMessage)) == true)

        var presented = card
        presented.primaryCTA = .init(title: "Retry re-review verification", destination: .feedback)
        let bound = RemoteBoardAdapter.bindingPrimaryAction(presented, humanAction: .retryReReview,
            actionID: MRVerificationRetry.reReview.rawValue, nextStep: .monitoring)
        #expect(bound.primaryCTA?.actionID == "verifyReReview")
    }

    @Test(arguments: [false, true])
    func markReadyIsTheShortcutOnlyWhenTheDraftHasNoReviewStep(_ hasDrafts: Bool) throws {
        let request = try MRDependencyPresentationTests().request(2, project: 1, draft: true)
        let item = MergeRequestAttentionMonitor.Item(id: request.mergeRequestID, title: request.title,
            url: request.webURL, drafts: hasDrafts ? attentionFixtureDrafts(1) : [], mergeRequest: request, isAuthored: true)
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [],
            attentionPresentation: .init(evidence: item, humanActionRequired: hasDrafts))
        let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: false, assistantReady: true)
        var card = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "me@host"), model: model)
        let ready = RemoteAction(id: "markReady", kind: .markReady, token: "checked")
        card.actions.append(ready)
        RemoteBoardAdapter.projectBoardActions(&card, model: model)
        #expect(model.boardPrimary == (hasDrafts ? .workflow : .markReady))
        #expect(card.primaryCTA?.actionID == (hasDrafts ? "publish" : ready.id))
        #expect(card.presentation?.secondaryCTA == nil)
        #expect(card.actions.contains(ready))
    }

    @Test func assistantSetupRemainsNavigationAndDoesNotBecomeARunCommand() {
        let card = RemoteCard(id: "mr:1:2", title: "MR", project: "g/p", url: nil,
            primaryCTA: .init(title: "Set up agent", destination: .setup))
        #expect(RemoteBoardAdapter.bindingPrimaryAction(card, humanAction: nil, nextStep: .runReview) == card)
    }

    @Test(arguments: ["retry", "verify", "draftVerification", "feedback", "intent", "review", "missing", "different"])
    func executableCTAsBindTheExactAvailableActionRatherThanOpeningGenericDetails(_ scenario: String) {
        // given
        let human: MRHumanAction.Action? = switch scenario {
        case "retry", "missing", "different": .retryRun
        case "verify": .verifyFeedback
        case "draftVerification": .retryDraftVerification
        case "feedback": .handleFeedback
        case "intent": .retryIntent
        default: nil
        }
        let kind: RemoteActionKind = scenario == "retry" || scenario == "missing" || scenario == "different" ? .retryJob
            : scenario == "verify" || scenario == "draftVerification" ? .verify
            : scenario == "review" ? .runReview : .prepare
        let id = scenario == "intent" ? "intent:fixture" : scenario == "review" ? "runReview" : "exact"
        var actions = [RemoteAction(id: id, kind: kind, token: "current")]
        if scenario == "missing" { actions = [] }
        if scenario == "different" { actions = [.init(id: "another", kind: kind, token: "other")] }
        if scenario == "retry" { actions.append(.init(id: "another", kind: kind, token: "other")) }
        if scenario == "intent" { actions.append(.init(id: "feedback", kind: .prepare, token: "other")) }
        let card = RemoteCard(id: "mr:1:2", title: "MR", project: "g/p", url: nil, actions: actions,
            primaryCTA: .init(title: "Run", destination: .overview))
        // when
        let bound = RemoteBoardAdapter.bindingPrimaryAction(card, humanAction: human, actionID: human == nil ? nil : id, nextStep: .runReview)
        // then
        #expect(bound.primaryCTA?.destination == .actions)
        #expect(bound.primaryCTA?.actionID == (["missing", "different"].contains(scenario) ? nil : id))
        if ["missing", "different"].contains(scenario) {
            #expect(bound.primaryCTA?.title == String(localized: .Remote.remoteActionOnMac))
        }
        #expect(bound.actions == actions)
    }

    @Test(arguments: ["command", "resolve", "both", "ordinary"])
    func phonePreviewCarriesDraftWarningsWithoutGrantingUnsafePublication(_ scenario: String) throws {
        var item = try item()
        item.mergeRequest = try MRDependencyPresentationTests().request(2, project: 1)
        item.drafts = [.init(id: 11, authorID: 3,
            note: scenario == "command" || scenario == "both" ? "Reply\n/merge" : "Reviewed reply",
            discussionID: "current-thread", resolveDiscussion: scenario == "resolve" || scenario == "both", position: nil)]
        let card = RemoteBoardAdapter.card(item, account: "me@host")
        let remote = try #require(card.drafts.first)
        let expected = DraftPublicationRisk(draft: item.drafts[0])?.messages.map { String(localized: $0) }
        #expect(remote.publicationWarnings == expected)
        #expect(remote.id == 11 && remote.context == "current-thread")
        #expect(card.actions.contains { $0.kind == .publish } == (scenario == "ordinary"))
        #expect(try JSONDecoder().decode(RemoteCard.self, from: JSONEncoder().encode(card)).drafts == card.drafts)
    }

    @Test func phoneBulkPublicationBindsTheDuplicateFilteredSelection() throws {
        var item = try item()
        item.mergeRequest = try MRDependencyPresentationTests().request(2, project: 1)
        item.drafts = [
            .init(id: 11, authorID: 3, note: "First reply", discussionID: "one", position: nil),
            .init(id: 12, authorID: 3, note: "First reply", discussionID: "one", position: nil),
            .init(id: 13, authorID: 3, note: "Second reply", discussionID: "two", position: nil),
        ]
        let original = RemoteBoardAdapter.card(item, account: "me@host")
        let originalPublish = try #require(original.actions.first { $0.kind == .publish })

        item.ownPublishedReplies = [.init(discussionID: "one", body: "First reply")]
        let narrower = RemoteBoardAdapter.card(item, account: "me@host")
        let narrowerPublish = try #require(narrower.actions.first { $0.kind == .publish })
        #expect(narrower.drafts == original.drafts)
        #expect(narrowerPublish.token != originalPublish.token)

        item.ownPublishedReplies?.insert(.init(discussionID: "two", body: "Second reply"))
        let duplicatesOnly = RemoteBoardAdapter.card(item, account: "me@host")
        #expect(duplicatesOnly.drafts == original.drafts)
        #expect(!duplicatesOnly.actions.contains { $0.kind == .publish })
    }

    @Test(arguments: ["target", "description", "head", "author"])
    func readOnlyDetailsBindEveryRelevantDisplayedContextEvenWithoutActions(_ change: String) throws {
        let source = try MRDependencyPresentationTests().request(2, project: 1)
        var fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(source)) as? [String: Any])
        switch change {
        case "target": fields["target_branch"] = "different-target"
        case "description": fields["description"] = "Edited description"
        case "head": fields["sha"] = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        case "author": fields["author"] = ["id": 10, "username": "other", "name": "Other"]
        default: break
        }
        let changed = try JSONDecoder().decode(GitLabMergeRequest.self, from: JSONSerialization.data(withJSONObject: fields))
        let before = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: source.title,
            url: source.webURL, mergeRequest: source)
        var after = before; after.mergeRequest = changed
        let card = RemoteBoardAdapter.card(before, account: "me@host")
        let other = RemoteBoardAdapter.card(after, account: "me@host")
        #expect(card.actions.isEmpty && other.actions.isEmpty)
        #expect(card.contextRevision != other.contextRevision)
        let session = UUID()
        let board = RemoteBoard(hostSession: session, account: "me@host", lanes: [.init(id: .own, cards: [card])])
        let request = try RemoteDetailRequest(card: card, board: board)
        let current = RemoteBoard(hostSession: session, account: "me@host", lanes: [.init(id: .own, cards: [other])])
        #expect(!request.matches(current))
    }

    @Test(arguments: ["reply", "replyDiscussions", "replyCapability", "question", "failed", "dependencies", "unavailable", "context", "staleCatalog", "train", "queued", "ready"])
    func phoneMergeReadinessExplainsTheExactHeldGateInsteadOfNeutralMonitoring(_ gate: String) throws {
        var request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(#"{"project_id":1,"iid":2,"author":{"id":3,"username":"me","name":"Me"},"title":"Feature","labels":[],"web_url":"https://gitlab.example.test/g/p/-/merge_requests/2","state":"opened","draft":false,"sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","source_project_id":1,"target_project_id":1,"source_branch":"feature","target_branch":"main","detailed_merge_status":"mergeable","has_conflicts":false,"user":{"can_merge":true}}"#.utf8))
        if gate == "train" {
            request.mergeTrainConflict = .init(context: .init(request), noteID: 10,
                sourceSHA: request.sha!, targetSHA: String(repeating: "b", count: 40))
        }
        if gate == "replyDiscussions" {
            let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(request))
            var fields = try #require(object as? [String: Any])
            fields["blocking_discussions_resolved"] = false
            request = try JSONDecoder().decode(GitLabMergeRequest.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        let approvals = try JSONDecoder().decode(GitLabMergeRequestApprovalState.self,
            from: Data(#"{"rules":[{"approvals_required":2,"approved":true}]}"#.utf8))
        let status = AuthoredMergeRequestStatus(request: request, approvals: approvals, discussionsResolved: gate != "replyDiscussions",
            projectRequiresResolvedDiscussions: true, autoMergeEnabled: false,
            dependencyReadiness: gate == "dependencies" ? .waitingForDependencies : .ready,
            action: gate == "replyCapability" ? nil : .enqueue, submissionState: gate == "queued" ? .queued : .none)
        var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: request.title,
            url: request.webURL, mergeRequest: request, isAuthored: true)
        item.observedDiscussionFingerprint = "current-conversation"
        if ["reply", "replyDiscussions", "replyCapability", "question", "failed"].contains(gate) {
            item.authorFeedbackStatus = .init(head: request.sha!, fingerprint: "current-conversation",
                semanticContextFingerprint: request.semanticContextFingerprint, phase: gate == "failed" ? .failed : .complete,
                codeReviewRequests: gate == "question" ? [.init(sourceNoteID: 20, sourceQuote: "Cover retries",
                    kind: .potentialDefect, summary: "Check retry context", question: "Does the retry preserve identity?")] : [],
                replyNoteIDs: ["reply", "replyDiscussions", "replyCapability"].contains(gate) ? [20] : [])
        }
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [],
            attentionPresentation: .init(evidence: item, humanActionRequired: false))
        let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row, assistantReady: true),
            allowsRemoval: false, assistantReady: true, mergeStatus: gate == "ready" ? status : nil)
        let original = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "me@gitlab.example.test"), model: model)
        #expect(original.presentation?.status == String(localized: .AutomationProgress.progressMonitoring))
        let card = RemoteBoardAdapter.mergePresentation(original, item: item, status: gate == "unavailable" ? nil : status,
            evidenceMatchesCatalogContext: gate != "context", hasCurrentCatalog: gate != "staleCatalog")
        if gate == "ready" {
            #expect(card == original)
            #expect(model.boardPrimary == .merge)
            var phone = card
            RemoteBoardAdapter.projectBoardActions(&phone, model: model)
            #expect(phone.primaryCTA == nil)
            let merge = RemoteAction(id: "enqueueMerge", kind: .enqueueMerge, token: "enqueue", label: "Add to merge train")
            phone.actions.append(merge)
            RemoteBoardAdapter.projectBoardActions(&phone, model: model)
            let shortcut = try #require(phone.primaryCTA)
            #expect(shortcut.title == merge.label)
            #expect(RemoteCardSelection(card: phone, cta: shortcut).action(in: phone) == merge)
            phone.removeActions { _ in true }
            #expect(phone.primaryCTA == nil)
        } else {
            let expected: LocalizedStringResource = switch gate {
            case "reply": ManualMergeBlocker.feedback(.reply).title
            case "replyDiscussions": ManualMergeBlocker.prerequisite(.discussions).title
            case "replyCapability": ManualMergeBlocker.capability.title
            case "question": ManualMergeBlocker.feedback(.codeReview).title
            case "failed": ManualMergeBlocker.feedback(.verificationFailed).title
            case "dependencies": ManualMergeBlocker.prerequisite(.dependencies).title
            case "train": .MergeActions.mergeActionsTrainRebaseConflict
            case "queued": .MergeActions.mergeActionsQueued
            case "context": ManualMergeBlocker.context.title
            default: ManualMergeBlocker.checking.title
            }
            #expect(card.presentation?.status == String(localized: expected))
            // The phone prints detail and status as separate lines; the blocker must appear once.
            #expect(card.detail != card.presentation?.status)
            #expect(!card.actions.contains { [.merge, .enqueueMerge].contains($0.kind) })
            if ["reply", "question", "failed"].contains(gate) { #expect(card.primaryCTA?.destination == .feedback) }
            if ["replyDiscussions", "replyCapability"].contains(gate) {
                #expect(card.presentation?.secondaryCTA == nil)
                #expect(!card.actions.contains { [.verify, .merge, .enqueueMerge, .resolveThreads].contains($0.kind) })
            }
            #expect(card.actions.filter { $0.kind == .verify }.map(\.id)
                == (gate == "failed" ? ["verifyAuthorFeedback"] : []))
            if gate == "train" { #expect(card.detail == request.mergeTrainConflict?.noteURL.absoluteString) }
        }
    }

    @Test(arguments: ["conflict", "unavailable", "uncertain"], ["same", "target", "description", "draft", "host", "author", "stale-catalog"])
    func mergeStatusForThePhoneRequiresTheDisplayedContext(_ reason: String, _ change: String) throws {
        // given
        let raw = #"{"project_id":1,"iid":2,"author":{"id":3,"username":"me","name":"Me"},"title":"Feature","description":"Checked","labels":[],"web_url":"https://gitlab.example.test/g/p/-/merge_requests/2","state":"opened","draft":false,"sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","source_project_id":1,"target_project_id":1,"source_branch":"feature","target_branch":"main","detailed_merge_status":"mergeable","has_conflicts":false,"user":{"can_merge":true}}"#
        var checked = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(raw.utf8))
        if reason == "conflict" {
            checked.mergeTrainConflict = .init(context: .init(checked), noteID: 10,
                sourceSHA: checked.sha!, targetSHA: String(repeating: "b", count: 40))
        }
        checked.mergeTrainEvidenceUnavailable = reason == "unavailable"
        let status = AuthoredMergeRequestStatus(request: checked, approvals: nil, discussionsResolved: true,
            projectRequiresResolvedDiscussions: true, autoMergeEnabled: false,
            submissionState: reason == "uncertain" ? .uncertain : .none)
        var fields = try #require(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        switch change {
        case "target": fields["target_branch"] = "parent"
        case "description": fields["description"] = "Edited"
        case "draft": fields["draft"] = true
        case "host": fields["web_url"] = "https://other.example.test/g/p/-/merge_requests/2"
        case "author": fields["author"] = ["id": 4, "username": "other", "name": "Other"]
        default: break
        }
        let displayed = try JSONDecoder().decode(GitLabMergeRequest.self, from: JSONSerialization.data(withJSONObject: fields))
        let item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: displayed.title,
            url: displayed.webURL, mergeRequest: displayed, isAuthored: true)
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [],
            evidenceMatchesCatalogContext: change != "stale-catalog")

        // when
        let bound = RemoteBoardAdapter.matchingMergeStatus(for: row, statuses: [status])

        // then
        #expect((bound != nil) == (change == "same"))
        if change == "same" {
            #expect(bound?.request.mergeTrainConflict == checked.mergeTrainConflict)
            #expect(bound?.request.mergeTrainEvidenceUnavailable == checked.mergeTrainEvidenceUnavailable)
            #expect(bound?.submissionState == status.submissionState)
        }
    }

    @Test func phoneShowsTheMacGlobalPauseUntilAutomationResumesWithoutBlockingManualReads() throws {
        let suite = "RemoteGlobalPauseTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        settings.onboardingCompleted = false
        settings.automation.applyPreset(.full, for: .codex)
        try #require(settings.save())
        let configured = settings.configuredAutomation
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        let glab = gitlab.service(host: "gitlab.example.test", username: "me")
        settings.glabPath = glab.glabPath
        settings.resolvedHost = glab.resolvedHost
        let session = UUID()
        func board() -> RemoteBoard {
            let monitor = TodoMonitorService(settings: settings, glab: glab)
            defer { monitor.stopTimer() }
            return RemoteBoardAdapter.board(monitor: monitor, session: session, account: "me@gitlab.example.test")
        }

        try #require(settings.setAutomationGloballyEnabled(false))
        let paused = board()
        #expect(paused.automationPaused == true)
        #expect(settings.configuredAutomation == configured)
        try #require(settings.setAutomationGloballyEnabled(true))
        let resumed = board()
        #expect(resumed.automationPaused == false)
        #expect(paused.partial == resumed.partial)
        #expect(gitlab.requests.isEmpty)
    }

    @Test func aSafetyStorageFailureIsVisibleWithoutInvalidatingManualReadiness() throws {
        let suite = "RemoteStorageStatusTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        settings.onboardingCompleted = false
        settings.automation.applyPreset(.manual, for: .codex)
        settings.save()
        let monitor = TodoMonitorService(settings: settings, glab: GlabService())
        defer { monitor.stopTimer() }
        let session = UUID()
        let ready = RemoteBoardAdapter.board(monitor: monitor, session: session, account: "me@host")
        let original = settings.automation
        settings.recordPersistenceFailure("mergeSubmissions")
        let paused = RemoteBoardAdapter.board(monitor: monitor, session: session, account: "me@host")
        let readyWire = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(ready)) as? [String: Any])
        let pausedWire = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(paused)) as? [String: Any])
        #expect(readyWire["automationPaused"] as? Bool == false)
        #expect(pausedWire["automationPaused"] as? Bool == true)
        #expect(ready.partial == false && paused.partial == false)
        #expect(settings.automation == original)
    }

    @Test func phoneCompletionBindsTheCurrentCommentReviewAndDiscussionText() throws {
        var item = try item()
        item.drafts = []
        item.mergeRequest = try MRDependencyPresentationTests().request(2, project: 1)
        item.requiresCommentReview = true
        item.observedDiscussionFingerprint = "comments"
        item.commentReviewSnapshot = CommentReviewSnapshot(request: item.mergeRequest, discussions: [])
        let pending = RemoteBoardAdapter.card(item, account: "me@gitlab.example.org")
        #expect(pending.actions.contains { $0.kind == .finishCommentReview })
        let displayed = RemoteBoardAdapter.presentation(pending, row: .init(item: item, latestJob: nil, intents: []))
        #expect(displayed.primaryCTA?.title == String(localized: .CommentReview.commentReviewFinish))
        item.observedDiscussionFingerprint = "changed comments"
        let changed = RemoteBoardAdapter.card(item, account: "me@gitlab.example.org")
        #expect(changed.actions != pending.actions)
        item.requiresCommentReview = false
        #expect(!RemoteBoardAdapter.card(item, account: "me@gitlab.example.org").actions.contains { $0.kind == .finishCommentReview })
    }

    @Test func phoneDeletionActionsAreBoundToEachExactDraft() throws {
        var item = try item()
        item.drafts = [.init(id: 11, authorID: 3, note: "Draft", discussionID: nil, position: nil)]
        let before = RemoteBoardAdapter.card(item, account: "me@gitlab.example.org")
        let deletion = try #require(before.actions.first { $0.kind == .deleteDraft })
        #expect(deletion.id == "deleteDraft:11")
        item.drafts = [.init(id: 11, authorID: 3, note: "Edited", discussionID: nil, position: nil)]
        #expect(RemoteBoardAdapter.card(item, account: "me@gitlab.example.org").actions.first { $0.kind == .deleteDraft }?.token != deletion.token)
    }
    @Test(arguments: ["head", "title", "discussion", "draftBody", "draftPosition", "draftResolution"])
    func changedWriteContextRejectsTheEarlierActionToken(_ change: String) async throws {
        var item = try item()
        item.mergeRequest = try MRDependencyPresentationTests().request(2, project: 1)
        let before = RemoteBoardAdapter.card(item, account: "me@host", extraActions: [.prepare])
        let action = try #require(before.actions.first { $0.kind == .prepare })
        let session = UUID()
        let initialBoard = RemoteBoard(hostSession: session, account: "me@host", lanes: [.init(id: .own, cards: [before])])
        let valid = await RemoteCommandGate(store: nil).execute(.init(hostSession: session, account: "me@host", cardID: before.id, actionID: action.id, token: action.token),
            board: initialBoard, pairingSession: session) { _, _ in .completed }
        #expect(valid.status == .completed)
        switch change {
        case "head", "title":
            var raw = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(item.mergeRequest)) as? [String: Any])
            raw[change == "head" ? "sha" : "title"] = "changed-context"
            item.mergeRequest = try JSONDecoder().decode(GitLabMergeRequest.self, from: JSONSerialization.data(withJSONObject: raw))
        case "discussion": item.observedDiscussionFingerprint = "new-discussion"
        case "draftBody":
            item.drafts = [.init(id: 11, authorID: 3, note: "Changed body", discussionID: nil, position: item.drafts[0].position)]
        case "draftPosition":
            item.drafts = [.init(id: 11, authorID: 3, note: item.drafts[0].note, discussionID: nil,
                position: .init(newPath: "Sources/Other.swift", newLine: 4, oldPath: nil, oldLine: nil))]
        case "draftResolution": item.drafts[0].resolveDiscussion = true
        default: Issue.record("Unknown context")
        }
        let after = RemoteBoardAdapter.card(item, account: "me@host", extraActions: [.prepare])
        let board = RemoteBoard(hostSession: session, account: "me@host", lanes: [.init(id: .own, cards: [after])])
        let stale = await RemoteCommandGate(store: nil).execute(.init(hostSession: session, account: "me@host", cardID: before.id, actionID: action.id, token: action.token),
            board: board, pairingSession: session) { _, _ in Issue.record("Stale action executed"); return .completed }
        #expect(stale.status == .changed)
    }

    @Test func optionalApprovalsKeepTheLegacyWireCountsValid() throws {
        var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: "Example",
            url: URL(string: "https://gitlab.example.org/g/p/-/merge_requests/2")!)
        item.approvalProgress = MergeRequestApprovalProgress(completed: 3, required: 0)
        let card = RemoteBoardAdapter.card(item, account: "me@gitlab.example.org")
        #expect(card.approvals?.completed == 0 && card.approvals?.required == 0)
        #expect(card.approvals?.received == 3)
        let decoded = try JSONDecoder().decode(RemoteCard.self, from: JSONEncoder().encode(card))
        #expect(decoded.approvals == card.approvals)
    }
    @Test func excessApprovalsKeepTheLegacyNumeratorBoundedAndTheCurrentNumeratorComplete() throws {
        var item = try item()
        item.approvalProgress = MergeRequestApprovalProgress(completed: 5, required: 2)
        let card = RemoteBoardAdapter.card(item, account: "me@host")
        #expect(card.approvals?.completed == 2 && card.approvals?.required == 2)
        #expect(card.approvals?.received == 5)
    }

    @Test func approvalCountChangesCannotInvalidateAnOtherwiseCurrentPhoneAction() throws {
        var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: "Example",
            url: URL(string: "https://gitlab.example.org/g/p/-/merge_requests/2")!)
        item.approvalProgress = MergeRequestApprovalProgress(completed: 1, required: 2)
        let before = RemoteBoardAdapter.card(item, account: "me@gitlab.example.org", extraActions: [.markDone])
        item.approvalProgress = MergeRequestApprovalProgress(completed: 2, required: 2)
        let after = RemoteBoardAdapter.card(item, account: "me@gitlab.example.org", extraActions: [.markDone])
        #expect(before.approvals != after.approvals)
        #expect(!before.actions.isEmpty && before.actions == after.actions)
        item.approvalProgress = nil
        #expect(RemoteBoardAdapter.card(item, account: "me@gitlab.example.org", extraActions: [.markDone]).actions == before.actions)
    }
    @Test func requiredApprovalProgressReachesThePhoneAsReadOnlyMetadata() throws {
        var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: "Example",
            url: URL(string: "https://gitlab.example.org/g/p/-/merge_requests/2")!)
        item.approvalProgress = MergeRequestApprovalProgress(completed: 1, required: 2)
        let card = RemoteBoardAdapter.card(item, account: "me@gitlab.example.org")
        #expect(card.approvals?.completed == 1 && card.approvals?.required == 2)
        #expect(card.actions.isEmpty)
        let decoded = try JSONDecoder().decode(RemoteCard.self, from: JSONEncoder().encode(card))
        #expect(decoded.approvals == card.approvals)
    }
    @Test(arguments: [AssistantJobExecution.State.failed, .blocked], ["completed", "unrelatedCompleted", "independentFailure", "obsoletePipeline", "obsoleteWithIndependentIntent"])
    func phoneActionsRespectCompletedHistoricalJobs(state: AssistantJobExecution.State, scenario: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "RemoteHistoricalJobTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        settings.automation.applyPreset(.manual, for: .codex)
        settings.onboardingCompleted = false
        var requestJSON = #"{"project_id":1,"iid":2,"author":{"id":3,"username":"me","name":"Me"},"title":"Example","web_url":"https://gitlab.example.org/group/project/-/merge_requests/2","state":"opened","draft":false,"sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","source_branch":"feature","target_branch":"main","labels":[],"has_conflicts":false,"blocking_discussions_resolved":true}"#
        if scenario.hasPrefix("obsolete") {
            requestJSON = requestJSON.replacingOccurrences(of: "\"labels\":[]", with:
                "\"labels\":[],\"head_pipeline\":{\"id\":10,\"project_id\":1,\"status\":\"success\",\"sha\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}")
        }
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(requestJSON.utf8))
        try Data(requestJSON.utf8).write(to: directory.appending(path: "mr.json"))
        let drafts = scenario == "independentFailure" ? "[]" : #"[{"id":11,"author_id":3,"note":"My manual draft"}]"#
        try Data(drafts.utf8).write(to: directory.appending(path: "drafts.json"))
        let executable = directory.appending(path: "glab")
        try Data("""
            #!/bin/sh
            root="${0%/*}"
            case "$*" in
              'config get host') printf '%s' 'gitlab.example.org' ;;
              'auth status') printf '%s' 'Logged in to gitlab.example.org as me' >&2 ;;
              'api /user '*) printf '%s' '{"id":3,"username":"me"}' ;;
              'api /merge_requests?scope=created_by_me&'*) printf '['; cat "$root/mr.json"; printf ']' ;;
              'api /projects/1/merge_requests/2 --hostname '*) cat "$root/mr.json" ;;
              'api /projects/1/merge_requests/2/draft_notes?'*) cat "$root/drafts.json" ;;
              *) printf '[]' ;;
            esac
            """.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        settings.glabPath = executable
        settings.resolvedHost = "gitlab.example.org"
        let work = AssistantAutomationRunner.MergeRequestWork(host: "gitlab.example.org", projectID: 1, iid: 2)
        var job = AssistantAutomationRunner.Handoff(id: UUID(), key: .init(assistant: .codex, work: work,
            username: "me", workspace: "", access: .gitLabRead), title: "Historical run", prompt: "Inspect",
            createdAt: Date(), allowsPush: false, execution: .init(state: state, error: "Historical failure"),
            taskPrompt: "Inspect", mergeRequestURL: request.webURL, expectedHeadSHA: request.sha)
        if scenario.hasPrefix("obsolete") {
            job.pipelineReservation = .init(host: work.host, projectID: 1, mergeRequestIID: 2, pipelineID: 10)
        }
        settings.assistantHandoffs = [job]
        let target = MRAutomationScope.Target(host: work.host, username: "me", projectID: 1, iid: 2)
        settings.mrActionIntents = [.init(id: UUID(), target: target, kind: .pipeline, state: scenario.hasPrefix("obsolete") ? .failed : .completed,
            todoIDs: [], noteIDs: [], sourceEvents: [], request: request, headSHA: request.sha!,
            jobID: scenario == "unrelatedCompleted" ? UUID() : job.id, updatedAt: Date())]
        if scenario == "independentFailure" || scenario == "obsoleteWithIndependentIntent" {
            settings.mrActionIntents.append(.init(id: UUID(), target: target, kind: .conflict, state: .failed,
                todoIDs: [], noteIDs: [], sourceEvents: [], request: request, headSHA: request.sha!,
                error: "Conflict verification failed", updatedAt: Date()))
        }
        let monitor = TodoMonitorService(settings: settings, glab: GlabService())
        defer { monitor.stopTimer() }
        await monitor.bootstrap()
        monitor.attention.refresh(host: work.host, username: "me", todos: [])
        let deadline = ContinuousClock.now + .seconds(5)
        while monitor.attention.isLoading, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(!monitor.attention.isLoading && !monitor.attention.hasError)
        let board = RemoteBoardAdapter.board(monitor: monitor, session: UUID(), account: "me@host")
        #expect(board.partial == false)
        let card = try #require(board.lanes.first { $0.id == .own }?.cards.first { $0.id == "mr:1:2" })
        let expectedDestination: RemoteCardCTA.Destination = switch scenario {
        case "completed", "obsoletePipeline", "obsoleteWithIndependentIntent": .drafts
        case "unrelatedCompleted": .actions
        default: monitor.availableAssistants.contains(settings.automation.assistant) ? .actions : .setup
        }
        #expect(card.needsAttention == true)
        #expect(card.primaryCTA?.destination == expectedDestination)
        #expect(card.actions.contains { $0.kind == .retryJob } == (scenario == "unrelatedCompleted"))
        if scenario == "obsoletePipeline" { #expect(!card.actions.contains { $0.kind == .prepare }) }

    }

    @Test func aPhoneMustCheckTheConcreteResolutionScopeBeforeReceivingAResolveCommand() throws {
        let suite = "RemoteResolutionPreview.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        settings.resolvedHost = "gitlab.example.test"
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        let glab = gitlab.service(host: "gitlab.example.test", username: "me")
        settings.glabPath = glab.glabPath
        let monitor = TodoMonitorService(settings: settings, glab: glab)
        defer { monitor.stopTimer() }
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(#"{"project_id":1,"iid":2,"author":{"id":3,"username":"me","name":"Me"},"title":"Feature","labels":[],"web_url":"https://gitlab.example.test/g/p/-/merge_requests/2","state":"opened","draft":false,"sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","source_project_id":1,"target_project_id":1,"source_branch":"feature","target_branch":"main","detailed_merge_status":"discussions_not_resolved","has_conflicts":false,"blocking_discussions_resolved":false,"user":{"can_merge":true}}"#.utf8))
        try #require(settings.bindAuthenticatedAccount(.init(host: "gitlab.example.test", username: "me", userID: 3)))
        var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: request.title, url: request.webURL,
            discussionObservation: .unresolvedIncoming, mergeRequest: request, isAuthored: true)
        let threads = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: Data(#"[{"id":"checked","notes":[{"id":10,"author":{"id":7},"body":"Please fix","system":false,"resolvable":true,"resolved":false},{"id":11,"author":{"id":3},"body":"Fixed and verified","system":false,"resolvable":true,"resolved":false}]}]"#.utf8))
        item.observedDiscussionFingerprint = ReviewVerdict.fingerprint(threads)
        let card = RemoteBoardAdapter.mergeActions(RemoteBoardAdapter.card(item, account: "me@host"),
            item: item, status: nil, monitor: monitor, account: "me@host")
        #expect(card.actions.contains { $0.kind == .checkThreads })
        #expect(!card.actions.contains { $0.kind == .resolveThreads })
        let prepared = ManualDiscussionResolution.Prepared(request: request, user: .init(id: 3, username: "me"), host: "gitlab.example.test",
            revision: glab.accountRevision, configuration: try MergeSubmissionFingerprint.configuration(settings),
            plan: ManualDiscussionResolution.plan(discussions: threads,
                assessment: .init(notes: [.init(noteID: 10, state: .addressed, reason: "Verified", publishedReplyNoteID: 11)]),
                authorID: 3, pendingDraftCount: 0), reviewFingerprint: item.observedDiscussionFingerprint)
        let checked = RemoteBoardAdapter.resolutionPreview(card, item: item, prepared: prepared, monitor: monitor)
        #expect(checked.actions.contains { $0.kind == .resolveThreads && $0.id == "resolveThreads:checked" && $0.confirmationText?.contains("Please fix") == true })
        let target = MRAutomationScope.Target.mergeRequest(host: "gitlab.example.test", username: "me", projectID: 1, iid: 2)
        try #require(settings.saveAgentContext("Verify compatibility", for: target))
        let fresh = RemoteBoardAdapter.mergeActions(RemoteBoardAdapter.card(item, account: "me@host"),
            item: item, status: nil, monitor: monitor, account: "me@host")
        #expect(fresh.actions.first { $0.kind == .checkThreads }?.token != card.actions.first { $0.kind == .checkThreads }?.token)
        let stale = RemoteBoardAdapter.resolutionPreview(fresh, item: item, prepared: prepared, monitor: monitor)
        #expect(!stale.actions.contains { $0.kind == .resolveThreads })
        try #require(settings.saveAgentContext("", for: target))
        settings.automation.autoMergeEnabled = true
        let changed = RemoteBoardAdapter.resolutionPreview(card, item: item, prepared: prepared, monitor: monitor)
        #expect(!changed.actions.contains { $0.kind == .resolveThreads })
    }

    @Test func phoneDraftsNameReplyRecipientsAndCardsSummarizePendingDrafts() throws {
        var item = try item()
        item.drafts = [.init(id: 11, authorID: 3, note: "Reply", discussionID: "thread", position: nil),
                       .init(id: 12, authorID: 3, note: "General", discussionID: nil, position: nil)]
        item.replyRecipients = ["thread": [.init(name: "Pragmatic Reviewer", username: "ext_pragmatic_pw1")]]
        let card = RemoteBoardAdapter.card(item, account: "me@host")
        #expect(card.drafts.first?.replyRecipients == [.init(name: "Pragmatic Reviewer", username: "ext_pragmatic_pw1")])
        #expect(card.drafts.first?.context == "thread")
        #expect(card.drafts.last?.replyRecipients == nil)
        let summary = String(localized: try #require(MRPendingDraftsSummary(item: item)).message)
        #expect(summary.contains("Pragmatic Reviewer") && !summary.contains("@"))
    }

    func item() throws -> MergeRequestAttentionMonitor.Item {
        var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: "Fix a crash",
            url: URL(string: "https://gitlab.example.org/group/project/-/merge_requests/2")!)
        item.drafts = try JSONDecoder().decode([GitLabDraftNote].self,
            from: Data(#"[{"id":11,"author_id":3,"note":"Please handle nil","position":{"new_path":"Sources/A.swift","new_line":12}}]"#.utf8))
        return item
    }
    @Test func cardPreservesTheExactDraftTextAndBindsActionsToAccountAndContext() throws {
        let item = try item()
        let card = RemoteBoardAdapter.card(item, account: "me@host", extraActions: [.prepare], context: ["head-v1"])
        #expect(card.id == "mr:1:2")
        #expect(card.title == "Fix a crash")
        #expect(card.drafts.first?.body == "Please handle nil")
        #expect(card.drafts.first?.context == "Sources/A.swift:12")
        let token = try #require(card.actions.first?.token)
        #expect(RemoteBoardAdapter.card(item, account: "other@host", extraActions: [.prepare], context: ["head-v1"]).actions.first?.token != token)
        #expect(RemoteBoardAdapter.card(item, account: "me@host", extraActions: [.prepare], context: ["head-v2"]).actions.first?.token != token)
        var edited = item
        edited.drafts = []
        #expect(RemoteBoardAdapter.card(edited, account: "me@host", extraActions: [.prepare], context: ["head-v1"]).actions.first?.token != token)
    }
    @Test func phoneUsesTheSameThreeLanesAndPinnedOrderingAsTheMacBoard() throws {
        let first = try item()
        var pinned = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 3), title: "Pinned MR",
            url: URL(string: "https://gitlab.example.org/group/project/-/merge_requests/3")!)
        pinned.isAuthored = true
        let proposal = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 4), title: "Review proposal",
            url: URL(string: "https://gitlab.example.org/group/project/-/merge_requests/4")!)
        let pin = try #require(BoardCardPin.mergeRequest(host: "gitlab.example.org", username: "me", projectID: 1, iid: 3))
        let board = MergeRequestBoardSnapshot(own: [first, pinned], reviewed: [], todos: [], attention: [proposal],
            handoffs: [], host: "gitlab.example.org", username: "me", pinnedCards: [pin])
        let other = board.otherCards(jobs: [], host: "gitlab.example.org", username: "me", pinnedCards: [pin])
        let phone = RemoteBoardAdapter.project(board: board, other: other, session: UUID(), account: "me@gitlab.example.org")
        #expect(phone.lanes.map(\.id) == [.own, .reviewed, .other])
        #expect(phone.lanes[0].cards.map(\.title) == board.own.map { $0.item.title })
        #expect(phone.lanes[0].cards.first?.title == "Pinned MR")
        #expect(phone.lanes[2].cards.map(\.title) == ["Review proposal"])
        #expect(phone.lanes[2].cards.first?.actions.isEmpty == true)
    }

    @Test func anAgentCardWithoutAGitLabLinkIsStillVisibleOnThePhone() throws {
        let work = AssistantAutomationRunner.MergeRequestWork(host: "gitlab.example.org", projectID: 1, iid: 2)
        let key = AssistantAutomationRunner.JobKey(assistant: .codex, work: work, username: "me", workspace: "", access: .gitLabRead)
        let job = AssistantAutomationRunner.Handoff(id: UUID(), key: key, title: "Inspect old job", prompt: "", createdAt: Date(), allowsPush: false)
        let pin = try #require(BoardCardPin.mergeRequest(host: work.host, username: "me", projectID: 1, iid: 2))
        let board = MergeRequestBoardSnapshot(own: [], reviewed: [], todos: [], attention: [], handoffs: [], host: work.host, username: "me")
        let phone = RemoteBoardAdapter.project(board: board, other: [.init(id: pin, content: .job(job))], session: UUID(), account: "me@host")
        #expect(phone.lanes[2].cards.map(\.title) == ["Inspect old job"])
    }

    @Test(arguments: [AssistantJobExecution.State.queued, .running],
          [(false, false), (false, true), (true, false), (true, true)])
    func activeOtherLaneJobsShareQueuedAndRunningProgress(
        state: AssistantJobExecution.State, variant: (proposal: Bool, review: Bool)
    ) throws {
        let (proposal, review) = variant
        let item = try item()
        let target = MRAutomationScope.Target(host: "gitlab.example.org", username: "me", projectID: 1, iid: 2)
        let job = AssistantAutomationRunner.Handoff(id: UUID(), key: .init(assistant: .codex,
            work: .init(host: target.host, projectID: 1, iid: 2), username: "me", workspace: "", access: .gitLabRead),
            title: review ? "Review" : "Follow-up", prompt: "", createdAt: Date(), allowsPush: false,
            execution: .init(state: state), mergeRequestURL: item.url, workflow: review ? .review : .followUp,
            reviewLaunchReasons: review ? [.authorReplied] : nil)
        let pin = try #require(BoardCardPin.mergeRequest(host: target.host, username: "me", projectID: 1, iid: 2))
        let content: MergeRequestBoardSnapshot.OtherCard.Content = proposal
            ? .proposal(.init(target: target, title: item.title, url: item.url, item: item, todos: [], intents: [], latestJob: job))
            : .job(job)
        let board = MergeRequestBoardSnapshot(own: [], reviewed: [], todos: [], attention: [], handoffs: [], host: target.host, username: "me")
        let startedAt = Date(timeIntervalSince1970: 1_000)
        let phone = RemoteBoardAdapter.project(board: board, other: [.init(id: pin, content: content)], session: UUID(), account: "me@host",
            processStarts: [job.id: startedAt])
        let card = try #require(phone.lanes[2].cards.first)
        let running = review ? "Running review · Codex" : "Handling feedback · Codex"
        #expect(card.presentation?.status == (state == .queued ? "Queued for agent · Codex" : running))
        #expect(card.presentation?.statusContext?.activityDetail == (review ? "The author replied to review comments" : nil))
        #expect(card.presentation?.statusContext?.activityStartedAt == (state == .running ? startedAt : nil))
        #expect(card.presentation?.statusSymbol == MRActionCTA.runReview.symbol)
        #expect(card.presentation?.working == true)
        #expect(card.needsAttention == false && card.primaryCTA == nil && card.actions.isEmpty)
    }

    private func projected(_ item: MergeRequestAttentionMonitor.Item,
                           jobs: [AssistantAutomationRunner.Handoff] = [], humanAttention: Bool? = nil) throws -> [String: Any] {
        let board = MergeRequestBoardSnapshot(own: item.isAuthored ? [item] : [], reviewed: item.isAuthored ? [] : [item], todos: [], attention: [],
            handoffs: jobs, host: "gitlab.example.org", username: "me",
            humanAttention: humanAttention == false ? .empty : nil)
        let phone = RemoteBoardAdapter.project(board: board, other: [], session: UUID(), account: "me@host")
        return try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(phone.cards[0])) as? [String: Any])
    }

    @Test func attentionAndReviewCommentsCTAReachThePhoneEvenWhenPublicationIsUnavailable() throws {
        var item = try item()
        item.isAuthored = true
        item.requiresDiscussionRecheck = true
        let card = try projected(item)
        #expect(card["needsAttention"] as? Bool == true)
        let cta = try #require(card["primaryCTA"] as? [String: Any])
        #expect(cta["title"] as? String == String(localized: .MRHumanAction.mrHumanActionActionReviewDrafts))
        #expect(cta["destination"] as? String == "drafts")
        let actions = try #require(card["actions"] as? [[String: Any]])
        #expect(actions.allSatisfy { $0["kind"] as? String == "deleteDraft" })
    }

    @Test func pipelineOwnershipOffersReviewHandoffWithoutInventingAWrite() throws {
        var item = try item()
        item.drafts = []
        item.isAuthored = true
        item.pipelineHandoffPending = true
        let card = try projected(item)
        #expect(card["needsAttention"] as? Bool == true)
        let cta = try #require(card["primaryCTA"] as? [String: Any])
        #expect(cta["title"] as? String == String(localized: .MRHumanAction.mrHumanActionActionReviewHandoff))
        #expect(cta["destination"] as? String == "actions")
        #expect((card["actions"] as? [Any])?.isEmpty == true)
    }

    @Test func neutralCardPreservesTheMacAttentionDecisionDespiteDrafts() throws {
        var item = try item()
        item.isAuthored = true
        let card = try projected(item, humanAttention: false)
        #expect(card["needsAttention"] as? Bool == false)
        #expect(card["primaryCTA"] == nil)
    }

    @Test func stoppedRunCarriesTheMacRetryCTAAndReason() throws {
        var item = try item()
        item.isAuthored = true
        let job = AssistantAutomationRunner.Handoff(id: UUID(), key: .init(assistant: .codex,
            work: .init(host: "gitlab.example.org", projectID: 1, iid: 2), username: "me", workspace: "", access: .gitLabRead),
            title: "Retry fixture", prompt: "", createdAt: Date(), allowsPush: false,
            execution: .init(state: .blocked, blocker: "Tests could not start."),
            taskPrompt: "Review this MR", mergeRequestURL: item.url)
        let card = try projected(item, jobs: [job])
        #expect(card["needsAttention"] as? Bool == true)
        #expect(card["detail"] as? String == "Tests could not start.")
        let cta = try #require(card["primaryCTA"] as? [String: Any])
        #expect(cta["title"] as? String == String(localized: .MRHumanAction.mrHumanActionActionRetryRun))
        #expect(cta["destination"] as? String == "assistantRuns")
        let presentation = try #require(card["presentation"] as? [String: Any])
        let secondary = try #require(presentation["secondaryCTA"] as? [String: Any])
        #expect(secondary["destination"] as? String == "assistantRuns")
    }

    @Test func workingAndPublishingCardsKeepReadOnlyContentWithoutOfferingATask() throws {
        var item = try item()
        item.isAuthored = true
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [],
            attentionPresentation: .init(evidence: item, humanActionRequired: true, verifiesFeedback: false))
        let original = RemoteBoardAdapter.card(item, account: "me@host", extraActions: [.prepare])
        #expect(!original.actions.isEmpty)
        let working = RemoteBoardAdapter.presentation(original, row: row, busy: true)
        #expect(working.needsAttention == false)
        #expect(working.actions.isEmpty)
        #expect(working.primaryCTA == nil)
        #expect(working.drafts == original.drafts)
        let publishing = RemoteBoardAdapter.presentation(original, row: row, confirmationState: .publishing)
        #expect(publishing.actions.isEmpty)
        #expect(publishing.primaryCTA == nil)
    }

    @Test func neutralReviewedCardUsesTheExactMacStatusAndNextStepTexts() throws {
        var item = try item()
        item.drafts = []
        item.reviewingProgress = .waitingForOtherDiscussions
        let card = try projected(item, humanAttention: false)
        let texts = try #require(card["presentation"] as? [String: Any])
        #expect(texts["status"] as? String == String(localized: .ReviewingContext.reviewingOtherThreadsOpen))
        #expect(texts["nextStep"] as? String == String(localized: .ReviewingContext.reviewingWaitingOtherThreads))
        #expect(card["detail"] as? String == "")
        let cta = try #require(card["primaryCTA"] as? [String: Any])
        #expect(cta["title"] as? String == String(localized: .ReviewingContext.reviewingViewDiscussions))
    }

    @Test(arguments: [false, true])
    func phoneTextsAreTheMacPresentationForHumanAndNeutralCards(_ needsAttention: Bool) throws {
        var item = try item()
        item.isAuthored = true
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [],
            attentionPresentation: .init(evidence: item, humanActionRequired: needsAttention, verifiesFeedback: false))
        let mac = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: false, assistantReady: true)
        let phone = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "me@host"), model: mac)
        #expect(phone.detail == mac.message)
        #expect(phone.needsAttention == (mac.humanAction != nil))
        #expect(phone.presentation?.status == mac.status)
        #expect(phone.presentation?.nextStep == mac.nextStep)
        #expect(phone.presentation?.chips.map(\.title) == mac.chips.map { String(localized: $0.title) })
        #expect(phone.primaryCTA?.title == mac.actionLabel.map { String(localized: $0) })
    }

    @Test func ownLaneDoesNotAcquireReviewedStatusFromAnAuthorsIdentity() throws {
        var item = try item()
        item.drafts = []
        let board = MergeRequestBoardSnapshot(own: [item], reviewed: [], todos: [], attention: [],
            handoffs: [], host: "gitlab.example.org", username: "me", humanAttention: .empty)
        let phone = RemoteBoardAdapter.project(board: board, other: [], session: UUID(), account: "me@host")
        let card = try #require(phone.lanes.first?.cards.first)
        #expect(card.presentation?.status == "Monitoring MR")
        #expect(card.presentation?.nextStep == nil)
        #expect(card.primaryCTA == nil)
    }

    @Test func dependencyCheckingKeepsTheMacSetupLabelUntilTheAssistantIsReady() throws {
        var item = try item()
        item.drafts = []; item.reviewingProgress = .needsReview
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [],
            attentionPresentation: .init(evidence: item, humanActionRequired: false, verifiesFeedback: false))
        let context = ReviewingContext(row: row, assistantReady: false, assistantChecking: true)
        #expect(context.nextStep == .runReview)
        let model = MRCardPresentation(row: row, reviewingContext: context, allowsRemoval: true, assistantReady: false)
        #expect(model.actionLabel.map { String(localized: $0) } == String(localized: .Board.boardCompactSetupCli))
    }

    @Test func sharedCardKeepsAnIndependentBlockedRunVisibleDuringDraftProofRecovery() throws {
        var item = try item()
        item.isAuthored = true
        item.draftProofRecoveryChecking = true
        item.authorFeedbackStatus = .init(head: item.mergeRequest?.sha ?? "head", fingerprint: "discussion", phase: .checking)
        let job = AssistantAutomationRunner.Handoff(id: UUID(), key: .init(assistant: .codex,
            work: .init(host: "gitlab.example.org", projectID: item.id.projectID, iid: item.id.iid),
            username: "me", workspace: "", access: .gitLabRead), title: "Independent fix", prompt: "Fix",
            createdAt: Date(), allowsPush: true, execution: .init(state: .blocked, blocker: "Tests could not run."),
            taskPrompt: "Fix", mergeRequestURL: item.url, expectedHeadSHA: item.mergeRequest?.sha)
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: job, intents: [])
        let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row), allowsRemoval: false, assistantReady: true)
        #expect(!model.busy)
        #expect(model.humanAction?.kind == .blockedRun)
        let phone = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "me@host"), model: model)
        #expect(phone.needsAttention == true)
        #expect(phone.primaryCTA != nil)
    }

    @Test func pipelineRefreshShowsSharedProgressUntilANewerPipelineIsVisible() throws {
        var item = try item()
        item.isAuthored = true
        item.drafts = []
        item.catalogIssues.insert(.failedPipeline)
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [],
            attentionPresentation: .init(evidence: item, humanActionRequired: false, verifiesFeedback: false))
        let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: false, assistantReady: true, automaticPipelineProgress: true)
        #expect(model.busy && model.working)
        #expect(model.status == "Handling pipeline")
        #expect(model.actionLabel == nil)
        #expect(model.chips.map { String(localized: $0.title) }.contains(String(localized: .PipelineAutomation.pipelineHandling)))
        #expect(!model.chips.map { String(localized: $0.title) }.contains(String(localized: .Board.boardCompactPipelineFailed)))
        let phone = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "me@host"), model: model)
        #expect(phone.needsAttention == false && phone.primaryCTA == nil)
        #expect(phone.presentation?.status == model.status)
    }

}
