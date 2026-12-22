import Foundation
import Observation
import SwiftUI
import Testing
import MergeTetherRemote
@testable import MergeTether

@MainActor
@Suite struct ConfirmationQueueTests {
    @Test(arguments: ["confirmed", "own-reply", "changed", "draft", "account", "head"])
    func disabledCommentsWaitForAnExplicitReplyConfirmationBeforeReReview(_ change: String) async throws {
        let harness = try makeHarness(assistantWorked: false, authored: true)
        defer { harness.monitor.automationConfigurationChanged(); harness.cleanUp() }
        try prepareAuthoredFeedback(harness)
        try harness.write("drafts.json", "[]")
        harness.settings.automation.publicationMode = .disabled
        let target = MRAutomationScope.Target.mergeRequest(host: host, username: "me", projectID: 1, iid: 2)
        try await completeSharedAuthorFeedback(harness)
        try await harness.pollAndWaitForAuthorFeedback()
        let displayed = try #require(harness.monitor.currentOpenItems.first)
        #expect(displayed.requiresCommentReview && displayed.canFinishCommentReview)
        #expect(displayed.manualReplies?.noteIDs == [40])
        #expect(displayed.manualReplyURL == displayed.url.reviewNoteURL(40))
        let row = MergeRequestBoardSnapshot.Row(item: displayed, latestJob: nil, intents: [])
        let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: false, assistantReady: true)
        let title = String(localized: .CommentReview.commentReviewRepliedContinue)
        #expect(model.humanAction?.kind == .commentReview)
        #expect(model.actionLabel.map { String(localized: $0) } == title)
        let card = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(displayed, account: "me@host"), model: model)
        let action = try #require(card.actions.first { $0.kind == .finishCommentReview })
        #expect(action.label == title)
        #expect(card.primaryCTA?.title == title)
        #expect(card.manualReplyURL == displayed.manualReplyURL)
        #expect(action.suppressibleConfirmationID == MRActionCTA.finishCommentReview.confirmationID(variant: "manual-replies"))
        #expect(action.confirmationText?.contains(String(localized: .CommentReview.commentReviewReplyConfirmation)) == true)
        var ordinary = displayed
        ordinary.manualReplies = nil
        let generic = RemoteBoardAdapter.card(ordinary, account: "me@host")
        #expect(generic.manualReplyURL == nil)
        #expect(generic.actions.first { $0.kind == .finishCommentReview }?.token != action.token)
        #expect(harness.log("publish.log").isEmpty && harness.log("re-review.log").isEmpty)
        #expect(SettingsManager(defaults: harness.defaults).pendingCommentReviews.contains(target))
        switch change {
        case "own-reply": try harness.write("discussions.json", harness.log("published-discussions.json"))
        case "changed": try harness.write("discussions.json", harness.log("discussions.json")
            .replacingOccurrences(of: "Review feedback", with: "New request"))
        case "account": try harness.write("live-user.json", #"{"id":99,"username":"me"}"#)
        case "head": try harness.write("request.json", harness.log("request.json").replacingOccurrences(of: head, with: "different"))
        case "draft": try harness.write("drafts.json", draftJSON)
        default: break
        }

        let finished = await harness.monitor.finishCommentReview(displayed)
        let expected = ["confirmed", "own-reply"].contains(change)
        #expect(finished == expected)
        #expect(harness.log("publish.log").isEmpty)
        let restored = SettingsManager(defaults: harness.defaults)
        #expect(restored.pendingCommentReviews.contains(target) == !expected)
        if expected {
            let request = try #require(displayed.mergeRequest)
            let current = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self,
                from: Data(harness.log("discussions.json").utf8))
            #expect(restored.confirmedManualReplies(for: target, request: request, discussions: current, userID: 3) == [40])
            #expect(restored.confirmedManualReplies(for: target, request: request, discussions: current, userID: 99).isEmpty)
            let edited = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self,
                from: Data(harness.log("discussions.json").replacingOccurrences(of: "Review feedback", with: "New request").utf8))
            #expect(restored.confirmedManualReplies(for: target, request: request, discussions: edited, userID: 3).isEmpty)
            let response = ReReviewFeedback(discussions: current, authorID: 3, confirmedReplyNoteIDs: [40])
            #expect(!response.hasUnansweredFeedback)
            #expect(response.latestPublishedReplyID == (change == "own-reply" ? 41 : 0))
            try await harness.poll()
            #expect(harness.log("re-review.log") == "requested\n")
            #expect(!harness.settings.pendingCommentReviews.contains(target))
            #expect(await !harness.monitor.finishCommentReview(displayed))
        } else {
            #expect(harness.log("re-review.log").isEmpty)
        }
    }

    @Test func removedFeedbackCannotLeaveAStaleReplyConfirmationOnTheCard() async throws {
        let harness = try makeHarness(assistantWorked: false, authored: true)
        defer { harness.monitor.automationConfigurationChanged(); harness.cleanUp() }
        try prepareAuthoredFeedback(harness)
        try harness.write("drafts.json", "[]")
        harness.settings.automation.publicationMode = .disabled
        try await completeSharedAuthorFeedback(harness)
        try await harness.poll()
        let previous = try #require(harness.monitor.currentOpenItems.first)
        try #require(previous.manualReplies != nil)
        try harness.write("discussions.json", "[]")
        try await harness.poll()
        let current = try #require(harness.monitor.currentOpenItems.first)
        #expect(current.requiresCommentReview && current.manualReplies == nil)
        #expect(await !harness.monitor.finishCommentReview(previous))
        #expect(await harness.monitor.finishCommentReview(current))
        #expect(harness.log("publish.log").isEmpty)
    }

    @Test(arguments: ["pending", "started", "old-head", "old-activity", "unconfirmed", "other-reviewer", "still-requested"])
    func verifiedFeedbackHandoffRemainsVisibleWhenGitLabKeepsTheMergeHold(_ evidence: String) async throws {
        let assessment = ReReviewAssessment(notes: [.init(noteID: 40, state: .addressed,
            reason: "The current change and published reply cover the request.")])
        let harness = try makeHarness(assistantWorked: false, authored: true, assessment: assessment)
        defer { harness.cleanUp() }
        harness.settings.automation.authorFeedback.isEnabled = true
        harness.settings.automation.autoReReviewEnabled = false
        try harness.write("duo.json", #"{"id":8,"username":"reviewer","bot":false,"state":"active"}"#)
        let requestJSON = harness.log("request.json")
            .replacingOccurrences(of: #""detailed_merge_status":"mergeable""#, with: #""detailed_merge_status":"requested_changes""#)
            .replacingOccurrences(of: #""blocking_discussions_resolved":true"#, with: #""blocking_discussions_resolved":false"#)
        try harness.write("request.json", requestJSON)
        try harness.write("authored.json", "[\(requestJSON)]")
        let state = evidence == "started" ? "review_started" : "unreviewed"
        let other = evidence == "still-requested"
            ? #",{"user":{"id":9,"username":"other"},"state":"requested_changes"}"# : ""
        try harness.write("reviewers.json", #"[{"user":{"id":8,"username":"reviewer","name":"Reviewer"},"state":"\#(state)"}\#(other)]"#)
        try harness.write("discussions.json", #"[{"id":"thread","notes":[{"id":40,"author":{"id":8,"username":"reviewer","name":"Reviewer"},"system":false,"resolvable":true,"resolved":false,"body":"Cover retries"},{"id":41,"author":{"id":3},"system":false,"body":"Implemented and verified."}]}]"#)
        let receipt = ReReviewReceipt.Key(host: host, authorID: 3, projectID: 1, iid: 2,
            reviewerID: evidence == "other-reviewer" ? 9 : 8)
        harness.settings.reReviewReceipts[receipt] = .init(noteID: evidence == "old-activity" ? 39 : 40,
            unconfirmed: evidence == "unconfirmed", requested: true, headSHA: evidence == "old-head" ? "older" : head)

        try await completeSharedAuthorFeedback(harness)
        try await harness.pollAndWaitForAuthorFeedback()

        let item = try #require(harness.monitor.currentOpenItems.first)
        let waiting = evidence == "pending" || evidence == "started"
        #expect(item.mergeRequest?.detailedMergeStatus == .requestedChanges)
        #expect(item.authorFeedbackStatus?.waitingForReviewer == true)
        #expect(item.needsChanges)
        #expect(item.presentingVerifiedAuthorFeedback().needsChanges != waiting)
        #expect(harness.log("re-review.log").isEmpty)
    }

    @Test(arguments: ["reply", "question", "clean"])
    func semanticFeedbackOnAResolvedMRReachesTheBoardAndPhoneWithoutRawAttentionFlags(_ outcome: String) async throws {
        let question = ReReviewAssessment.CodeReviewRequest(sourceNoteID: 20, sourceQuote: "Cover retries",
            kind: .potentialDefect, summary: "Check the retry contract", question: "Does retrying preserve the request identity?")
        let assessment = ReReviewAssessment(notes: [.init(noteID: 20,
            state: outcome == "clean" ? .informational : .addressed,
            reason: "The current semantic feedback outcome is independent of GitLab thread resolution.")],
            codeReviewRequests: outcome == "question" ? [question] : nil)
        let harness = try makeHarness(assistantWorked: false, authored: true, assessment: assessment)
        defer { harness.cleanUp() }
        harness.settings.automation.authorFeedback.isEnabled = true
        harness.settings.automation.autoReReviewEnabled = false
        let answer = outcome == "question"
            ? #",{"id":21,"author":{"id":3},"system":false,"resolvable":false,"body":"The retry correction and focused regression are verified."}"# : ""
        try harness.write("discussions.json", #"[{"id":"general","notes":[{"id":20,"author":{"id":8,"username":"reviewer"},"system":false,"resolvable":false,"body":"Cover retries"}\#(answer)]}]"#)
        try await harness.poll()
        let coordinator = try #require(harness.monitor.authorFeedbackCoordinator)
        let deadline = ContinuousClock.now + .seconds(5)
        while (coordinator.status(projectID: 1, iid: 2)?.phase != .complete || harness.monitor.isLoading), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(coordinator.status(projectID: 1, iid: 2)?.phase == .complete)
        #expect(harness.monitor.items.isEmpty)
        let snapshot = try #require(harness.monitor.presentationSnapshot)
        #expect(snapshot.attention.isEmpty == (outcome == "clean"))
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: harness.gitlab.data("request.json"))
        let approvals = try JSONDecoder().decode(GitLabMergeRequestApprovalState.self,
            from: Data(#"{"rules":[{"approvals_required":1,"approved":true}]}"#.utf8))
        let checked = AuthoredMergeRequestStatus(request: request, approvals: approvals, discussionsResolved: true,
            projectRequiresResolvedDiscussions: true, autoMergeEnabled: false, dependencyReadiness: .ready, action: .enqueue)
        let account = MRBoardProjector.Account(host: host, username: "me", revision: harness.glab.accountRevision)
        var input = MRBoardProjector.Input(account: account)
        input.attention = snapshot
        input.authored = [checked]
        input.automation = harness.settings.automation
        input.assistantReady = true
        input.reviewAssistantReady = true
        let projector = MRBoardProjector(input: input)
        let presenter = BoardAttentionPresenter()
        presenter.updateAttention(projector.pendingUserAttention)
        let attention = presenter.userAttention(account: account)
        let row = try #require(projector.board(humanAttention: attention).own.first)
        let model = MRCardPresentation(row: row, reviewingContext: projector.reviewingContext(for: row),
            allowsRemoval: false, assistantReady: true)
        let human = try #require(model.humanAction)
        #expect(human.kind == (outcome == "clean" ? .merge : .feedback))
        let service = TodoMonitorService(settings: harness.settings, glab: harness.glab)
        defer { service.stopTimer() }
        let card = RemoteBoardAdapter.mergeActions(
            RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(row.item, account: "me@\(host)"), model: model),
            item: row.item, status: checked, monitor: service, account: "me@\(host)")
        #expect(card.primaryCTA?.destination == (outcome == "clean" ? .actions : .feedback))
        #expect(card.actions.contains { $0.kind == .enqueueMerge } == (outcome == "clean"))
        #expect(row.item.canOfferManualMerge(using: checked) == (outcome == "clean"))
        var staleAccount = MRBoardProjector.Input(account: .init(host: host, username: "other", revision: account.revision + 1))
        staleAccount.attention = snapshot
        #expect(MRBoardProjector(input: staleAccount).board().own.isEmpty)
        var fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        fields["sha"] = String(repeating: "b", count: 40)
        let changed = try JSONDecoder().decode(GitLabMergeRequest.self, from: JSONSerialization.data(withJSONObject: fields))
        let changedStatus = AuthoredMergeRequestStatus(request: changed, approvals: approvals, discussionsResolved: true,
            projectRequiresResolvedDiscussions: true, autoMergeEnabled: false, dependencyReadiness: .ready, action: .enqueue)
        #expect(!row.item.canOfferManualMerge(using: changedStatus))
        #expect(harness.gitlab.requests.allSatisfy { $0.method == "GET" })
    }

    @Test(arguments: ["fresh", "legacy110", "legacyFlags", "enabled", "disabled"])
    func completedManualReviewDoesNotGrantAutomaticWriteConsent(_ installation: String) async throws {
        // given
        let stored = installation == "legacyFlags"
            ? #"{"autoApproveEnabled":true,"publishDraftsWithoutConfirmation":true}"# : nil
        let consent: AutomationPackageDecision? = installation == "enabled" ? .enabled : (installation == "disabled" ? .disabled : nil)
        let harness = try makeHarness(assistantWorked: false, consent: consent, storedAutomation: stored, legacyInboxOnly: installation == "legacy110")
        defer { harness.cleanUp() }
        if installation == "legacy110" {
            #expect(harness.defaults.data(forKey: "automation") == nil)
        }
        let work = AssistantAutomationRunner.MergeRequestWork(host: host, projectID: 1, iid: 2)
        harness.settings.glabPath = URL(fileURLWithPath: "/in-memory/glab")
        let handler = try #require(harness.gitlab.handler)
        harness.gitlab.handler = { call in
            if call.arguments == ["config", "get", "host"] { return InMemoryGitLab.output(host) }
            if call.arguments == ["auth", "status"] { return InMemoryGitLab.output(error: "Logged in to \(host) as me") }
            return try await handler(call)
        }
        let coordinator = AssistantJobCoordinator(execute: { _, _ in
            try harness.recordVerdict("no_objections", head: head)
            return .init(result: .init(status: .succeeded, summary: "Review complete"), output: "")
        })
        let review = try await AssistantAutomationRunner.launch(.codex, title: "Manual review",
            mergeRequestURL: URL(string: "https://\(host)/g/p/-/merge_requests/2")!, prompt: "Review the MR",
            workspace: "", access: .gitLabRead, work: work, username: "me", settings: harness.settings,
            isReview: true, mrWorkflow: .review, manual: true, expectedHeadSHA: head, jobCoordinator: coordinator,
            configurationSnapshot: harness.settings.automation, glab: harness.glab)
        await coordinator.waitForTermination()
        #expect(harness.settings.assistantHandoffs.first { $0.id == review.id }?.execution?.state == .succeeded)
        // Job permissions apply to jobs the user starts once a preset is chosen, Manual included.
        #expect(review.resolvesOwnThreads == (consent != nil))

        // when
        try await harness.poll()

        // then
        #expect(harness.settings.automation.packageDecision == (consent ?? .undecided))
        if installation == "enabled" {
            #expect(harness.log("approve.log").split(separator: "\n").count == 1)
        } else {
            #expect(harness.gitlab.requests.allSatisfy { $0.method == "GET" })
            let item = try #require(harness.monitor.currentItems.first)
            #expect(item.canApprove && !item.autoApproveReady)
            await harness.monitor.approve(item.id)
            #expect(harness.log("approve.log").split(separator: "\n").count == 1)
        }
    }

    @Test(arguments: [AutomationPackageDecision.undecided, .disabled])
    func revokingConsentDuringFinalApprovalReadPreventsTheWrite(_ decision: AutomationPackageDecision) async throws {
        // given
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.recordVerdict("no_objections", head: head)
        let original = try #require(harness.gitlab.handler)
        let id = MergeRequestAttentionMonitor.Item.ID(projectID: 1, iid: 2)
        var reads = 0
        harness.gitlab.handler = { call in
            if call.endpoint == "/user", harness.monitor.confirmationStates[id] == .approving {
                reads += 1
                if reads == 2 { harness.settings.automation.packageDecision = decision }
            }
            return try await original(call)
        }

        // when
        try await harness.poll()

        // then
        #expect(reads == 2)
        #expect(harness.log("approve.log").isEmpty)
        #expect(harness.settings.automaticActionsAllowed)
    }

    @Test func failedExactLookupClearsCountsOnRetainedTrackedReviews() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("approvals.json", #"{"approvals_required":2,"approvals_left":0}"#)
        try await harness.poll()
        let initial = try #require(harness.monitor.currentOpenItems.first)
        #expect(initial.approvalProgress?.completed == 2)
        try harness.write("reviewing.json", "[]")
        harness.gitlab.remove("request.json")
        harness.monitor.refresh(host: host, username: "me", todos: [])
        for _ in 0..<250 where harness.monitor.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!harness.monitor.isLoading && harness.monitor.hasError)
        let retained = try #require(harness.monitor.currentOpenItems.first)
        #expect(retained.approvalProgress == nil && retained.url == initial.url)
    }

    @Test func newerLifecycleHeadInvalidatesCountsReadForThePreviousHead() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("approvals.json", #"{"approvals_required":2,"approvals_left":0}"#)
        try harness.write("reviewing.json", "[]")
        try harness.write("pause-approval-read", "")
        harness.monitor.refresh(host: host, username: "me", todos: [])
        for _ in 0..<250 where !harness.gitlab.has("approval-read-entered") {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(harness.gitlab.has("approval-read-entered"))
        let nextHead = String(repeating: "b", count: 40)
        let newer = try JSONDecoder().decode(GitLabMergeRequest.self,
            from: Data(harness.log("request.json").replacingOccurrences(of: head, with: nextHead).utf8))
        let target = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: 2)
        harness.settings.mrLifecycleLedger.record(newer, for: target, now: Date())
        try harness.write("release-approval-read", "")
        for _ in 0..<250 where harness.monitor.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        try #require(!harness.monitor.isLoading && !harness.monitor.hasError)
        let item = try #require(harness.monitor.currentOpenItems.first)
        #expect(item.mergeRequest?.sha == nextHead)
        #expect(item.approvalProgress == nil)
    }

    @Test func aManualDraftUpdateCannotReplaceANewerCatalogContextWithItsOlderEvidence() async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        harness.settings.automation.disableAssistantPackage()
        try harness.write("drafts.json", draftJSON)
        let monitor = harness.monitor, gitlab = harness.gitlab
        var peer = try #require(JSONSerialization.jsonObject(with: gitlab.data("request.json")) as? [String: Any])
        peer["iid"] = 3
        peer["title"] = "Retained peer"
        peer["web_url"] = "https://gitlab.example.org/g/p/-/merge_requests/3"
        let peerData = try JSONSerialization.data(withJSONObject: peer)
        let peerRequest = try JSONDecoder().decode(GitLabMergeRequest.self, from: peerData)
        harness.settings.mrLifecycleLedger.record(peerRequest,
            for: .init(host: host, username: "me", projectID: 1, iid: 3))
        let original = try #require(gitlab.handler)
        gitlab.handler = { request in
            if request.endpoint == "/projects/1/merge_requests/3" {
                return InMemoryGitLab.output(String(decoding: peerData, as: UTF8.self))
            }
            if request.endpoint.hasPrefix("/projects/1/merge_requests/3/") {
                if request.endpoint.contains("/reviewers?") {
                    // This retained-only peer is read after the first row's safety checks.
                    gitlab.write("final-catalog-read")
                    try await gitlab.waitFor("release-catalog-read")
                }
                if request.endpoint.hasSuffix("/approvals") {
                    return InMemoryGitLab.output(#"{"approvals_required":0,"approvals_left":0}"#)
                }
                return InMemoryGitLab.output("[]")
            }
            return try await original(request)
        }
        monitor.onRefreshed = { [weak monitor] in
            if monitor?.isLoading == false { gitlab.write("catalog-finished") }
        }
        monitor.refresh(host: host, username: "me", todos: [])
        try await gitlab.waitFor("final-catalog-read")
        let nextHead = String(repeating: "b", count: 40)
        let newer = try JSONDecoder().decode(GitLabMergeRequest.self,
            from: Data(harness.log("request.json").replacingOccurrences(of: head, with: nextHead).utf8))
        let target = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: 2)
        harness.settings.mrLifecycleLedger.record(newer, for: target)
        try JSONEncoder().encode(newer).store(in: gitlab, as: "request.json")
        gitlab.write("release-catalog-read")
        try await gitlab.waitFor("catalog-finished")
        let evidence = try #require(monitor.currentItems.first { $0.id.iid == 2 })
        #expect(evidence.mergeRequest?.sha == head)
        #expect(monitor.currentOpenItems.first { $0.id.iid == 2 }?.mergeRequest?.sha == nextHead)

        let deleted = try #require(evidence.drafts.first)
        await monitor.deleteDraft(deleted, from: evidence.id)

        #expect(monitor.currentOpenItems.first { $0.id.iid == 2 }?.mergeRequest?.sha == nextHead)
        #expect(monitor.currentOpenItems.first { $0.id.iid == 2 }?.drafts.isEmpty == true)
        #expect(monitor.currentItems.first { $0.id.iid == 2 }?.mergeRequest?.sha == head)
        #expect(monitor.currentItems.first { $0.id.iid == 2 }?.drafts.contains { $0.id == deleted.id } == false)
        #expect(harness.log("publish.log").isEmpty && harness.log("approve.log").isEmpty)
    }

    @Test func anAccountRoundTripCannotExposeEarlierAttentionOrCatalogEvidence() async throws {
        let harness = try await manualHarness()
        defer { harness.cleanUp() }
        #expect(!harness.monitor.currentItems.isEmpty && !harness.monitor.currentOpenItems.isEmpty)
        harness.glab.currentUsername = "another"
        harness.glab.currentUsername = "me"
        #expect(harness.monitor.currentItems.isEmpty)
        #expect(harness.monitor.currentOpenItems.isEmpty)
        #expect(harness.log("publish.log").isEmpty && harness.log("approve.log").isEmpty)
    }

    @Test func aBackgroundVerifierCannotAdmitARetainedOnlyCatalogRow() async throws {
        var boundary: InMemoryGitLab?
        let harness = try makeHarness(assistantWorked: true, authored: true, reReviewGate: {
            boundary?.write("verifier-entered")
            try await boundary?.waitFor("finish-verification")
        })
        boundary = harness.gitlab
        defer { harness.cleanUp() }
        defer { harness.gitlab.write("finish-verification") }
        try prepareAuthoredFeedback(harness)
        try await harness.poll()
        try harness.write("drafts.json", "[]")
        try harness.write("discussions.json", harness.log("published-discussions.json"))
        try harness.write("fail-verification", "yes")
        let monitor = harness.monitor, gitlab = harness.gitlab
        monitor.onRefreshed = { [weak monitor] in
            if monitor?.isLoading == false { gitlab.write("catalog-finished") }
        }
        monitor.refresh(host: host, username: "me", todos: [])
        try await gitlab.waitFor("verifier-entered")
        try await gitlab.waitFor("catalog-finished")
        let displayed = try #require(monitor.currentOpenItems.first)
        #expect(await monitor.finishCommentReview(displayed))

        try harness.write("authored.json", "[]")
        gitlab.remove("request.json")
        gitlab.remove("catalog-finished")
        monitor.refresh(host: host, username: "me", todos: [])
        try await gitlab.waitFor("catalog-finished")
        #expect(monitor.hasError && !monitor.currentOpenItems.isEmpty)
        #expect(monitor.currentItems.isEmpty)
        gitlab.write("finish-verification")
        try await harness.settleVerification()

        #expect(monitor.currentOpenItems.first?.reReviewReadiness == .failed)
        #expect(monitor.currentItems.isEmpty)
        #expect(harness.log("publish.log").isEmpty && harness.log("approve.log").isEmpty
            && harness.log("re-review.log").isEmpty)
    }

    @Test func trackedReviewsKeepTheirApprovalCountsAfterReviewerAssignmentIsRemoved() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("reviewing.json", "[]")
        try harness.write("approvals.json", #"{"approvals_required":2,"approvals_left":1,"approved_by":[{"user":{"id":7,"username":"reviewer"}}]}"#)
        try await harness.poll()
        let item = try #require(harness.monitor.currentOpenItems.first)
        #expect(item.approvalProgress?.completed == 1 && item.approvalProgress?.required == 2)
    }

    @Test func anEarlyRefreshFailureDropsOnlyTheApprovalCounterAndKeepsTheMR() async throws {
        let harness = try makeHarness(assistantWorked: false, authored: true)
        defer { harness.cleanUp() }
        try harness.write("approvals.json", #"{"approvals_required":2,"approvals_left":0,"approved_by":[{"user":{"id":7,"username":"reviewer"}},{"user":{"id":8,"username":"other"}}]}"#)
        try await harness.poll()
        let initial = try #require(harness.monitor.currentOpenItems.first)
        #expect(initial.approvalProgress?.completed == 2)
        try harness.write("fail-next-approval-user", "")
        harness.monitor.refresh(host: host, username: "me", todos: [])
        for _ in 0..<200 where harness.monitor.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!harness.monitor.isLoading && harness.monitor.hasError)
        let retained = try #require(harness.monitor.currentOpenItems.first)
        #expect(retained.approvalProgress == nil && retained.url == initial.url)
    }
    @Test func requiredApprovalCountsRefreshAndBecomeUnknownAfterAReadFailure() async throws {
        let harness = try makeHarness(assistantWorked: false, authored: true)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", "[]")
        try harness.write("approvals.json", #"{"approvals_required":2,"approvals_left":1,"approved_by":[{"user":{"id":7,"username":"reviewer"}}]}"#)
        try await harness.poll()
        let initial = try #require(harness.monitor.currentOpenItems.first)
        #expect(initial.approvalProgress?.completed == 1 && initial.approvalProgress?.required == 2)
        try harness.write("approvals.json", #"{"approvals_required":2,"approvals_left":0,"approved_by":[{"user":{"id":7,"username":"reviewer"}},{"user":{"id":8,"username":"other"}}]}"#)
        try await harness.poll()
        #expect(harness.monitor.currentOpenItems.first?.approvalProgress?.completed == 2)
        try harness.write("fail-approvals", "")
        try await harness.poll()
        let failed = try #require(harness.monitor.currentOpenItems.first)
        #expect(failed.approvalProgress == nil && failed.url == initial.url)
    }
    private let host = "gitlab.example.org"
    private let head = "0123456789012345678901234567890123456789"
    private let reviewBase = "abcdefabcdefabcdefabcdefabcdefabcdefabcd"

    private final class ApprovalUserReadProbe {
        var armed = true
        var now = Date()
    }

    @MainActor private final class OriginProbe {
        var notes: [GitLabMergeRequestDiscussion.Note] = []
        private var continuation: CheckedContinuation<AICommentOriginAssessment, Never>?
        private var result: AICommentOriginAssessment?
        func assess(_ source: [GitLabMergeRequestDiscussion.Note]) async -> AICommentOriginAssessment {
            notes = source
            if let result { return result }
            return await withCheckedContinuation { continuation = $0 }
        }
        func finish(ai: Bool) {
            let assessment = AICommentOriginAssessment(notes: notes.compactMap { note in note.id.map {
                .init(noteID: $0, classification: ai ? .aiAssisted : .uncertain,
                    confidence: ai ? .high : .uncertain, evidence: ai ? "Verified fixture AI provenance." : "Insufficient source provenance.",
                    addressesUser: false)
            } })
            result = assessment
            continuation?.resume(returning: assessment)
            continuation = nil
        }
    }

    @MainActor
    private struct Harness {
        let folder: URL
        let defaults: UserDefaults
        let suite: String
        let settings: SettingsManager
        let glab: GlabService
        let gitlab: InMemoryGitLab
        let monitor: MergeRequestAttentionMonitor

        func write(_ name: String, _ text: String) throws {
            gitlab.write(name, text)
        }

        func recordVerdict(_ verdict: String, head: String, authenticated: Bool = true,
                           nonBlockingDuoNotes: [String: String]? = nil, findingLevels: [String: String]? = nil,
                           draftFindingLevels: [String: String] = [:], generalFindingLevel: String = "none",
                           bindSemanticContext: Bool = true, bindTarget: Bool = true, userID: Int = 3) throws {
            let folder = self.folder.appending(path: "verdicts/gitlab.example.org")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let discussions = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: gitlab.data("discussions.json"))
            let key = AssistantAutomationRunner.JobKey(assistant: settings.automation.assistant,
                work: .init(host: "gitlab.example.org", projectID: 1, iid: 2), username: "me", workspace: "", access: .gitLabRead)
            let run = AssistantAutomationRunner.Handoff(id: UUID(), key: key, title: "Review", prompt: "", createdAt: Date(),
                allowsPush: false, execution: .init(state: .succeeded), workflow: .review, expectedHeadSHA: head)
            let base = ReviewVerdict(version: 1, host: "gitlab.example.org", projectID: 1, iid: 2, headSHA: head,
                                      verdict: try #require(ReviewVerdict.Kind(rawValue: verdict)),
                                      discussionFingerprint: ReviewVerdict.fingerprint(discussions),
                                      username: "me", userID: userID, runID: run.id)
            let encoder = JSONEncoder()
            let drafts = try JSONDecoder().decode([GitLabDraftNote].self, from: gitlab.data("drafts.json")).filter { $0.authorID == userID }
            var record = try #require(JSONSerialization.jsonObject(with: encoder.encode(base)) as? [String: Any])
            record["nonBlockingDuoNotes"] = nonBlockingDuoNotes
            if let findingLevels {
                record["findings"] = ["general": generalFindingLevel, "discussions": findingLevels, "drafts": draftFindingLevels]
                record["draftBodyDigests"] = Dictionary(uniqueKeysWithValues: drafts.compactMap { draft -> (String, String)? in
                    guard let id = draft.id, let body = draft.note, draftFindingLevels[String(id)] != nil else { return nil }
                    return (String(id), AICommentAssessmentStore.digest(body))
                })
            }
            if (verdict == "no_objections" && bindSemanticContext) || findingLevels != nil {
                let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: gitlab.data("request.json"))
                record["semanticContextFingerprint"] = request.semanticContextFingerprint
            }
            let value = try JSONDecoder().decode(ReviewVerdict.self, from: JSONSerialization.data(withJSONObject: record))
            try JSONEncoder().encode(value).write(to: folder.appending(path: "1-2.json"))
            if authenticated {
                settings.assistantHandoffs.append(run)
                try AssistantJobJournal.saveWithLoadedKey(.init(result: .init(status: .succeeded, summary: "Reviewed"), output: ""),
                    for: run, reviewVerdict: value, reviewDrafts: drafts,
                    reviewTarget: bindTarget ? ReviewTargetBinding(JSONDecoder().decode(GitLabMergeRequest.self,
                        from: gitlab.data("request.json"))) : nil)
            }
        }

        func assess(noteID: Int, body: String, trustAuthor: Bool = true,
                    criteriaVersion: Int = AICommentOriginAssessor.criteriaVersion, username: String = "me", ownerID: Int? = nil,
                    addressesUser: Bool? = false, addressReason: String? = nil) throws {
            if trustAuthor { allowAuthor() }
            let path = AICommentAssessmentStore.fileURL(host: "gitlab.example.org", projectID: 1, iid: 2, noteID: noteID,
                userID: ownerID ?? glab.authenticatedUserID, in: folder.appending(path: "ai-assessments"))
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            let record = AICommentAssessment(version: 2, host: "gitlab.example.org", projectID: 1, iid: 2,
                noteID: noteID, bodySHA256: AICommentAssessmentStore.digest(body), confidence: "very_high", evidence: "Style assessment",
                provider: "codex", model: "test", criteriaVersion: criteriaVersion, username: username, authorID: 8, purpose: .publication,
                addressesUser: addressesUser, addressReason: addressReason)
            // Simulates the app's own sealed result; plain records never authorize publication.
            try SealedAssessmentFile.write(record, to: path)
        }

        /// The user's explicit choice to let MergeTether publish replies to this author's AI-looking comments.
        func allowAuthor(_ authorID: Int = 8, choice: ReviewParticipationPreferences.AIReplyTrust.Choice? = .replyAutomatically,
                         account: GitLabAuthenticatedUser = .init(id: 3, username: "me")) {
            #expect(settings.setAIReplyAuthorChoice(choice, authorID: authorID, label: "reviewer",
                host: "gitlab.example.org", user: account))
        }

        func confirmAIComments(_ count: Int, authorID: Int = 8,
                               classification: AICommentOriginOverride.Classification = .ai,
                               account: GitLabAuthenticatedUser = .init(id: 3, username: "me")) {
            let sources = (0..<count).map { index in
                GitLabMergeRequestDiscussion.Note(id: (classification == .human ? 950 : 900) + index,
                    author: .init(id: authorID, username: "reviewer", name: nil),
                    system: false, resolvable: true, resolved: false, resolvedBy: nil, body: "Earlier feedback")
            }
            #expect(settings.recordAIReplyTrust(classification, notes: sources, host: "gitlab.example.org",
                user: account))
        }

        func verifyFollowUpDrafts() throws {
            let work = AssistantAutomationRunner.MergeRequestWork(host: "gitlab.example.org", projectID: 1, iid: 2)
            let key = AssistantAutomationRunner.JobKey(assistant: .codex, work: work, username: "me", workspace: "", access: .gitLabRead)
            let run = AssistantAutomationRunner.Handoff(id: UUID(), key: key, title: "Follow up", prompt: "", createdAt: Date(), allowsPush: false,
                                                       followUpPushAllowed: true, execution: .init(state: .succeeded))
            settings.assistantHandoffs.append(run)
            let raw = try #require(JSONSerialization.jsonObject(with: gitlab.data("drafts.json")) as? [[String: Any]])
            let drafts = raw.filter { $0["author_id"] as? Int == 3 }.map {
                FollowUpVerification.DraftEvidence(id: $0["id"] as! Int, bodySHA256: AICommentAssessmentStore.digest($0["note"] as! String))
            }
            let receipt = FollowUpVerification(version: 1, sealed: true, verificationID: UUID(), runID: run.id,
                host: work.host, projectID: 1, iid: 2, username: "me", userID: 3,
                headSHA: "0123456789012345678901234567890123456789", sourceProjectID: 1, sourceBranch: "fix",
                files: [.init(path: "Sources/A.swift", sha256: AICommentAssessmentStore.digest("fixed code\n"))], drafts: drafts)
            let url = FollowUpVerificationStore.recordURL(kind: "follow-up-verifications", work: work, username: "me", in: folder)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(receipt).write(to: url)
            try bindFollowUpDiscussions()
        }

        /// Explicit positive precondition; raw delivery proofs and unrequested sibling drafts remain unassessed.
        func assessFollowUpClaims(draftIDs: [Int]? = nil, coveredFeedbackNoteID: Int? = nil) throws {
            let work = AssistantAutomationRunner.MergeRequestWork(host: "gitlab.example.org", projectID: 1, iid: 2)
            let path = FollowUpVerificationStore.recordURL(kind: "follow-up-verifications", work: work, username: "me", in: folder)
            let origin = try JSONDecoder().decode(FollowUpVerification.self, from: Data(contentsOf: path))
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: gitlab.data("request.json"))
            let threads = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: gitlab.data("discussions.json"))
            let ids = draftIDs ?? origin.drafts.map(\.id)
            try #require(FollowUpVerificationStore.validRecoveryScope(ids, origin: origin))
            let identity = UUID()
            let fingerprint = try #require(ReviewVerdict.fingerprint(threads))
            let proof = FollowUpVerificationStore.recoveredProof(origin: origin, assessmentID: identity, fingerprint: fingerprint,
                semanticContext: request.semanticContextFingerprint, recoveryContext: request.draftProofRecoveryContextFingerprint,
                draftIDs: ids)
            let assessment = DraftProofRecoveryVerifier.Assessment(drafts: ids.map {
                .init(draftID: $0, state: .valid, reason: "Independent fixture assessment supports this exact reply",
                    coveredFeedbackNoteID: coveredFeedbackNoteID)
            })
            try FollowUpVerificationStore.persistRecovery(.init(version: 3,
                attemptID: AICommentAssessmentStore.digest(identity.uuidString), assessmentID: identity,
                assistant: settings.automation.assistant, model: settings.automation.codexVerificationModel.rawValue,
                origin: origin, proof: proof, assessment: assessment, requestedDraftIDs: ids,
                workRevision: try #require(FollowUpVerificationStore.recoveryWorkRevision(work: work, username: "me", settings: settings))),
                work: work, username: "me", in: folder)
        }

        func log(_ name: String) -> String {
            gitlab.text(name)
        }

        func bindFollowUpDiscussions() throws {
            let url = folder.appending(path: "follow-up-verifications/gitlab.example.org/1-2-me.json")
            var receipt = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            let discussions = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self,
                from: gitlab.data("discussions.json"))
            receipt["discussionFingerprint"] = ReviewVerdict.fingerprint(discussions)
            try JSONSerialization.data(withJSONObject: receipt).write(to: url)
        }

        func poll(waitForAIOrigin: Bool = true, timeout: Duration = .seconds(5)) async throws {
            monitor.refresh(host: "gitlab.example.org", username: "me", todos: [])
            let deadline = ContinuousClock.now + timeout
            while monitor.isLoading || monitor.isVerifyingReReview
                    || monitor.currentOpenItems.contains(where: { $0.reReviewReadiness == .checking })
                    || (waitForAIOrigin && monitor.isAssessingAIOrigins), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(!monitor.isLoading && !monitor.hasError)
        }

        // A refresh can start another feedback check that temporarily hides card actions.
        func pollAndWaitForAuthorFeedback() async throws {
            try await poll()
            let coordinator = try #require(monitor.authorFeedbackCoordinator)
            let deadline = ContinuousClock.now + .seconds(5)
            while coordinator.status(projectID: 1, iid: 2)?.phase == .checking {
                try #require(ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        func settleVerification() async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while monitor.isVerifyingReReview, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(!monitor.isVerifyingReReview)
        }

        func cleanUp() {
            gitlab.close()
            monitor.aiOriginCoordinator.cancel()
            try? FileManager.default.removeItem(at: folder)
            defaults.removePersistentDomain(forName: suite)
        }
    }

    /// A GitLab stub where "me" (id 3) reviews MR !2, authored by someone else (id 9).
    private func makeHarness(assistantWorked: Bool, authored: Bool = false,
                             consent: AutomationPackageDecision? = .enabled, storedAutomation: String? = nil, legacyInboxOnly: Bool = false,
                             duringAutomationCheck: (@MainActor (InMemoryGitLab) -> Void)? = nil,
                             approvalReadClock: @escaping ReadOnlyAssessmentRetry.Clock = { Date() },
                             assessment: ReReviewAssessment? = nil,
                             assessAIOrigin: AICommentOriginCoordinator.Assess? = nil,
                             verifyDraftRecovery: DraftProofRecoveryCoordinator.Verify? = nil,
                             reReviewGate: (@MainActor () async throws -> Void)? = nil,
                             verifyActionPrompt: @escaping AutomaticActionPromptVerifier.Verify = { _, _ in
                                throw CancellationError()
                             }) throws -> Harness {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let suite = "ConfirmationQueueTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        var request = """
            {"id":2,"project_id":1,"iid":2,"author":{"id":9,"username":"alice","name":"Alice"},
             "title":"Fix","web_url":"https://gitlab.example.org/g/p/-/merge_requests/2",
             "state":"opened","draft":false,"sha":"\(head)",
             "source_project_id":1,"source_branch":"fix","target_project_id":1,"target_branch":"main",
             "detailed_merge_status":"mergeable","has_conflicts":false,
             "labels":[],"user":{"can_merge":true},"blocking_discussions_resolved":true,
             "head_pipeline":{"id":5,"project_id":1,"status":"success","sha":"\(head)"},
             "diff_refs":{"base_sha":"\(reviewBase)","head_sha":"\(head)","start_sha":"\(reviewBase)"},
             "changes_count":"3"}
            """
        if authored { request = request.replacingOccurrences(of: "\"id\":9,\"username\":\"alice\",\"name\":\"Alice\"", with: "\"id\":3,\"username\":\"me\",\"name\":\"Me\"") }
        let gitlab = InMemoryGitLab()
        try Data((authored ? "[\(request)]" : "[]").utf8).store(in: gitlab, as: "authored.json")
        try Data((authored ? "[]" : "[\(request)]").utf8).store(in: gitlab, as: "reviewing.json")
        try Data(request.utf8).store(in: gitlab, as: "request.json")
        try Data("[]".utf8).store(in: gitlab, as: "drafts.json")
        try Data(#"[{"user":{"id":3},"state":"reviewed"}]"#.utf8).store(in: gitlab, as: "reviewers.json")
        try Data("[]".utf8).store(in: gitlab, as: "discussions.json")
        try Data(#"{"id":8,"username":"GitLabDuo","bot":true}"#.utf8).store(in: gitlab, as: "duo.json")
        try Data("fixed code\n".utf8).store(in: gitlab, as: "remote-file-content.txt")
        try Data(head.utf8).store(in: gitlab, as: "remote-head.txt")
        try Data(#"{"id":3,"username":"me"}"#.utf8).store(in: gitlab, as: "live-user.json")
        gitlab.handler = { request in
            if request.arguments == ["config", "get", "host"] || request.arguments == ["auth", "status"] {
                // The persisted-card projection test deliberately has no CLI auth report.
                return InMemoryGitLab.output(code: 100)
            }
            let path = request.endpoint
            switch path {
            case "/user":
                if gitlab.has("fail-next-approval-user") { gitlab.remove("fail-next-approval-user"); return InMemoryGitLab.output(code: 1) }
                return try gitlab.response("live-user.json")
            case let path where path.hasPrefix("/merge_requests?scope=created_by_me"):
                return gitlab.has("fail-owned-list") ? InMemoryGitLab.output(code: 1) : try gitlab.response("authored.json")
            case let path where path.hasPrefix("/merge_requests?scope=all"): return try gitlab.response("reviewing.json")
            case let path where path.hasSuffix("/draft_notes/bulk_publish"):
                Issue.record("Publication must name the checked draft ID")
                gitlab.append("publish.log", "unexpected bulk publication\n")
                return InMemoryGitLab.output(code: 1)
            case "graphql":
                gitlab.append("re-review-targets.log", request.command + "\n")
                gitlab.append("re-review.log", "requested\n")
                if gitlab.has("fail-review-request") { return InMemoryGitLab.output(code: 1) }
                return InMemoryGitLab.output(#"{"data":{"mergeRequestReviewerRereview":{"mergeRequest":{"iid":"2"},"errors":[]}}}"#)
            case "/projects/1/merge_requests/2/draft_notes" where request.method == "POST":
                let note = try #require(request.arguments.first { $0.hasPrefix("note=") }).dropFirst("note=".count)
                let thread = try #require(request.arguments.first { $0.hasPrefix("in_reply_to_discussion_id=") })
                    .dropFirst("in_reply_to_discussion_id=".count)
                let draft: [String: Any] = ["id": 12, "author_id": 3, "note": String(note), "discussion_id": String(thread)]
                try gitlab.editArray("drafts.json") { $0.append(draft) }
                gitlab.append("created-drafts.log", "\(thread)\n")
                if gitlab.has("echo-created-reply-on-publication") {
                    var discussions = try #require(JSONSerialization.jsonObject(with: gitlab.data("discussions.json")) as? [[String: Any]])
                    let index = try #require(discussions.firstIndex { $0["id"] as? String == String(thread) })
                    var notes = try #require(discussions[index]["notes"] as? [[String: Any]])
                    notes.append(["id": 41, "author": ["id": 3], "body": String(note), "system": false])
                    discussions[index]["notes"] = notes
                    try JSONSerialization.data(withJSONObject: discussions).store(in: gitlab, as: "published-discussions.json")
                }
                return .init(stdout: try JSONSerialization.data(withJSONObject: draft), stderr: "", exitCode: 0)
            case let path where path.contains("/draft_notes/") && path.hasSuffix("/publish"):
                if gitlab.has("fail-publish") { return InMemoryGitLab.output(code: 1) }
                let id = Int(path.split(separator: "/").dropLast().last!)!
                if gitlab.text("fail-publish-id") == String(id) { return InMemoryGitLab.output(code: 1) }
                gitlab.append("selected.log", request.command + "\n")
                try gitlab.editArray("drafts.json") { $0.removeAll { $0["id"] as? Int == id } }
                for (source, destination) in [("after-selected-publish.json", "drafts.json"), ("user-after-selected-publish.json", "live-user.json")] {
                    if gitlab.has(source) { try gitlab.copy(source, destination); gitlab.remove(source) }
                }
                if gitlab.has("inject-unseen-draft") {
                    try gitlab.editArray("drafts.json") { drafts in
                        drafts.removeAll { $0["id"] as? Int == 99 }
                        drafts.append(["id": 99, "author_id": 3, "note": "/merge"])
                    }
                }
                if gitlab.has("published-discussions.json") {
                    let existing = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: gitlab.data("discussions.json"))
                    let existingIDs = Set(existing.flatMap(\.notes).compactMap(\.id))
                    let remaining = try JSONDecoder().decode([GitLabDraftNote].self, from: gitlab.data("drafts.json"))
                    let privateBodies = Set(remaining.filter { $0.authorID == 3 }.compactMap(\.note))
                    var threads = try #require(JSONSerialization.jsonObject(with: gitlab.data("published-discussions.json")) as? [[String: Any]])
                    for index in threads.indices {
                        var notes = try #require(threads[index]["notes"] as? [[String: Any]])
                        // Apply an own note only once its corresponding draft was actually sent.
                        notes.removeAll { note in
                            let author = note["author"] as? [String: Any]
                            return author?["id"] as? Int == 3 && !existingIDs.contains(note["id"] as? Int ?? 0)
                                && privateBodies.contains(note["body"] as? String ?? "")
                        }
                        threads[index]["notes"] = notes
                    }
                    try JSONSerialization.data(withJSONObject: threads).store(in: gitlab, as: "discussions.json")
                }
                if gitlab.has("request-after-publish.json") { try gitlab.copy("request-after-publish.json", "request.json") }
                if gitlab.has("ambiguous-publish-id"), gitlab.text("ambiguous-publish-id") == String(id) { return InMemoryGitLab.output(code: 1) }
                if gitlab.has("fail-read-after-publish") { gitlab.write("fail-next-draft-read") }
                return InMemoryGitLab.output("{}")
            case let path where path.contains("/draft_notes/"):
                #expect(request.method == "DELETE")
                if gitlab.has("fail-delete") { return InMemoryGitLab.output(code: 1) }
                gitlab.append("delete.log", request.command + "\n")
                try await gitlab.pause(ifPresent: "hold-delete", entered: "delete-started", until: "release-delete")
                let id = Int(path.split(separator: "/").last!)!
                try gitlab.editArray("drafts.json") { $0.removeAll { $0["id"] as? Int == id } }
                return InMemoryGitLab.output()
            case "/users/8":
                if gitlab.has("edit-after-proof-draft-read") && gitlab.has("proof-draft-read") {
                    gitlab.remove("edit-after-proof-draft-read")
                    try gitlab.editArray("drafts.json") { drafts in
                        for index in drafts.indices where drafts[index]["id"] as? Int == 12 { drafts[index]["note"] = "/merge" }
                    }
                    gitlab.write("edited-after-proof-draft-read")
                }
                if gitlab.has("pause-user-check") {
                    gitlab.remove("pause-user-check")
                    gitlab.append("user-check.log", "entered\n")
                    try await gitlab.waitFor("release-user-check")
                }
                return try gitlab.response("duo.json")
            case "/users/9", "/users/10":
                let id = Int(path.split(separator: "/").last!)!
                return InMemoryGitLab.output("{\"id\":\(id),\"username\":\"reviewer\(id)\",\"bot\":false,\"state\":\"active\"}")
            case let path where path.contains("/draft_notes"):
                if gitlab.has("approval-preflight-armed"), let count = Int(gitlab.text("approval-preflight-failures")), count > 0 {
                    gitlab.write("approval-preflight-failures", String(count - 1))
                    gitlab.append("approval-preflight.log", "failed\n")
                    return InMemoryGitLab.output(code: 1)
                }
                try await gitlab.pause(ifPresent: "pause-selected-read", entered: "selected-read-entered", until: "release-selected-read")
                if gitlab.has("proof-file-read") { gitlab.write("proof-draft-read") }
                if gitlab.has("fail-next-draft-read") { gitlab.remove("fail-next-draft-read"); return InMemoryGitLab.output(code: 1) }
                return try gitlab.response("drafts.json")
            case let path where path.hasSuffix("/raw_diffs"): return InMemoryGitLab.output("verified diff fixture\n")
            case let path where path.contains("/reviewers"):
                if gitlab.has("approval-preflight-failures") { gitlab.write("approval-preflight-armed") }
                return try gitlab.response("reviewers.json")
            case let path where path.hasSuffix("/approvals"):
                if gitlab.has("fail-approvals") { return InMemoryGitLab.output(code: 1) }
                try await gitlab.pause(ifPresent: "pause-approval-read", entered: "approval-read-entered", until: "release-approval-read")
                return gitlab.has("approvals.json") ? try gitlab.response("approvals.json") : InMemoryGitLab.output(#"{"approved_by":[]}"#)
            case let path where path.contains("/discussions"):
                if gitlab.has("fail-discussion-read") { return InMemoryGitLab.output(code: 1) }
                if gitlab.has("edit-on-this-discussion") {
                    gitlab.remove("edit-on-this-discussion")
                    try gitlab.editArray("drafts.json") { drafts in
                        for index in drafts.indices where drafts[index]["id"] as? Int == 11 { drafts[index]["note"] = "/merge" }
                    }
                }
                if gitlab.has("edit-after-next-discussion") { gitlab.remove("edit-after-next-discussion"); gitlab.write("edit-on-this-discussion") }
                if gitlab.has("capture-one-discussion") {
                    gitlab.remove("capture-one-discussion")
                    let captured = try gitlab.response("discussions.json")
                    gitlab.write("discussion-captured")
                    try await gitlab.waitFor("release-discussion")
                    return captured
                }
                if gitlab.has("change-during-discussions") {
                    try gitlab.editArray("drafts.json") { drafts in
                        for index in drafts.indices where drafts[index]["id"] as? Int == 12 { drafts[index]["note"] = "Edited while checking" }
                    }
                }
                return try gitlab.response("discussions.json")
            case let path where path.hasSuffix("/approve"):
                gitlab.append("approve.log", request.command + "\n")
                if gitlab.has("approval-response-lost") {
                    gitlab.write("approvals.json", #"{"approved_by":[{"user":{"id":3,"username":"me"}}]}"#)
                    return InMemoryGitLab.output(code: 1)
                }
                return gitlab.has("fail-approval-write") ? InMemoryGitLab.output(code: 1) : InMemoryGitLab.output(#"{"approved_by":[{"user":{"id":3}}]}"#)
            case "/projects/1/repository/branches/fix":
                return InMemoryGitLab.output("{\"commit\":{\"id\":\"\(gitlab.text("remote-head.txt"))\"}}")
            case let path where path.hasPrefix("/projects/1/repository/files/Sources%2FA.swift?ref="):
                if gitlab.has("edit-after-proof-draft-read") { gitlab.write("proof-file-read") }
                if gitlab.has("edit-during-proof") {
                    try gitlab.editArray("drafts.json") { drafts in
                        for index in drafts.indices where drafts[index]["id"] as? Int == 12 { drafts[index]["note"] = "New unsupported local fix" }
                    }
                }
                let object = ["file_path": "Sources/A.swift", "encoding": "base64", "content": gitlab.data("remote-file-content.txt").base64EncodedString()]
                return .init(stdout: try JSONSerialization.data(withJSONObject: object), stderr: "", exitCode: 0)
            case "/projects/99/merge_requests/2", "/projects/1/merge_requests/99":
                let parts = path.split(separator: "/")
                let project = Int(parts[1])!, iid = Int(parts[3])!
                var object = try #require(JSONSerialization.jsonObject(with: gitlab.data("request.json")) as? [String: Any])
                object.merge(["project_id": project, "iid": iid, "state": "closed", "source_project_id": project, "target_project_id": project,
                              "web_url": "https://gitlab.example.org/g/p/-/merge_requests/\(iid)"]) { _, new in new }
                return .init(stdout: try JSONSerialization.data(withJSONObject: object), stderr: "", exitCode: 0)
            case "/projects/1/merge_requests/2":
                let result = try gitlab.response("request.json")
                if gitlab.has("pause-selected-read") { gitlab.write("captured-ready-rereview-mr") }
                return result
            case "/projects/1":
                return InMemoryGitLab.output(code: 100)
            case let path where path.contains("/blocks?") || path.hasPrefix("/projects/1/merge_requests?"):
                // This fixture intentionally has no optional stack/dependency data.
                return InMemoryGitLab.output(code: 100)
            default: return try gitlab.unexpected(request)
            }
        }

        if legacyInboxOnly {
            defaults.set(true, forKey: "hasLaunchedBefore")
            defaults.set(RefreshInterval.fiveMinutes.rawValue, forKey: "refreshInterval")
        }
        if let storedAutomation { defaults.set(Data(storedAutomation.utf8), forKey: "automation") }
        let settings = SettingsManager(defaults: defaults)
        if storedAutomation == nil { settings.automation.selectedAssistant = .codex }
        if let consent { settings.automation.packageDecision = consent }
        if storedAutomation == nil, consent == .enabled {
            // Most scenarios exercise an explicitly enabled approval permission at the permissive threshold.
            settings.automation.autoApproveEnabled = true
            settings.automation.autoApprovalThreshold = .noMajorIssues
            settings.automation.publishOtherReviewThreadReplies = true
        }
        // These tests isolate publication/re-review from the independent acceptance workflow.
        settings.automation.autoResolveAcceptedFeedback = false
        if assistantWorked {
            let work = AssistantAutomationRunner.MergeRequestWork(host: host, projectID: 1, iid: 2)
            let key = AssistantAutomationRunner.JobKey(
                assistant: .codex, work: work, username: "me", workspace: "", access: .gitLabRead
            )
            settings.assistantHandoffs.append(.init(id: UUID(), key: key, title: "Review", prompt: "Review",
                createdAt: Date(), allowsPush: false, execution: .init(state: .succeeded), workflow: .review))
        }
        let glab = gitlab.service(host: host, username: "me")
        let monitor = MergeRequestAttentionMonitor(
            glab: glab, settings: settings, verdictDirectory: folder.appending(path: "verdicts"),
            aiAssessmentDirectory: folder.appending(path: "ai-assessments"), followUpDirectory: folder,
            provenanceDirectory: folder.appending(path: "comment-origins"),
            canAutomate: { _ in
                duringAutomationCheck?(gitlab)
                return !gitlab.has("assistant-unavailable")
            },
            approvalReadClock: approvalReadClock, approvalReadWait: { _ in },
            verifyActionPrompt: verifyActionPrompt,
            verifyReReview: { input, _, _ in
                try await reReviewGate?()
                try JSONEncoder().encode(input).store(in: gitlab, as: "verifier-input.json")
                gitlab.append("verification.log", "verified\n")
                if gitlab.has("fail-verification") { throw ReReviewVerifier.VerificationError.failed }
                if gitlab.has("unavailable-verification") { throw ReReviewVerifier.VerificationError.unavailable }
                if let assessment { return assessment }
                return ReReviewAssessment(notes: input.discussions.flatMap(\.notes).filter {
                    $0.system != true && $0.author?.id != input.authorID
                }.compactMap { note in
                    note.id.map { .init(noteID: $0, state: .addressed, reason: "Verified fixture correction") }
                })
            },
            verifyDraftProofRecovery: verifyDraftRecovery ?? { _, _, _ in throw DraftProofRecoveryVerifier.Failure.failed },
            assessAIOrigin: assessAIOrigin ?? { _, notes, _, _, _, _, _ in
                .init(notes: notes.compactMap { note in note.id.map {
                    .init(noteID: $0, classification: .uncertain, confidence: .uncertain, evidence: "No AI provenance in this fixture.",
                        addressesUser: false)
                } })
            }
        )
        return Harness(folder: folder, defaults: defaults, suite: suite, settings: settings, glab: glab, gitlab: gitlab, monitor: monitor)
    }

    @Test func deletingOneDraftPreservesOtherAndNewDrafts() async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        let draft = try #require(item.drafts.first)
        var current = try #require(JSONSerialization.jsonObject(with: Data(draftJSON.utf8)) as? [[String: Any]])
        current.append(["id": 99, "author_id": 3, "note": "Saved in GitLab"])
        try JSONSerialization.data(withJSONObject: current).store(in: harness.gitlab, as: "drafts.json")
        await harness.monitor.deleteDraft(draft, from: item.id)
        #expect(harness.log("delete.log").contains("/draft_notes/11"))
        #expect(harness.monitor.currentOpenItems.first?.drafts.map(\.id) == [12, 99])
        #expect(harness.log("publish.log").isEmpty)
        #expect(harness.log("drafts.json").contains("Someone else's draft"))
    }

    @Test(arguments: ["ignore", "delete", "edited", "otherFinding", "changedDiscussion", "changedTarget"], [false, true])
    func onlyTheExplicitlyIgnoredFindingStopsBlockingApproval(scenario: String, reply: Bool) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publicationMode = .manual
        harness.settings.automation.autoApprovalThreshold = .noIssues
        let body = "Is the BotNet report available for this revision?"
        if reply {
            try harness.write("discussions.json", #"[{"id":"reviewer-thread","notes":[{"id":40,"author":{"id":8},"body":"Resolved from my side. Another concern still needs checking.","resolvable":true,"resolved":false}]}]"#)
        }
        func draftJSON(_ text: String) -> String {
            reply ? #"[{"id":11,"author_id":3,"discussion_id":"reviewer-thread","note":"\#(text)"}]"#
                : #"[{"id":11,"author_id":3,"note":"\#(text)"}]"#
        }
        try harness.write("drafts.json", draftJSON(body))
        try harness.recordVerdict("classified_findings", head: head,
            findingLevels: reply ? ["40": scenario == "otherFinding" ? "major" : "none"] : [:],
            draftFindingLevels: ["11": "major"], generalFindingLevel: !reply && scenario == "otherFinding" ? "major" : "none")
        if scenario == "edited" {
            try harness.write("drafts.json", draftJSON("Different concern under the same draft ID"))
        }
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        let draft = try #require(item.drafts.first)
        if scenario == "delete" {
            await harness.monitor.deleteDraft(draft, from: item.id)
        } else {
            await harness.monitor.ignoreReviewFinding(draft, from: item.id)
        }
        try await harness.poll()
        #expect(harness.monitor.currentOpenItems.first?.drafts.isEmpty == true)
        #expect(harness.log("delete.log").contains("/draft_notes/11"))
        #expect(harness.log("approve.log").isEmpty)

        let directory = harness.folder.appending(path: "verdicts")
        let work = AssistantAutomationRunner.MergeRequestWork(host: host, projectID: 1, iid: 2)
        let ignored = try IgnoredReviewFindings.load(for: work, userID: 3, in: directory)
        let instructions = try ignored.instructions()
        #expect(instructions.contains(try #require(draft.note)) == (scenario != "delete"))
        #expect(instructions.contains("reviewer-thread") == (reply && scenario != "delete"))
        if reply, let note = draft.note {
            #expect(ignored.matches(body: note, path: nil, discussionID: "reviewer-thread") == (scenario != "delete"))
            #expect(!ignored.matches(body: note, path: nil, discussionID: "another-thread"))
            #expect(!ignored.matches(body: note, path: nil, discussionID: nil))
        }
        #expect(try IgnoredReviewFindings.load(for: work, userID: 4, in: directory).instructions().isEmpty)
        #expect(try IgnoredReviewFindings.load(for: .init(host: host, projectID: 1, iid: 3), userID: 3, in: directory).instructions().isEmpty)

        if scenario == "changedDiscussion" {
            try harness.write("discussions.json", #"[{"id":"new","notes":[{"id":99,"author":{"id":9},"body":"New concern"}]}]"#)
        } else if scenario == "changedTarget" {
            try harness.write("request.json", harness.log("request.json").replacingOccurrences(of: #""target_branch":"main""#,
                with: #""target_branch":"release""#))
        }
        try await harness.poll()
        #expect(await harness.monitor.finishCommentReview(try #require(harness.monitor.currentOpenItems.first)))
        try await harness.poll()
        #expect(harness.log("approve.log").contains("/approve") == (scenario == "ignore"))
        if reply {
            let writes = harness.gitlab.requests.filter { $0.method != "GET" }
            #expect(writes.allSatisfy { !$0.endpoint.contains("/discussions") })
            #expect(harness.log("publish.log").isEmpty)
        }
    }

    @Test(arguments: ["authored", "resolvingReply", "changedDraft", "failedDelete"])
    func ignoringRequiresTheCurrentDraftOnAnMRUnderReview(scenario: String) async throws {
        let harness = try makeHarness(assistantWorked: false, authored: scenario == "authored")
        defer { harness.cleanUp() }
        try harness.write("drafts.json", scenario == "resolvingReply"
            ? #"[{"id":11,"author_id":3,"note":"Draft finding","discussion_id":"thread","resolve_discussion":true}]"#
            : #"[{"id":11,"author_id":3,"note":"Draft finding"}]"#)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        let draft = try #require(item.drafts.first)
        if scenario == "changedDraft" {
            try harness.write("drafts.json", #"[{"id":11,"author_id":3,"note":"Changed in GitLab"}]"#)
        }
        if scenario == "failedDelete" { try harness.write("fail-delete", "yes") }
        await harness.monitor.ignoreReviewFinding(draft, from: item.id)

        let instructions = try IgnoredReviewFindings.load(for: .init(host: host, projectID: 1, iid: 2),
            userID: 3, in: harness.folder.appending(path: "verdicts")).instructions()
        #expect(instructions.contains("Draft finding") == (scenario == "failedDelete"))
        #expect(harness.log("delete.log").isEmpty)
        #expect(harness.monitor.currentOpenItems.first?.draftCount == 1)
        #expect(harness.log("approve.log").isEmpty)
    }

    @Test func deletionSerializesWithPublicationAndOtherDeletionOnTheSameMR() async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        let first = try #require(item.drafts.first), second = try #require(item.drafts.last)
        try harness.write("hold-delete", "yes")
        let deletion = Task { await harness.monitor.deleteDraft(first, from: item.id) }
        let deadline = ContinuousClock.now + .seconds(2)
        while harness.log("delete.log").isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let started = !harness.log("delete.log").isEmpty
        if started {
            await harness.monitor.publishDrafts(of: item.id)
            await harness.monitor.deleteDraft(second, from: item.id)
            #expect(harness.log("publish.log").isEmpty && harness.log("selected.log").isEmpty)
            #expect(harness.log("delete.log").split(separator: "\n").count == 1)
        }
        try harness.write("release-delete", "yes")
        await deletion.value
        try #require(started)
        #expect(harness.monitor.currentOpenItems.first?.drafts == [second])
    }

    @Test func changedDraftIsNotDeletedAndItsNewContentIsShown() async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        let draft = try #require(item.drafts.first)
        try harness.write("drafts.json", draftJSON.replacingOccurrences(of: "Handle nil here.", with: "Changed in GitLab"))
        await harness.monitor.deleteDraft(draft, from: item.id)
        #expect(harness.log("delete.log").isEmpty)
        #expect(harness.monitor.currentOpenItems.first?.drafts.first?.note == "Changed in GitLab")
        #expect(harness.monitor.confirmationStates[item.id] == .changed)
    }

    @Test func failedDeletionKeepsDraftsAvailable() async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        try harness.write("fail-delete", "yes")
        await harness.monitor.deleteDraft(try #require(item.drafts.first), from: item.id)
        #expect(harness.monitor.currentOpenItems.first?.drafts == item.drafts)
        #expect(harness.monitor.confirmationStates[item.id] == .failed)
    }

    @Test func changedAccountCannotDeleteDrafts() async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        try harness.write("live-user.json", #"{"id":9,"username":"other"}"#)
        await harness.monitor.deleteDraft(try #require(item.drafts.first), from: item.id)
        #expect(harness.log("delete.log").isEmpty)
        #expect(harness.monitor.currentOpenItems.first?.drafts == item.drafts)
        #expect(harness.monitor.confirmationStates[item.id] == .failed)
    }

    @Test func externalDeletionIsReconciledWithoutDeletingAnythingElse() async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        try harness.write("drafts.json", "[]")
        await harness.monitor.deleteDraft(try #require(item.drafts.first), from: item.id)
        #expect(harness.log("delete.log").isEmpty)
        #expect(harness.monitor.currentOpenItems.first?.draftCount == 0)
        #expect(harness.monitor.currentItems.first?.requiresCommentReview == true)
    }

    @Test func externalDraftRemovalKeepsTheHumanCheckpointAcrossRefreshAndRestart() async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try await harness.poll()
        try harness.write("drafts.json", "[]")
        await harness.monitor.refreshPendingDrafts()
        let item = try #require(harness.monitor.currentItems.first)
        #expect(item.draftCount == 0)
        #expect(item.requiresCommentReview)
        #expect(!item.canApprove)
        let reloaded = SettingsManager(defaults: harness.defaults)
        #expect(!reloaded.pendingCommentReviews.isEmpty)
        try await harness.poll()
        #expect(harness.monitor.currentItems.first?.requiresCommentReview == true)
    }

    @Test func publishingInTheAppFinishesTheHumanCheckpoint() async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        await harness.monitor.publishDrafts(of: item.id)
        #expect(harness.monitor.currentOpenItems.first?.requiresCommentReview == false)
        #expect(harness.settings.pendingCommentReviews.isEmpty)
    }

    @Test(arguments: [false, true])
    func extraContextNeverReachesGitLabWhenDraftsArePublished(_ automatic: Bool) async throws {
        // given
        let harness = try makeHarness(assistantWorked: automatic)
        defer { harness.cleanUp() }
        if automatic { harness.settings.automation.publishDraftsWithoutConfirmation = true }
        try harness.write("drafts.json", draftJSON)
        let drafts = try JSONDecoder().decode([GitLabDraftNote].self, from: Data(draftJSON.utf8)).filter { $0.authorID == 3 }
        let marker = "LOCAL-ONLY-EXTRA-CONTEXT-\(UUID().uuidString)"
        let context = AICommentProvenanceStore.Context(host: host, username: "me", userID: 3, projectID: 1, iid: 2)
        let origins = harness.folder.appending(path: "comment-origins")
        try AICommentProvenanceStore.recordGenerated(drafts.map {
            .init(id: $0.id!, bodySHA256: AICommentAssessmentStore.digest($0.note!),
                extraContext: "## \(marker)\n- `/merge`\n/approve", proposedSolution: true)
        }, baseline: [], current: drafts, context: context, runID: UUID(), headSHA: head, in: origins)
        let contexts = AICommentProvenanceStore.extraContexts(context: context, in: origins)
        try #require(drafts.allSatisfy { contexts.forDraft($0)?.proposedSolution == true })
        // when
        if automatic {
            try harness.recordVerdict("objections", head: head)
            try await harness.poll()
            try await harness.poll()
        } else {
            try await harness.poll()
            let item = try #require(harness.monitor.currentItems.first)
            await harness.monitor.publishDrafts(of: item.id)
        }
        // then
        #expect(harness.log("selected.log").contains("/draft_notes/12/publish"))
        #expect(!harness.gitlab.requests.isEmpty)
        #expect(harness.gitlab.requests.allSatisfy { !$0.command.contains(marker) })
    }

    @Test func aNewDraftObservedByTheFastRefreshArmsTheCheckpoint() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.autoApproveEnabled = false
        try harness.recordVerdict("no_objections", head: head)
        try await harness.poll()
        try #require(harness.monitor.currentItems.first?.canApprove == true)
        try harness.write("drafts.json", draftJSON)
        await harness.monitor.refreshPendingDrafts()
        #expect(harness.monitor.currentItems.first?.requiresCommentReview == true)
        try harness.write("drafts.json", "[]")
        await harness.monitor.refreshPendingDrafts()
        #expect(harness.monitor.currentItems.first?.requiresCommentReview == true)
        #expect(!harness.settings.pendingCommentReviews.isEmpty)
    }

    @Test func interruptedPollKeepsTheObservedReviewForTheOriginalAccount() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        withObservationTracking {
            _ = harness.settings.pendingCommentReviews
        } onChange: {
            MainActor.assumeIsolated { harness.glab.currentUsername = "another-user" }
        }
        try await harness.poll()
        try #require(harness.glab.currentUsername == "another-user")
        let target = try #require(harness.settings.pendingCommentReviews.first)
        #expect(target.username == "me")
        let restarted = SettingsManager(defaults: harness.defaults)
        #expect(restarted.pendingCommentReviews == [target])
        #expect(restarted.commentReviewProgress[target]?.observedDraftIDs == [11, 12])
    }

    @Test(arguments: [false, true])
    func automaticPublicationAfterADeletionStillNeedsTheHumanToFinish(_ inApp: Bool) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publishDraftsWithoutConfirmation = true
        try harness.write("drafts.json", draftJSON)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        if inApp {
            await harness.monitor.deleteDraft(try #require(item.drafts.first), from: item.id)
        } else {
            try harness.write("drafts.json", #"[{"id":12,"author_id":3,"note":"Thanks, looks fixed.","discussion_id":"abc"}]"#)
        }
        try await harness.poll()
        try await harness.poll()
        #expect(harness.log("selected.log").contains("/draft_notes/12/publish"))
        #expect(harness.monitor.currentOpenItems.first?.draftCount == 0)
        #expect(harness.monitor.currentOpenItems.first?.requiresCommentReview == true)
    }

    @Test func automaticPublicationOfTheWholeReviewNeedsNoExtraConfirmation() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publishDraftsWithoutConfirmation = true
        try harness.write("drafts.json", draftJSON)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        try await harness.poll()
        #expect(harness.log("selected.log").contains("/draft_notes/12/publish"))
        #expect(harness.monitor.currentOpenItems.first?.draftCount == 0)
        #expect(harness.settings.pendingCommentReviews.isEmpty)
    }

    @Test func publicationDoesNotFinishCommentReviewForANewerCommit() async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        try harness.write("request-after-publish.json", harness.log("request.json").replacingOccurrences(of: head, with: String(repeating: "f", count: 40)))
        await harness.monitor.publishDrafts(of: item.id)
        #expect(harness.monitor.currentItems.first?.draftCount == 1)
        #expect(harness.monitor.confirmationStates[item.id] == .changed)
        #expect(harness.monitor.currentItems.first?.requiresCommentReview == true)
        #expect(!harness.settings.pendingCommentReviews.isEmpty)
    }

    @Test func aPartialSelectionDoesNotFinishWhenAnotherDraftDisappearsInGitLab() async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        try harness.write("after-selected-publish.json", "[]")
        let target = MRDiscussionTarget(host: host, username: "me", projectID: 1, iid: 2, url: item.url)
        await harness.monitor.publishDrafts([try #require(item.drafts.first)], for: target)
        #expect(harness.monitor.currentOpenItems.first?.draftCount == 0)
        #expect(harness.monitor.currentOpenItems.first?.requiresCommentReview == true)
    }

    @Test func explicitCompletionRefusesANewDraftSavedInGitLab() async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try await harness.poll()
        try harness.write("drafts.json", "[]")
        await harness.monitor.refreshPendingDrafts()
        let item = try #require(harness.monitor.currentItems.first)
        try harness.write("drafts.json", draftJSON)
        await harness.monitor.finishCommentReview(item)
        #expect(harness.monitor.currentItems.first?.requiresCommentReview == true)
        #expect(harness.monitor.currentItems.first?.draftCount == 2)
        #expect(harness.monitor.confirmationStates[item.id] == .changed)
    }

    @Test func explicitCompletionUnlocksTheCheckpointAfterExternalDeletion() async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try await harness.poll()
        try harness.write("drafts.json", "[]")
        await harness.monitor.refreshPendingDrafts()
        let item = try #require(harness.monitor.currentItems.first)
        await harness.monitor.finishCommentReview(item)
        #expect(harness.monitor.currentOpenItems.first?.requiresCommentReview == false)
        #expect(harness.settings.pendingCommentReviews.isEmpty)
    }

    @Test func completionReadCannotCloseAReopenedCheckpoint() async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try await harness.poll()
        try harness.write("drafts.json", "[]")
        await harness.monitor.refreshPendingDrafts()
        let displayed = try #require(harness.monitor.currentItems.first)
        let target = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: 2)
        let revision = harness.settings.commentReviewRevision(for: target)
        let original = try #require(harness.gitlab.handler)
        harness.gitlab.handler = { call in
            if call.endpoint.hasPrefix("/projects/1/merge_requests/2/draft_notes") {
                harness.settings.completeCommentReview(for: target)
                harness.settings.beginCommentReview(for: target)
            }
            return try await original(call)
        }

        let finished = await harness.monitor.finishCommentReview(displayed)
        #expect(!finished)
        #expect(harness.settings.pendingCommentReviews.contains(target))
        #expect(harness.settings.commentReviewRevision(for: target) == revision + 1)
    }

    @Test func completionRechecksACommentAddedDuringTheDraftRead() async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try await harness.poll()
        try harness.write("drafts.json", "[]")
        await harness.monitor.refreshPendingDrafts()
        let displayed = try #require(harness.monitor.currentItems.first)
        let original = try #require(harness.gitlab.handler)
        harness.gitlab.handler = { call in
            if call.endpoint.hasPrefix("/projects/1/merge_requests/2/draft_notes") {
                harness.gitlab.write("discussions.json", #"[{"id":"late","notes":[{"id":99,"author":{"id":9},"body":"New blocking feedback","system":false}]}]"#)
            }
            return try await original(call)
        }

        let finished = await harness.monitor.finishCommentReview(displayed)
        #expect(!finished)
        #expect(!harness.settings.pendingCommentReviews.isEmpty)
        #expect(harness.monitor.confirmationStates[displayed.id] == .changed)
    }

    @Test func persistedCommentReviewReachesTheActualMacCardAndAttentionProjection() async throws {
        let harness = try makeHarness(assistantWorked: false, authored: true)
        defer { harness.cleanUp() }
        harness.settings.automation.applyPreset(.manual, for: .codex)
        harness.settings.glabPath = harness.glab.glabPath
        harness.settings.resolvedHost = host
        harness.settings.beginCommentReview(for: .init(host: host, username: "me", projectID: 1, iid: 2))
        let service = TodoMonitorService(settings: harness.settings, glab: harness.glab)
        defer { service.stopTimer() }
        service.attention.refresh(host: host, username: "me", todos: [])
        let deadline = ContinuousClock.now + .seconds(5)
        while service.attention.isLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!service.attention.isLoading && !service.attention.hasError)
        let row = try #require(service.boardSnapshot.own.first)
        #expect(service.userAttention.hasAttention && row.needsAttention)
        let card = MRCardPresentation(row: row, monitor: service, allowsRemoval: false)
        #expect(card.humanAction?.kind == .commentReview)
        #expect(card.actionLabel.map { String(localized: $0) } == String(localized: .CommentReview.commentReviewFinish))
    }

    @Test(arguments: ["head", "discussion", "account"])
    func explicitCompletionIsBoundToTheDisplayedSnapshot(change: String) async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try await harness.poll()
        try harness.write("drafts.json", "[]")
        await harness.monitor.refreshPendingDrafts()
        let item = try #require(harness.monitor.currentItems.first)
        switch change {
        case "head": try harness.write("request.json", harness.log("request.json").replacingOccurrences(of: head, with: String(repeating: "f", count: 40)))
        case "discussion": try harness.write("discussions.json", #"[{"id":"new","notes":[{"id":99,"author":{"id":9},"body":"Another concern","system":false}]}]"#)
        default: try harness.write("live-user.json", #"{"id":4,"username":"me"}"#)
        }
        let finished = await harness.monitor.finishCommentReview(item)
        #expect(!finished)
        #expect(harness.monitor.currentItems.first?.requiresCommentReview == true)
        #expect(!harness.settings.pendingCommentReviews.isEmpty)
        #expect(harness.log("approve.log").isEmpty && harness.log("re-review.log").isEmpty)
    }

    @Test func deletingAllDraftsStillNeedsCompletionBeforeApproval() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publicationMode = .manual
        try harness.write("drafts.json", draftJSON)
        try harness.recordVerdict("no_objections", head: head)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        for draft in item.drafts { await harness.monitor.deleteDraft(draft, from: item.id) }
        try await harness.poll()
        #expect(harness.monitor.currentItems.first?.draftCount == 0)
        #expect(harness.monitor.currentItems.first?.requiresCommentReview == true)
        #expect(harness.log("approve.log").isEmpty)
        await harness.monitor.finishCommentReview(try #require(harness.monitor.currentItems.first))
        try await harness.poll()
        #expect(harness.log("approve.log").contains("/approve"))
    }


    @Test(arguments: ["selected", "all", "remote"], ["current", "captureFailure", "postFailure", "plain"])
    func publicationRecordsOnlyCertainAppOriginsAndDisplayFailuresNeverChangePublication(flow: String, evidence: String) async throws {
        // given
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        let body = "App generated reply"
        try harness.write("drafts.json", #"[{"id":11,"author_id":3,"note":"App generated reply","discussion_id":"thread"}]"#)
        try harness.write("discussions.json", #"[{"id":"thread","notes":[{"id":30,"author":{"id":8,"username":"reviewer"},"body":"Feedback","system":false}]}]"#)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        let draft = try #require(item.drafts.first)
        let context = AICommentProvenanceStore.Context(host: host, username: "me", userID: 3, projectID: 1, iid: 2)
        let directory = harness.folder.appending(path: "comment-origins")
        if evidence != "plain" {
            try AICommentProvenanceStore.recordGenerated([.init(id: 11, bodySHA256: AICommentAssessmentStore.digest(body))],
                baseline: [], current: [draft], context: context, runID: UUID(), headSHA: head, in: directory)
        }
        let after = #"[{"id":"thread","notes":[{"id":30,"author":{"id":8,"username":"reviewer"},"body":"Feedback","system":false},{"id":40,"author":{"id":3,"username":"me"},"body":"App generated reply","system":false}]}]"#
        try harness.write("published-discussions.json", after)
        let handler = try #require(harness.gitlab.handler)
        var failedRead = false
        harness.gitlab.handler = { call in
            let hasPublished = !harness.log("selected.log").isEmpty || !harness.log("publish.log").isEmpty
            if call.endpoint.contains("/discussions?"), !failedRead,
               (evidence == "captureFailure" && !hasPublished) || (evidence == "postFailure" && hasPublished) {
                failedRead = true
                return InMemoryGitLab.output(code: 1)
            }
            return try await handler(call)
        }
        if flow != "remote" { try harness.write("inject-unseen-draft", "yes") }
        // when
        if flow == "all" { await harness.monitor.publishDrafts(of: item.id) }
        else if flow == "remote" {
            let result = await harness.monitor.publishRemoteDrafts(of: item.id, head: head, expectedDrafts: [draft])
            #expect(result.remoteStatus == .completed)
        } else {
            await harness.monitor.publishDrafts([draft], for: .init(host: host, username: "me", projectID: 1, iid: 2, url: item.url))
        }
        // then
        let writes = harness.gitlab.requests.filter { $0.method != "GET" && $0.endpoint.contains("draft_notes") }
        #expect(writes.count == 1)
        #expect(writes.first?.method == "PUT" && writes.first?.endpoint.hasSuffix("/draft_notes/11/publish") == true)
        if flow != "remote" {
            #expect(harness.monitor.currentOpenItems.first?.drafts.compactMap(\.id) == [99])
        }
        #expect(harness.monitor.confirmationStates[item.id] == nil)
        let published = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: Data(after.utf8))[0].notes[1]
        #expect(AICommentProvenanceStore.isGenerated(published, discussionID: "thread", context: context, in: directory) == (evidence == "current"))
        let event = try #require(harness.settings.automationEvents.first { $0.action == .publication })
        #expect(event.origin == .manual && event.state == .completed)
        #expect(event.publishedNoteID == (["current", "plain"].contains(evidence) ? 40 : nil))
        let receipt = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
        #expect(receipt.contains("App generated reply"))
        #expect(receipt.contains(#""draftID":11"#))
        #expect(receipt.contains(#""discussionID":"thread""#))
        #expect(failedRead == (["captureFailure", "postFailure"].contains(evidence)))
    }

    @Test(arguments: ["selected", "all", "remote"], ["open", "closedAfterPreview", "closedBeforePreview"])
    func confirmedPublicationKeepsRepliesToResolvedThreadsPrivate(flow: String, threadState: String) async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        let open = #"[{"id":"thread","notes":[{"id":30,"author":{"id":8,"username":"reviewer"},"body":"Feedback","system":false,"resolvable":true,"resolved":false}]}]"#
        let closed = open.replacingOccurrences(of: #""resolved":false"#, with: #""resolved":true"#)
        try harness.write("discussions.json", threadState == "closedBeforePreview" ? closed : open)
        try harness.write("drafts.json", #"[{"id":11,"author_id":3,"note":"Correction already in the diff","discussion_id":"thread"}]"#)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        let draft = try #require(item.drafts.first)
        if threadState == "closedAfterPreview" { try harness.write("discussions.json", closed) }

        if flow == "remote" {
            let result = await harness.monitor.publishRemoteDrafts(of: item.id, head: head, expectedDrafts: [draft])
            #expect(result.remoteStatus == (threadState == "open" ? .completed : .changed))
        } else if flow == "all" {
            await harness.monitor.publishDrafts(of: item.id)
        } else {
            await harness.monitor.publishDrafts([draft], for: manualTarget)
        }

        let writes = harness.gitlab.requests.filter { $0.method != "GET" && $0.endpoint.contains("draft_notes") }
        #expect(writes.count == (threadState == "open" ? 1 : 0))
        #expect(harness.log("drafts.json").contains("Correction already in the diff") == (threadState != "open"))
        #expect(harness.monitor.confirmationStates[item.id] == (threadState == "open" ? nil : .discussionResolved))
    }

    @Test(arguments: [AutomationPublicationMode.all, .aiReplies], [false, true])
    func automaticPublicationRequiresPermissionForAnotherReviewersThread(_ mode: AutomationPublicationMode, optedIn: Bool) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publicationMode = mode
        harness.settings.automation.publishOtherReviewThreadReplies = optedIn
        try harness.write("drafts.json", #"[{"id":11,"author_id":3,"note":"Verified correction","discussion_id":"abc"}]"#)
        try harness.write("discussions.json", duoDiscussion)
        try harness.recordVerdict("objections", head: head)

        try await harness.poll()
        #expect(harness.monitor.currentItems.first?.automaticDraftIDs == (optedIn ? [11] : []))
        try await harness.poll()
        #expect(harness.log("selected.log").contains("/draft_notes/11/publish") == optedIn)
        #expect(harness.log("drafts.json").contains("Verified correction") == !optedIn)
    }

    @Test(arguments: ["all", "aiOnly"], ["current", "captureFailure", "postFailure", "ledgerWriteFailure"])
    func automaticPublicationRecordsOriginsWithoutLettingDisplayFailuresBlockReplies(mode: String, evidence: String) async throws {
        // given
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publishDraftsWithoutConfirmation = mode == "all"
        harness.settings.automation.publishAIRepliesWithoutConfirmation = mode == "aiOnly"
        try harness.write("drafts.json", #"[{"id":11,"author_id":3,"note":"Generated automatic reply","discussion_id":"abc"}]"#)
        try harness.write("discussions.json", duoDiscussion)
        try harness.recordVerdict("objections", head: head)
        let drafts = try JSONDecoder().decode([GitLabDraftNote].self, from: harness.gitlab.data("drafts.json"))
        let draft = try #require(drafts.first)
        let context = AICommentProvenanceStore.Context(host: host, username: "me", userID: 3, projectID: 1, iid: 2)
        let directory = harness.folder.appending(path: "comment-origins")
        try AICommentProvenanceStore.recordGenerated([.init(id: 11, bodySHA256: AICommentAssessmentStore.digest(draft.note!))],
            baseline: [], current: drafts, context: context, runID: UUID(), headSHA: head, in: directory)
        if evidence == "ledgerWriteFailure" {
            let scope = try #require(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
            try Data("blocked".utf8).write(to: scope.appending(path: "notes"))
        }
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        #expect(item.automaticDraftIDs == [11])
        #expect(harness.log("selected.log").isEmpty)
        let after = #"[{"id":"abc","notes":[{"id":40,"body":"AI finding","author":{"id":8,"username":"GitLabDuo"},"system":false,"resolvable":true,"resolved":false},{"id":41,"body":"Generated automatic reply","author":{"id":3,"username":"me"},"system":false}]}]"#
        try harness.write("published-discussions.json", after)
        let handler = try #require(harness.gitlab.handler)
        var failedRead = false
        harness.gitlab.handler = { call in
            let hasPublished = !harness.log("selected.log").isEmpty
            if call.endpoint == "/user", harness.monitor.confirmationStates[item.id] == .publishing, !failedRead,
               (evidence == "captureFailure" && !hasPublished) || (evidence == "postFailure" && hasPublished) {
                failedRead = true
                return InMemoryGitLab.output(code: 1)
            }
            return try await handler(call)
        }
        // when
        try await harness.poll()
        // then
        let writes = harness.gitlab.requests.filter { $0.method != "GET" && $0.endpoint.contains("draft_notes") }
        #expect(writes.count == 1 && writes.first?.method == "PUT")
        #expect(harness.log("publish.log").isEmpty)
        #expect(harness.monitor.currentOpenItems.first?.draftCount == 0)
        #expect(harness.monitor.confirmationStates[item.id] == nil)
        let published = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: Data(after.utf8))[0].notes[1]
        #expect(AICommentProvenanceStore.isGenerated(published, discussionID: "abc", context: context, in: directory) == (evidence == "current"))
        let event = try #require(harness.settings.automationEvents.first { $0.action == .publication })
        #expect(event.origin == .automatic && event.state == .completed)
        #expect(event.publishedNoteID == (evidence == "current" ? 41 : nil))
        #expect(failedRead == (evidence == "captureFailure" || evidence == "postFailure"))
    }

    @Test func existingAuthenticatedFollowUpSealSuppliesDisplayOriginAtManualPublication() async throws {
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", #"[{"id":11,"author_id":3,"note":"Sealed AI reply","discussion_id":"thread"}]"#)
        try harness.write("discussions.json", #"[{"id":"thread","notes":[{"id":30,"author":{"id":8,"username":"reviewer"},"body":"Feedback","system":false}]}]"#)
        try harness.verifyFollowUpDrafts()
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        let draft = try #require(item.drafts.first)
        let after = #"[{"id":"thread","notes":[{"id":30,"author":{"id":8,"username":"reviewer"},"body":"Feedback","system":false},{"id":40,"author":{"id":3,"username":"me"},"body":"Sealed AI reply","system":false}]}]"#
        try harness.write("published-discussions.json", after)
        await harness.monitor.publishDrafts([draft], for: .init(host: host, username: "me", projectID: 1, iid: 2, url: item.url))
        let note = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: Data(after.utf8))[0].notes[1]
        #expect(AICommentProvenanceStore.isGenerated(note, discussionID: "thread",
            context: .init(host: host, username: "me", userID: 3, projectID: 1, iid: 2),
            in: harness.folder.appending(path: "comment-origins")))
        #expect(harness.log("selected.log").split(separator: "\n").count == 1)
    }

    @Test func generatedDraftDisplayEvidenceCannotAuthorizeAutomaticPublication() async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", #"[{"id":11,"author_id":3,"note":"Generated","discussion_id":"thread"}]"#)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        let draft = try #require(item.drafts.first)
        try AICommentProvenanceStore.recordGenerated([.init(id: 11, bodySHA256: AICommentAssessmentStore.digest(draft.note!))],
            baseline: [], current: [draft], context: .init(host: host, username: "me", userID: 3, projectID: 1, iid: 2),
            runID: UUID(), headSHA: head, in: harness.folder.appending(path: "comment-origins"))
        harness.settings.automation.publishDraftsWithoutConfirmation = true
        await harness.monitor.publishCheckedDrafts(of: item.id, checkedDraftIDs: [11])
        #expect(harness.log("selected.log").isEmpty && harness.log("publish.log").isEmpty)
    }

    private let draftJSON = #"""
        [{"id":11,"author_id":3,"note":"Handle nil here.","discussion_id":null,
          "position":{"new_path":"Sources/A.swift","new_line":12,"old_path":"Sources/A.swift","old_line":null}},
         {"id":12,"author_id":3,"note":"Thanks, looks fixed.","discussion_id":"abc","position":null},
         {"id":13,"author_id":8,"note":"Someone else's draft","discussion_id":null,"position":null}]
        """#

    private let authorReplyDraftJSON = #"""
        [{"id":11,"author_id":3,"note":"Verified first correction.","discussion_id":"abc","position":null},
         {"id":12,"author_id":3,"note":"Thanks, looks fixed.","discussion_id":"abc","position":null},
         {"id":13,"author_id":8,"note":"Someone else's draft","discussion_id":null,"position":null}]
        """#

    private var manualTarget: MRDiscussionTarget {
        .init(host: host, username: "me", projectID: 1, iid: 2,
              url: URL(string: "https://gitlab.example.org/g/p/-/merge_requests/2")!)
    }

    private let manualDrafts = #"[{"id":11,"author_id":3,"note":"First selected comment"},{"id":12,"author_id":3,"note":"Keep this private","discussion_id":"human"},{"id":14,"author_id":3,"note":"Second selected comment"},{"id":13,"author_id":8,"note":"Another account's draft"}]"#

    private func manualHarness(authored: Bool = false) async throws -> Harness {
        let harness = try makeHarness(assistantWorked: false, authored: authored)
        harness.settings.automation.packageDecision = .disabled
        harness.settings.automation.publicationMode = .manual
        harness.settings.automation.autoReReviewEnabled = false
        harness.settings.automation.scope.mode = .selected
        try harness.write("assistant-unavailable", "yes")
        try harness.write("drafts.json", manualDrafts)
        try await harness.poll()
        return harness
    }

    private func manualSelection(_ harness: Harness) throws -> [GitLabDraftNote] {
        let drafts = try #require(harness.monitor.currentOpenItems.first?.drafts)
        return try [11, 14].map { id in try #require(drafts.first { $0.id == id }) }
    }

    @Test(arguments: ["olderBoard", "missingBoardRead", "newFeedback", "failedDetailsRefresh"])
    func publicationChecksTheDiscussionSeenInDetailsAgainstTheLiveRequest(_ scenario: String) async throws {
        let harness = try await manualHarness()
        defer { harness.cleanUp() }
        let item = try #require(harness.monitor.currentOpenItems.first)
        if scenario == "missingBoardRead" {
            harness.gitlab.write("fail-discussion-read")
            await harness.monitor.refreshPendingDrafts()
            harness.gitlab.remove("fail-discussion-read")
            #expect(harness.monitor.currentOpenItems.first?.commentReviewSnapshot == nil)
        }
        try harness.write("discussions.json", #"[{"id":"human","notes":[{"id":40,"author":{"id":9,"username":"alice"},"body":"Please check retries","system":false}]}]"#)
        let details = MRDiscussionStore(verifyAuthorKind: { _, _ in .regular }, loadOrigins: { _, _ in ([:], .empty) })
        defer { details.cancel() }
        await details.refresh(target: manualTarget, glab: harness.glab)
        try #require(details.hasLoaded && details.authenticatedUserID == 3)
        #expect(details.discussionFingerprint != item.commentReviewSnapshot?.discussionFingerprint)
        if scenario == "failedDetailsRefresh" {
            harness.gitlab.write("fail-discussion-read")
            await details.refresh(target: manualTarget, glab: harness.glab)
            harness.gitlab.remove("fail-discussion-read")
            try #require(details.hasError && details.hasLoaded)
        }
        #expect(details.publicationPreview(target: manualTarget, request: item.mergeRequest,
            accountRevision: harness.glab.accountRevision &+ 1) == nil)
        let preview = try #require(details.publicationPreview(target: manualTarget, request: item.mergeRequest,
            accountRevision: harness.glab.accountRevision))
        let blocked = scenario == "newFeedback" || scenario == "failedDetailsRefresh"
        if blocked {
            // The board is now newer. A user who saw the old text must review this edit.
            try harness.write("discussions.json", harness.log("discussions.json").replacingOccurrences(of: "retries", with: "timeouts"))
            await harness.monitor.refreshPendingDrafts()
        }
        let result = await harness.monitor.publishDrafts(item.drafts, for: manualTarget, preview: preview)

        #expect(result.confirmed == (blocked ? 0 : 3))
        #expect(result.outcome == (blocked ? .stopped(.CommentReview.commentReviewPublicationDiscussionChanged) : .completed))
        #expect(harness.gitlab.requests.filter { $0.method == "PUT" }.count == (blocked ? 0 : 3))
        #expect(harness.monitor.currentOpenItems.first?.drafts == (blocked ? item.drafts : []))
        #expect(harness.settings.pendingCommentReviews.isEmpty == !blocked)
    }

    @Test(arguments: ["recovered", "newFeedback", "editedDraft", "unavailable", "rateLimited"])
    func transientReadBeforeTheFirstWriteRechecksTheEntireSelectionOnce(_ scenario: String) async throws {
        let harness = try await manualHarness()
        defer { harness.cleanUp() }
        let item = try #require(harness.monitor.currentOpenItems.first)
        let handle = try #require(harness.gitlab.handler)
        var checks = 0
        harness.gitlab.handler = { request in
            if request.endpoint.hasSuffix("/approvals") {
                checks += 1
                if checks == 1 || scenario == "unavailable" {
                    if scenario == "newFeedback" {
                        try harness.write("discussions.json", #"[{"id":"new","notes":[{"id":99,"author":{"id":9},"body":"New question","system":false}]}]"#)
                    }
                    if scenario == "editedDraft" {
                        try harness.write("drafts.json", self.manualDrafts.replacingOccurrences(of: "Second selected comment", with: "/merge"))
                    }
                    return InMemoryGitLab.output(error: scenario == "rateLimited" ? "HTTP 429" : "HTTP 503", code: 1)
                }
            }
            return try await handle(request)
        }

        let result = await harness.monitor.publishDrafts(item.drafts, for: manualTarget)

        let expected: DraftPublicationResult.Outcome = switch scenario {
        case "recovered": .completed
        case "newFeedback": .stopped(.CommentReview.commentReviewPublicationDiscussionChanged)
        case "editedDraft": .stopped(.CommentReview.commentReviewPublicationDraftsChanged)
        default: .stopped(.CommentReview.commentReviewPublicationReadFailed)
        }
        #expect(result.outcome == expected)
        #expect(result.confirmed == (scenario == "recovered" ? 3 : 0))
        #expect(harness.gitlab.requests.filter { $0.method == "PUT" }.count == result.confirmed)
        #expect(harness.settings.pendingCommentReviews.isEmpty == (scenario == "recovered"))
        if scenario == "unavailable" { #expect(checks == 2) }
        if scenario == "rateLimited" { #expect(checks == 1) }
    }

    @Test func aLostPublishResponseKeepsTheLockUntilReadbackAndNeverRetriesTheWrite() async throws {
        let harness = try await manualHarness()
        defer { harness.cleanUp() }
        let item = try #require(harness.monitor.currentOpenItems.first)
        let handle = try #require(harness.gitlab.handler)
        harness.gitlab.handler = { request in
            let response = try await handle(request)
            if request.endpoint.hasSuffix("/11/publish") {
                harness.gitlab.write("pause-selected-read")
                return InMemoryGitLab.output(error: "connection reset", code: 1)
            }
            return response
        }
        let pending = Task { await harness.monitor.publishDrafts(item.drafts, for: manualTarget) }
        defer { pending.cancel(); harness.gitlab.write("release-selected-read") }
        try await harness.gitlab.waitFor("selected-read-entered")
        try #require(harness.monitor.confirmationStates[item.id] == .publishing)
        let second = await harness.monitor.publishDrafts(item.drafts, for: manualTarget)
        #expect(second.outcome == .stopped(.DraftPublication.draftPublicationBusy))
        harness.gitlab.write("release-selected-read")
        let result = await pending.value
        #expect(result == .init(confirmed: 0, selected: 3,
            outcome: .stopped(.CommentReview.commentReviewPublicationUnconfirmed), writeUnconfirmed: true))
        #expect(harness.monitor.confirmationStates[item.id] == .failed)
        #expect(harness.gitlab.requests.filter { $0.method == "PUT" }.count == 1)
        #expect(harness.monitor.currentOpenItems.first?.drafts.compactMap(\.id) == [12, 14])
        #expect(!harness.settings.pendingCommentReviews.isEmpty)
    }

    @Test(arguments: ["shortDelay", "stale", "edited", "new"])
    func aDelayedDraftListAfterConfirmedWritesCannotOfferThoseDraftsAgain(_ scenario: String) async throws {
        let harness = try await manualHarness()
        defer { harness.cleanUp() }
        let item = try #require(harness.monitor.currentOpenItems.first)
        let handle = try #require(harness.gitlab.handler)
        var afterWrites = 0
        harness.gitlab.handler = { request in
            if request.method == "GET", request.endpoint.contains("/draft_notes?"), harness.log("selected.log").contains("/14/publish") {
                afterWrites += 1
                if scenario == "new" {
                    return InMemoryGitLab.output(#"[{"id":15,"author_id":3,"note":"A new private draft"}]"#)
                }
                if scenario == "edited" {
                    return InMemoryGitLab.output(#"[{"id":11,"author_id":3,"note":"Different text"}]"#)
                }
                if scenario == "stale" || afterWrites <= 2 { return InMemoryGitLab.output(self.manualDrafts) }
            }
            return try await handle(request)
        }

        let result = await harness.monitor.publishDrafts(item.drafts, for: manualTarget)

        let remainingIDs: [Int] = scenario == "edited" ? [11] : scenario == "new" ? [15] : []
        let expected: DraftPublicationResult.Outcome = switch scenario {
        case "shortDelay": .completed
        case "stale": .reviewPending
        default: .draftsRemaining
        }
        #expect(result == .init(confirmed: 3, selected: 3, outcome: expected))
        #expect(harness.monitor.currentOpenItems.first?.drafts.compactMap(\.id) == remainingIDs)
        #expect(harness.settings.pendingCommentReviews.isEmpty == (scenario == "shortDelay"))
        #expect(harness.gitlab.requests.filter { $0.method == "PUT" }.count == 3)
    }

    @Test func detailsCheckboxesPublishOnlyTheRemainingCheckedDraftAndIgnoreLaterArrivals() async throws {
        // given
        let harness = try await manualHarness(); defer { harness.cleanUp() }
        let drafts = try #require(harness.monitor.currentOpenItems.first?.drafts)
        var selection = DraftPublicationSelection(selectingAll: drafts)
        for draft in drafts where draft.id != 14 { selection.setSelected(false, draft: draft) }
        let checked = selection.selectedDrafts(from: drafts)
        #expect(checked.compactMap(\.id) == [14])
        try harness.write("drafts.json", manualDrafts.replacingOccurrences(of: "]",
            with: #",{"id":15,"author_id":3,"note":"Later arrival"}]"#))
        // when
        await harness.monitor.publishDrafts(checked, for: manualTarget)
        // then
        #expect(harness.log("selected.log").split(separator: "\n").count == 1)
        #expect(harness.log("selected.log").contains("/draft_notes/14/publish"))
        #expect(harness.log("publish.log").isEmpty)
        #expect(harness.monitor.currentOpenItems.first?.drafts.compactMap(\.id) == [11, 12, 15])
    }

    @Test func detailsKeepsTheClickedSelectionAcrossRefreshAndConfirmation() async throws {
        let harness = try await manualHarness(); defer { harness.cleanUp() }
        let item = try #require(harness.monitor.currentOpenItems.first)
        let worker = try publicationWorker(harness, authored: false, state: .running)
        harness.settings.assistantHandoffs.append(worker)
        var session = DraftPublicationSession()
        session.open(with: item.drafts)
        let later = String(manualDrafts.dropLast()) + #",{"id":15,"author_id":3,"note":"Before click"}]"#
        try harness.write("drafts.json", later)
        try await harness.poll()
        let visible = try #require(harness.monitor.currentOpenItems.first?.drafts)
        session.draftsChanged(visible)
        let clicked = session.selection.selectedDrafts(from: visible)
        let workers = harness.monitor.draftWorkerIDs(for: item.id)
        #expect(clicked.compactMap(\.id) == [11, 12, 14])
        #expect(workers == [worker.id])

        try harness.write("drafts.json", String(later.dropLast()) + #",{"id":16,"author_id":3,"note":"During confirmation"}]"#)
        try await harness.poll()
        session.draftsChanged(try #require(harness.monitor.currentOpenItems.first?.drafts))
        let result = await harness.monitor.publishDrafts(clicked, for: manualTarget, confirmedWorkers: workers)
        #expect(result.confirmed == 3)
        #expect(harness.monitor.currentOpenItems.first?.drafts.compactMap(\.id) == [15, 16])
        #expect(harness.log("publish.log").isEmpty)
    }

    @Test(arguments: ["diagnosis", "readOnly", "writer", "newWriter", "edited", "editedLive", "newDraft", "staleEvidence"])
    func phonePublishesTheExactSelectionThroughTheMac(_ scenario: String) async throws {
        let harness = try await manualHarness()
        defer { harness.cleanUp() }
        func projection(contextMatches: Bool = true) throws -> (RemoteCard, MergeRequestAttentionMonitor.Item) {
            let item = try #require(harness.monitor.currentOpenItems.first)
            let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [],
                evidenceMatchesCatalogContext: contextMatches)
            var card = RemoteBoardAdapter.card(item, account: "me@\(host)")
            RemoteBoardAdapter.projectDraftPublication(&card, row: row, attention: harness.monitor,
                account: "me@\(host)", accountRevision: harness.glab.accountRevision, offersBoardShortcut: true)
            return (card, item)
        }

        var worker = try publicationWorker(harness, authored: false, state: .running)
        let (_, initial) = try projection()
        if scenario == "diagnosis" {
            worker.workflow = nil
            worker.blockerDiagnosis = try #require(MergeBlockerDiagnosis(request: try #require(initial.mergeRequest), leftMergeTrain: true))
        }
        if scenario == "readOnly" { worker.readOnlyReview = true }
        harness.settings.assistantHandoffs.append(worker)
        let (shown, _) = try projection(contextMatches: scenario != "staleEvidence")
        #expect((shown.draftPreparationWarning == nil) == ["diagnosis", "readOnly"].contains(scenario))
        if scenario == "staleEvidence" {
            #expect(shown.draftPublication == nil)
            #expect(!shown.actions.contains { $0.kind == .publish })
            return
        }
        let publication = try #require(shown.draftPublication)
        let action = try #require(shown.actions.first { $0.id == RemoteDraftPublication.actionID })
        let argument = try #require(publication.argument(selecting: Set(publication.drafts.filter { $0.id == 14 }.map(\.token))))
        #expect(action.requiresExplicitConfirmation == true && action.suppressibleConfirmationID == nil)

        switch scenario {
        case "newWriter":
            harness.settings.assistantHandoffs.append(try publicationWorker(harness, authored: false, state: .queued))
        case "edited", "editedLive":
            try harness.write("drafts.json", manualDrafts.replacingOccurrences(of: "Second selected comment", with: "Edited"))
            if scenario == "edited" { try await harness.poll() }
        case "newDraft":
            try harness.write("drafts.json", String(manualDrafts.dropLast()) + #",{"id":99,"author_id":3,"note":"Arrived during confirmation"}]"#)
            try await harness.poll()
        default: break
        }
        let (current, item) = try projection()
        let admits = current.offers(action, shownOn: shown, argument: argument)
        #expect(admits == !["newWriter", "edited"].contains(scenario))
        // The confirmation may also become stale after the gate admits it but before dispatch.
        let result = await harness.monitor.publishFromPhone(shown, action: action, argument: argument, item: item,
            accountRevision: harness.glab.accountRevision, target: manualTarget)
        #expect(result.status == (admits && scenario != "editedLive" ? .completed : .changed))
        if admits { #expect(result.message?.isEmpty == false) }
        #expect(harness.log("selected.log").contains("/14/publish") == (admits && scenario != "editedLive"))
        #expect(!harness.log("selected.log").contains("/99/publish"))
        #expect(!harness.log("selected.log").contains("/11/publish"))
        #expect(harness.log("publish.log").isEmpty)
    }

    @Test func directMRPublicationPublishesAllDespiteAWindowSpecificSubset() async throws {
        // given
        let harness = try await manualHarness(); defer { harness.cleanUp() }
        let item = try #require(harness.monitor.currentOpenItems.first)
        var selection = DraftPublicationSelection(selectingAll: item.drafts)
        for draft in item.drafts where draft.id != 14 { selection.setSelected(false, draft: draft) }
        #expect(selection.selectedDrafts(from: item.drafts).count == 1)
        // when
        let result = await harness.monitor.publishDrafts(of: item.id, boardSnapshot: item)
        // then
        #expect(result == .init(confirmed: 3, selected: 3, outcome: .completed))
        #expect(harness.log("publish.log").isEmpty)
        #expect(harness.log("selected.log").split(separator: "\n").count == 3)
        #expect(harness.monitor.currentOpenItems.first?.drafts.isEmpty == true)
    }

    @Test(arguments: ["quickAction", "resolve", "changed"])
    func boardShortcutDoesNotPublishRiskyOrChangedDrafts(_ scenario: String) async throws {
        let harness = try await manualHarness(); defer { harness.cleanUp() }
        let displayed = try #require(harness.monitor.currentItems.first)
        let drafts = switch scenario {
        case "quickAction": #"[{"id":11,"author_id":3,"note":"Reply\n/merge"}]"#
        case "resolve": #"[{"id":11,"author_id":3,"note":"Reply","discussion_id":"human","resolve_discussion":true}]"#
        default: #"[{"id":11,"author_id":3,"note":"Edited but harmless reply"}]"#
        }
        try harness.write("drafts.json", drafts)
        try await harness.poll()
        let current = try #require(harness.monitor.currentItems.first)

        let result = await harness.monitor.publishDrafts(of: current.id, boardSnapshot: scenario == "changed" ? displayed : current)

        #expect(result.outcome == .stopped(.CommentReview.commentReviewPublicationDraftsChanged))
        #expect(harness.log("selected.log").isEmpty && harness.log("publish.log").isEmpty)
        #expect(harness.monitor.confirmationStates[current.id] == .changed)
    }

    @Test func manualPublishAllNeverIncludesAnUnseenQuickActionArrivingAfterTheFirstWrite() async throws {
        let harness = try await manualHarness(); defer { harness.cleanUp() }
        let item = try #require(harness.monitor.currentOpenItems.first)
        try harness.write("inject-unseen-draft", "yes")
        await harness.monitor.publishDrafts(of: item.id)
        #expect(harness.log("publish.log").isEmpty)
        #expect(harness.log("selected.log").split(separator: "\n").count == 3)
        #expect(!harness.log("selected.log").contains("/draft_notes/99/publish"))
        #expect(harness.monitor.currentOpenItems.first?.drafts.compactMap(\.id) == [99])
    }

    @Test(arguments: ["all", "selected"], ["/merge", "resolve"])
    func explicitManualConsentStillPublishesCheckedQuickActions(flow: String, action: String) async throws {
        let harness = try await manualHarness(); defer { harness.cleanUp() }
        try harness.write("drafts.json", action == "resolve"
            ? #"[{"id":11,"author_id":3,"note":"Checked resolution","discussion_id":"human","resolve_discussion":true}]"#
            : #"[{"id":11,"author_id":3,"note":"/merge"}]"#)
        try await harness.poll()
        let item = try #require(harness.monitor.currentOpenItems.first)
        if flow == "all" { await harness.monitor.publishDrafts(of: item.id) }
        else { await harness.monitor.publishDrafts(item.drafts, for: manualTarget) }
        #expect(harness.log("selected.log").contains("/draft_notes/11/publish"))
        #expect(harness.log("publish.log").isEmpty)
    }

    @Test(arguments: ["head", "source", "semantic", "discussion"])
    func manualPublicationRejectsChangesToTheReviewedSourceAndDiscussion(change: String) async throws {
        let harness = try await manualHarness(); defer { harness.cleanUp() }
        let item = try #require(harness.monitor.currentOpenItems.first)
        if change == "discussion" {
            try harness.write("discussions.json", #"[{"id":"new","notes":[{"id":40,"author":{"id":9},"body":"Incoming feedback","system":false}]}]"#)
        } else {
            let source = harness.log("request.json")
            let changed = change == "head" ? source.replacingOccurrences(of: head, with: String(repeating: "f", count: 40))
                : change == "source" ? source.replacingOccurrences(of: #""source_branch":"fix""#, with: #""source_branch":"other""#)
                : source.replacingOccurrences(of: #""title":"Fix""#, with: #""title":"Different scope""#)
            try harness.write("request.json", changed)
        }
        await harness.monitor.publishDrafts(of: item.id)
        #expect(harness.log("selected.log").isEmpty && harness.log("publish.log").isEmpty)
        #expect(harness.monitor.confirmationStates[item.id] == .changed)
    }

    @Test(arguments: ["diagnosis", "readOnly", "unconfirmed", "confirmed", "replaced", "edited", "board"])
    func manualPublicationDuringAgentWork(scenario: String) async throws {
        let harness = try await manualHarness(); defer { harness.cleanUp() }
        let item = try #require(harness.monitor.currentOpenItems.first)
        var worker = try publicationWorker(harness, authored: false, state: .running)
        if scenario == "diagnosis" {
            worker.workflow = nil
            let request = try #require(item.mergeRequest)
            worker.blockerDiagnosis = try #require(MergeBlockerDiagnosis(request: request, leftMergeTrain: true))
        }
        if scenario == "readOnly" { worker.readOnlyReview = true }
        harness.settings.assistantHandoffs.append(worker)
        let writers = harness.monitor.draftWorkerIDs(for: item.id)
        #expect(writers.isEmpty == ["diagnosis", "readOnly"].contains(scenario))
        let selected = try manualSelection(harness)
        if scenario == "edited" {
            try harness.write("drafts.json", manualDrafts.replacingOccurrences(of: "Second selected comment", with: "Edited"))
        } else if scenario == "confirmed" {
            try harness.write("drafts.json", String(manualDrafts.dropLast()) + #",{"id":99,"author_id":3,"note":"New draft"}]"#)
        } else if scenario == "replaced" {
            harness.settings.assistantHandoffs.append(try publicationWorker(harness, authored: false, state: .queued))
        }
        if scenario == "board" {
            await harness.monitor.publishDrafts(of: item.id, boardSnapshot: item, confirmedWorkers: writers)
        } else {
            await harness.monitor.publishDrafts(selected, for: manualTarget,
                confirmedWorkers: scenario == "unconfirmed" ? [] : writers)
        }
        let log = harness.log("selected.log")
        if scenario == "unconfirmed" || scenario == "replaced" {
            #expect(log.isEmpty)
            #expect(harness.monitor.confirmationStates[item.id] == .workerActive)
        } else if scenario == "edited" {
            #expect(log.isEmpty)
            #expect(harness.monitor.confirmationStates[item.id] == .changed)
        } else {
            #expect(log.contains("/draft_notes/11/publish"))
            #expect(log.contains("/draft_notes/14/publish"))
            #expect(log.contains("/draft_notes/12/publish") == (scenario == "board"))
            #expect(!log.contains("/draft_notes/99/publish"))
        }
        #expect(harness.log("publish.log").isEmpty)
    }

    @Test(arguments: ["read", "transport"])
    func aWorkerStartingDuringManualPublicationStopsTheCommandBoundary(stage: String) async throws {
        let harness = try await manualHarness(); defer { harness.cleanUp() }
        let item = try #require(harness.monitor.currentOpenItems.first)
        let worker = try publicationWorker(harness, authored: false, state: .running)
        if stage == "read" { try harness.write("pause-selected-read", "yes") }
        else {
            harness.gitlab.beforeCommand = { request in
                guard request.endpoint.hasSuffix("/publish") else { return }
                harness.gitlab.write("selected-read-entered")
                try await harness.gitlab.waitFor("release-selected-read")
            }
        }
        let pending = Task { await harness.monitor.publishDrafts(of: item.id) }
        defer { pending.cancel(); try? harness.write("release-selected-read", "yes") }
        try await harness.gitlab.waitFor("selected-read-entered")
        harness.settings.assistantHandoffs.append(worker)
        try harness.write("release-selected-read", "yes")
        let result = await pending.value
        #expect(result.outcome == .stopped(.CommentReview.commentReviewPublicationWorkerActive))
        #expect(harness.log("selected.log").isEmpty && harness.log("publish.log").isEmpty)
        #expect(harness.monitor.confirmationStates[item.id] == .workerActive)
    }

    @Test func ownPublishedNotesPermitTheNextManualIDButIncomingFeedbackStopsIt() async throws {
        for incoming in [false, true] {
            let harness = try await manualHarness(); defer { harness.cleanUp() }
            let selected = try manualSelection(harness)
            let external = incoming ? #",{"id":41,"author":{"id":9},"body":"New objection","system":false}"# : ""
            try harness.write("published-discussions.json", #"[{"id":"own","notes":[{"id":40,"author":{"id":3},"body":"First selected comment","system":false}"# + external + "]}]")
            await harness.monitor.publishDrafts(selected, for: manualTarget)
            #expect(harness.log("selected.log").contains("/draft_notes/11/publish"))
            #expect(harness.log("selected.log").contains("/draft_notes/14/publish") == !incoming)
            #expect(harness.log("publish.log").isEmpty)
            let blocked = harness.settings.automationEvents.first { $0.action == .publication && $0.state == .blocked }
            #expect((blocked?.message?.isEmpty == false) == incoming)
        }
    }

    @Test(arguments: [false, true])
    func aCatalogReadBetweenManualWritesOnlyAllowsAlreadyCheckedDiscussionChanges(incoming: Bool) async throws {
        let harness = try await manualHarness()
        defer { harness.cleanUp() }
        let item = try #require(harness.monitor.currentOpenItems.first)
        try harness.write("published-discussions.json", #"""
            [{"id":"human","notes":[
                {"id":40,"author":{"id":3,"username":"me"},"body":"First selected comment","system":false},
                {"id":41,"author":{"id":3,"username":"me"},"body":"Keep this private","system":false},
                {"id":42,"author":{"id":3,"username":"me"},"body":"Second selected comment","system":false}
            ]}]
            """#)
        harness.gitlab.beforeCommand = { request in
            // Return the poll captured after the first write only at the third launch boundary.
            if request.endpoint.hasSuffix("/12/publish"), !incoming {
                harness.gitlab.write("capture-one-discussion")
                harness.monitor.refresh(host: self.host, username: "me", todos: [])
                try await harness.gitlab.waitFor("discussion-captured")
            } else if request.endpoint.hasSuffix("/14/publish") {
                if incoming {
                    try harness.gitlab.editArray("discussions.json") { threads in
                        threads.append(["id": "new", "notes": [["id": 55, "author": ["id": 9], "body": "New feedback"]]])
                    }
                    harness.monitor.refresh(host: self.host, username: "me", todos: [])
                } else {
                    harness.gitlab.write("release-discussion")
                }
                let deadline = ContinuousClock.now + .seconds(3)
                while harness.monitor.isLoading, ContinuousClock.now < deadline { await Task.yield() }
                try #require(!harness.monitor.isLoading)
            }
        }

        let result = await harness.monitor.publishDrafts(item.drafts, for: manualTarget)
        #expect(result.confirmed == (incoming ? 2 : 3))
        #expect(result.selected == 3)
        #expect(result.needsAttention == incoming)
        let writes = harness.gitlab.requests.filter { $0.method == "PUT" }.map(\.endpoint)
        #expect(writes == (incoming ? [11, 12] : [11, 12, 14]).map { "/projects/1/merge_requests/2/draft_notes/\($0)/publish" })
        #expect(harness.monitor.currentOpenItems.first?.drafts.compactMap(\.id) == (incoming ? [14] : []))
        #expect(harness.settings.pendingCommentReviews.isEmpty == !incoming)
    }

    @Test func aFreshDraftPollAllowsTheNextPublicationAfterAnOwnComment() async throws {
        let harness = try await manualHarness(); defer { harness.cleanUp() }
        let selected = try manualSelection(harness)
        try harness.write("published-discussions.json",
            #"[{"id":"own","notes":[{"id":40,"author":{"id":3},"body":"First selected comment","system":false}]}]"#)

        await harness.monitor.publishDrafts([selected[0]], for: manualTarget)
        await harness.monitor.refreshPendingDrafts()
        await harness.monitor.publishDrafts([selected[1]], for: manualTarget)

        #expect(harness.log("selected.log").contains("/draft_notes/11/publish"))
        #expect(harness.log("selected.log").contains("/draft_notes/14/publish"))
        #expect(harness.monitor.currentOpenItems.first?.drafts.compactMap(\.id) == [12])
    }

    @Test func anOwnPublicationRefreshesAndContinuesEnabledAutomation() async throws {
        let harness = try makeHarness(assistantWorked: true); defer { harness.cleanUp() }
        harness.settings.automation.publicationMode = .manual
        try harness.write("drafts.json", draftJSON)
        try harness.write("discussions.json", duoDiscussion)
        try harness.write("published-discussions.json",
            String(duoDiscussion.dropLast()) + #",{"id":"own","notes":[{"id":41,"author":{"id":3},"body":"Handle nil here.","system":false}]}]"#)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        let item = try #require(harness.monitor.currentOpenItems.first)
        let draft = try #require(item.drafts.first { $0.id == 11 })
        harness.settings.automation.publicationMode = .all

        await harness.monitor.publishDrafts([draft], for: manualTarget)

        let deadline = ContinuousClock.now + .seconds(2)
        while (harness.settings.automationEvents.filter { $0.action == .publication }.count < 2
                || harness.monitor.isLoading), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let publications = harness.settings.automationEvents.filter { $0.action == .publication }
        #expect(publications.map(\.origin) == [.automatic, .manual])
        #expect(harness.log("selected.log").split(separator: "\n").count == 2)
        #expect(harness.monitor.currentOpenItems.first?.requiresCommentReview == false)
    }

    @Test(arguments: ["failure", "ambiguous"], [(false, false), (false, true), (true, false), (true, true)])
    func retryPublishesOnlyRemainingIDsAfterPartialOrAmbiguousManualPublication(outcome: String, scenario: (Bool, Bool)) async throws {
        let (authored, incoming) = scenario
        let harness = try await manualHarness(authored: authored); defer { harness.cleanUp() }
        let id = try #require(harness.monitor.currentOpenItems.first?.id)
        let published = #"[{"id":"human","notes":[{"id":40,"author":{"id":3,"username":"me"},"body":"First selected comment","system":false},{"id":41,"author":{"id":3,"username":"me"},"body":"Keep this private","system":false},{"id":42,"author":{"id":3,"username":"me"},"body":"Second selected comment","system":false}]}]"#
        try harness.write("published-discussions.json", published)
        if outcome == "failure" { try harness.write("fail-publish-id", "14") }
        else { try harness.write("ambiguous-publish-id", "11") }
        await harness.monitor.publishDrafts(of: id)
        #expect(harness.monitor.currentOpenItems.first?.drafts.contains { $0.id == 11 } == false)
        let firstWrites = harness.log("selected.log").split(separator: "\n").count
        #expect(firstWrites == (outcome == "failure" ? 2 : 1))
        harness.gitlab.remove("fail-publish-id")
        harness.gitlab.remove("ambiguous-publish-id")
        if incoming {
            let changed = harness.log("discussions.json").dropLast() + #",{"id":"new","notes":[{"id":50,"author":{"id":9,"username":"alice"},"body":"New objection","system":false}]}]"#
            try harness.write("discussions.json", String(changed))
        }
        await harness.monitor.publishDrafts(of: id)
        #expect(harness.log("selected.log").components(separatedBy: "/draft_notes/11/publish").count == 2)
        #expect(harness.log("selected.log").split(separator: "\n").count == (incoming ? firstWrites : 3))
        #expect(harness.monitor.currentOpenItems.first?.drafts.isEmpty == !incoming)
        if incoming { #expect(harness.monitor.confirmationStates[id] == .changed) }
        #expect(harness.log("publish.log").isEmpty)
    }

    @Test(arguments: [false, true])
    func anAmbiguousManualResponseNeverClaimsAIProvenanceOrCompletesTheHumanCheckpoint(hasPublicNote: Bool) async throws {
        let harness = try await manualHarness(); defer { harness.cleanUp() }
        try harness.write("drafts.json", #"[{"id":11,"author_id":3,"note":"First selected comment"}]"#)
        try await harness.poll()
        let item = try #require(harness.monitor.currentOpenItems.first)
        let context = AICommentProvenanceStore.Context(host: host, username: "me", userID: 3, projectID: 1, iid: 2)
        let directory = harness.folder.appending(path: "comment-origins")
        try AICommentProvenanceStore.recordGenerated([.init(id: 11, bodySHA256: AICommentAssessmentStore.digest("First selected comment"))],
            baseline: [], current: item.drafts, context: context, runID: UUID(), headSHA: head, in: directory)
        let after = #"[{"id":"own","notes":[{"id":40,"author":{"id":3,"username":"me"},"body":"First selected comment","system":false}]}]"#
        if hasPublicNote { try harness.write("published-discussions.json", after) }
        try harness.write("ambiguous-publish-id", "11")
        await harness.monitor.publishDrafts(of: item.id)
        let note = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: Data(after.utf8))[0].notes[0]
        #expect(!AICommentProvenanceStore.isGenerated(note, discussionID: "own", context: context, in: directory))
        #expect(harness.monitor.currentOpenItems.first?.drafts.isEmpty == true)
        #expect(harness.monitor.confirmationStates[item.id] == .failed)
        #expect(!harness.settings.pendingCommentReviews.isEmpty)
        #expect(harness.log("selected.log").split(separator: "\n").count == 1)
    }

    @Test(arguments: [false, true])
    func selectedManualDraftsPublishOnlyTheReviewedSubsetWithoutAutomationOrCLI(authored: Bool) async throws {
        let harness = try await manualHarness(authored: authored); defer { harness.cleanUp() }
        let selected = try manualSelection(harness)
        let result = await harness.monitor.publishDrafts(selected, for: manualTarget)
        #expect(result == .init(confirmed: 2, selected: 2, outcome: .draftsRemaining))
        #expect(harness.log("selected.log").contains("/draft_notes/11/publish"))
        #expect(harness.log("selected.log").contains("/draft_notes/14/publish"))
        #expect(!harness.log("selected.log").contains("/draft_notes/12/publish"))
        #expect(harness.log("publish.log").isEmpty)
        #expect(harness.monitor.currentOpenItems.first?.drafts.compactMap(\.id) == [12])
        #expect(harness.log("drafts.json").contains("Another account's draft"))
        #expect(harness.monitor.confirmationStates[.init(projectID: 1, iid: 2)] == nil)
    }

    @Test(arguments: ["body", "deleted", "position", "discussion", "resolve"])
    func anySelectedDraftChangeAbortsBeforePublishingEvenAnUnchangedFirstDraft(change: String) async throws {
        let harness = try await manualHarness(); defer { harness.cleanUp() }
        let selected = try manualSelection(harness)
        var drafts = try #require(JSONSerialization.jsonObject(with: Data(harness.log("drafts.json").utf8)) as? [[String: Any]])
        if change == "deleted" { drafts.removeAll { $0["id"] as? Int == 14 } }
        else if let index = drafts.firstIndex(where: { $0["id"] as? Int == 14 }) {
            if change == "body" { drafts[index]["note"] = "Changed selected body" }
            if change == "discussion" { drafts[index]["discussion_id"] = "changed-thread" }
            if change == "resolve" { drafts[index]["resolve_discussion"] = true }
            if change == "position" { drafts[index]["position"] = ["new_path": "Changed.swift", "new_line": 9] }
        }
        try JSONSerialization.data(withJSONObject: drafts).store(in: harness.gitlab, as: "drafts.json")
        await harness.monitor.publishDrafts(selected, for: manualTarget)
        #expect(harness.log("selected.log").isEmpty && harness.log("publish.log").isEmpty)
        #expect(harness.monitor.confirmationStates[.init(projectID: 1, iid: 2)] == .changed)
        #expect(harness.monitor.currentOpenItems.first?.draftCount == (change == "deleted" ? 2 : 3))
    }

    @Test(arguments: ["edit", "add"])
    func unrelatedDraftChangesDoNotBroadenOrBlockTheReviewedSelection(change: String) async throws {
        let harness = try await manualHarness(); defer { harness.cleanUp() }
        let selected = try manualSelection(harness)
        let updated = change == "edit" ? manualDrafts.replacingOccurrences(of: "Keep this private", with: "Changed private comment")
            : manualDrafts.replacingOccurrences(of: "]", with: #",{"id":15,"author_id":3,"note":"A newly added private comment"}]"#)
        try harness.write("drafts.json", updated)
        await harness.monitor.publishDrafts(selected, for: manualTarget)
        #expect(harness.log("selected.log").split(separator: "\n").count == 2)
        #expect(!harness.log("selected.log").contains("/draft_notes/15/publish"))
        #expect(harness.log("publish.log").isEmpty)
        #expect(harness.monitor.currentOpenItems.first?.draftCount == (change == "add" ? 2 : 1))
    }

    @Test(arguments: ["empty", "duplicate", "missingID", "zeroID", "negativeID", "foreign", "missingBody", "blankBody"])
    func invalidManualSelectionCannotPublishAnything(invalid: String) async throws {
        let harness = try await manualHarness(); defer { harness.cleanUp() }
        let original = try manualSelection(harness)
        let selected: [GitLabDraftNote]
        if invalid == "empty" { selected = [] }
        else if invalid == "duplicate" { selected = [original[0], original[0]] }
        else {
            var item: [String: Any] = ["id": 11, "author_id": 3, "note": "First selected comment"]
            if invalid == "missingID" { item.removeValue(forKey: "id") }
            if invalid == "zeroID" { item["id"] = 0 }
            if invalid == "negativeID" { item["id"] = -1 }
            if invalid == "foreign" { item["author_id"] = 8 }
            if invalid == "missingBody" { item.removeValue(forKey: "note") }
            if invalid == "blankBody" { item["note"] = " \n " }
            selected = try JSONDecoder().decode([GitLabDraftNote].self, from: JSONSerialization.data(withJSONObject: [item]))
        }
        await harness.monitor.publishDrafts(selected, for: manualTarget)
        #expect(harness.log("selected.log").isEmpty && harness.log("publish.log").isEmpty)
        #expect(harness.monitor.currentOpenItems.first?.draftCount == 3)
    }

    @Test(arguments: ["host", "username", "project", "iid", "url"])
    func selectedDraftPublicationIsBoundToTheReviewedMergeRequestAndAccount(change: String) async throws {
        let harness = try await manualHarness(); defer { harness.cleanUp() }
        let selected = try manualSelection(harness)
        let target = MRDiscussionTarget(host: change == "host" ? "another.example.org" : host,
            username: change == "username" ? "another" : "me", projectID: change == "project" ? 99 : 1,
            iid: change == "iid" ? 99 : 2,
            url: change == "url" ? URL(string: "https://gitlab.example.org/wrong/project/-/merge_requests/2")! : manualTarget.url)
        await harness.monitor.publishDrafts(selected, for: target)
        #expect(harness.log("selected.log").isEmpty && harness.log("publish.log").isEmpty)
        #expect(harness.monitor.currentOpenItems.first?.draftCount == 3)
    }

    @Test(arguments: ["failure", "changed", "account"])
    func partialManualPublicationPreservesRemainingDraftsAndStopsBeforeAnyUnsafeNextWrite(stop: String) async throws {
        let harness = try await manualHarness(authored: true); defer { harness.cleanUp() }
        let selected = try manualSelection(harness)
        if stop == "failure" { try harness.write("fail-publish-id", "14") }
        if stop == "changed" {
            try harness.write("after-selected-publish.json", manualDrafts.replacingOccurrences(of: "Second selected comment", with: "Edited after first publish")
                .replacingOccurrences(of: #"{"id":11,"author_id":3,"note":"First selected comment"},"#, with: ""))
        }
        if stop == "account" { try harness.write("user-after-selected-publish.json", #"{"id":4,"username":"another"}"#) }
        let result = await harness.monitor.publishDrafts(selected, for: manualTarget)
        #expect(result.confirmed == 1 && result.selected == 2 && result.needsAttention)
        #expect(harness.log("selected.log").contains("/draft_notes/11/publish"))
        #expect(!harness.log("selected.log").contains("/draft_notes/14/publish"))
        #expect(harness.log("publish.log").isEmpty)
        #expect(harness.monitor.currentOpenItems.first?.drafts.compactMap(\.id) == [12, 14])
        #expect(harness.monitor.confirmationStates[.init(projectID: 1, iid: 2)] == (stop == "changed" ? .changed : .failed))
    }

    @Test func liveAuthenticatedUserMismatchStopsSelectedPublicationBeforeTheFirstWrite() async throws {
        let harness = try await manualHarness(); defer { harness.cleanUp() }
        let selected = try manualSelection(harness)
        try harness.write("live-user.json", #"{"id":4,"username":"me"}"#)
        await harness.monitor.publishDrafts(selected, for: manualTarget)
        #expect(harness.log("selected.log").isEmpty && harness.log("publish.log").isEmpty)
        #expect(harness.monitor.confirmationStates[.init(projectID: 1, iid: 2)] == .failed)
    }

    @Test func accountSwitchDuringSelectedDraftReadCannotPublishOrChangeTheNewAccountsConfirmation() async throws {
        let harness = try await manualHarness(); defer { harness.cleanUp() }
        let selected = try manualSelection(harness)
        try harness.write("pause-selected-read", "yes")
        let target = manualTarget
        let task = Task { await harness.monitor.publishDrafts(selected, for: target) }
        defer { task.cancel(); try? harness.write("release-selected-read", "yes") }
        let deadline = ContinuousClock.now + .seconds(3)
        while !harness.gitlab.has("selected-read-entered"), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(harness.gitlab.has("selected-read-entered"))
        harness.glab.currentUsername = "another"
        try harness.write("live-user.json", #"{"id":4,"username":"another"}"#)
        harness.monitor.refresh(host: host, username: "another", todos: [])
        try harness.write("release-selected-read", "yes")
        let result = await task.value
        #expect(result.outcome == .stopped(.DraftPublication.draftPublicationSessionChanged))
        let refreshDeadline = ContinuousClock.now + .seconds(5)
        while harness.monitor.isLoading, ContinuousClock.now < refreshDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(harness.log("selected.log").isEmpty && harness.log("publish.log").isEmpty)
        #expect(harness.monitor.confirmationStates[.init(projectID: 1, iid: 2)] == nil)
    }

    @Test func reviewingProgressSeparatesStaleEvidenceFromOtherReviewersOpenThreads() async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        harness.settings.automation.autoApproveEnabled = false
        let threads = #"[{"id":"mine","notes":[{"id":40,"author":{"id":3},"body":"Use a safe fallback","system":false,"resolvable":true,"resolved":true},{"id":41,"author":{"id":9},"body":"Fallback implemented","system":false}]},{"id":"other","notes":[{"id":50,"author":{"id":8},"body":"Other reviewer's condition","system":false,"resolvable":true,"resolved":false}]}]"#
        try harness.write("discussions.json", threads)
        try harness.recordVerdict("no_objections", head: head)
        try await harness.poll()
        #expect(harness.monitor.currentOpenItems.first?.reviewingProgress == .waitingForOtherDiscussions)
        let edited = threads.replacingOccurrences(of: "Other reviewer's condition", with: "Additional condition")
        try harness.write("discussions.json", edited)
        try await harness.poll()
        #expect(harness.monitor.currentOpenItems.first?.reviewingProgress == .needsReview)
        try harness.recordVerdict("no_objections", head: head)
        try await harness.poll()
        #expect(harness.monitor.currentOpenItems.first?.reviewingProgress == .waitingForOtherDiscussions)
        try harness.write("discussions.json", edited.replacingOccurrences(of: "\"resolved\":false", with: "\"resolved\":true"))
        try await harness.poll()
        #expect(harness.monitor.currentOpenItems.first?.reviewingProgress == .current)
    }

    @Test(arguments: ["failed-discussions", "incomplete-discussions", "different-head", "failed-drafts"])
    func quickRefreshDropsReviewProgressWhenItsSnapshotCannotBeValidated(_ failure: String) async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        #expect(harness.monitor.currentItems.first?.reviewingProgress == .current)
        switch failure {
        case "failed-discussions": try harness.write("fail-discussion-read", "yes")
        case "incomplete-discussions":
            try harness.write("discussions.json", #"[{"id":"partial","notes":[{"id":40,"author":{"id":8},"system":false}]}]"#)
        case "different-head":
            let updatedHead = String(repeating: "b", count: 40)
            try harness.write("request.json", harness.log("request.json").replacingOccurrences(of: head, with: updatedHead))
            try harness.recordVerdict("no_objections", head: updatedHead)
        default: try harness.write("fail-next-draft-read", "yes")
        }
        await harness.monitor.refreshPendingDrafts()
        let refreshed = try #require(harness.monitor.currentItems.first)
        #expect(refreshed.reviewingProgress == nil)
        #expect(refreshed.mergeRequest?.sha == head)
    }

    @Test func quickRefreshRecomputesSameHeadReviewProgressAfterTextAndResolutionChanges() async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try harness.recordVerdict("no_objections", head: head)
        try await harness.poll()
        #expect(harness.monitor.currentItems.first?.reviewingProgress == .current)
        try harness.write("discussions.json", othersThread)
        await harness.monitor.refreshPendingDrafts()
        #expect(harness.monitor.currentItems.first?.reviewingProgress == .needsReview)
        try harness.recordVerdict("no_objections", head: head)
        await harness.monitor.refreshPendingDrafts()
        #expect(harness.monitor.currentItems.first?.reviewingProgress == .waitingForOtherDiscussions)
        try harness.write("discussions.json", othersThread.replacingOccurrences(of: "\"resolved\":false", with: "\"resolved\":true"))
        await harness.monitor.refreshPendingDrafts()
        #expect(harness.monitor.currentItems.first?.reviewingProgress == .current)
    }

    @Test func failedCatalogRefreshCannotRetainCurrentProgressFromAnEarlierSnapshot() async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        #expect(harness.monitor.currentItems.first?.reviewingProgress == .current)
        try harness.write("fail-owned-list", "yes")
        try harness.write("reviewing.json", "[]")
        try harness.write("fail-discussion-read", "yes")
        harness.monitor.refresh(host: host, username: "me", todos: [])
        let deadline = ContinuousClock.now + .seconds(5)
        while harness.monitor.isLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(!harness.monitor.isLoading)
        #expect(harness.monitor.hasError)
        #expect(try #require(harness.monitor.currentItems.first).reviewingProgress == nil)
    }

    @Test func draftsAppearWithPreviewsAndPublishOnlyWhenUnchanged() async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try await harness.poll()

        let item = try #require(harness.monitor.currentItems.first)
        #expect(item.needsConfirmation && !item.canApprove)
        #expect(item.drafts.map(\.kind) == [.line("Sources/A.swift:12"), .reply])

        // Publish only the shown IDs; a new arrival remains private and visible.
        try harness.write("drafts.json", draftJSON.replacingOccurrences(of: "\"id\":13,\"author_id\":8", with: "\"id\":13,\"author_id\":3"))
        await harness.monitor.publishDrafts(of: item.id)
        #expect(harness.log("publish.log").isEmpty)
        #expect(harness.log("selected.log").split(separator: "\n").count == 2)
        #expect(!harness.log("selected.log").contains("/draft_notes/13/publish"))
        #expect(harness.monitor.currentItems.first?.drafts.compactMap(\.id) == [13])

        // A separate confirmation publishes the newly displayed ID.
        await harness.monitor.publishDrafts(of: item.id)
        #expect(harness.log("publish.log").isEmpty && !harness.log("selected.log").isEmpty)
        #expect(harness.monitor.confirmationStates[item.id] == nil)
        #expect(harness.monitor.currentItems.isEmpty)
        #expect(harness.monitor.currentOpenItems.first?.draftCount == 0)
        #expect(harness.monitor.currentOpenItems.first?.drafts.isEmpty == true)
    }

    @Test(arguments: [false, true])
    func publishAllKeepsDuplicateRepliesPrivateOnBothPlatforms(remote: Bool) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", #"""
            [{"id":11,"author_id":3,"note":"Verified the correction.","discussion_id":"review"},
             {"id":12,"author_id":3,"note":"Verified the correction.","discussion_id":"review"}]
            """#)
        try harness.write("discussions.json", #"""
            [{"id":"review","notes":[{"id":40,"author":{"id":8},"system":false,"body":"Please verify"}]}]
            """#)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        try #require(item.duplicateDraftIDs == [12] && !item.requiresDiscussionRecheck)
        #expect(RemoteBoardAdapter.card(item, account: "me@\(host)").actions.contains { $0.kind == .publish })

        if remote {
            let result = await harness.monitor.publishRemoteDrafts(of: item.id, head: head, expectedDrafts: item.drafts)
            #expect(result.remoteStatus == .completed)
        } else {
            await harness.monitor.publishDrafts(of: item.id)
        }

        #expect(harness.log("publish.log").isEmpty)
        #expect(harness.log("selected.log").contains("/11/publish"))
        #expect(!harness.log("selected.log").contains("/12/publish"))
        #expect(!harness.settings.pendingCommentReviews.isEmpty)
        let remaining = try #require(harness.monitor.currentOpenItems.first(where: { $0.id == item.id }))
        try #require(remaining.drafts.compactMap(\.id) == [12])
        #expect(remaining.duplicateDraftIDs == [12])
        #expect(!RemoteBoardAdapter.card(remaining, account: "me@\(host)").actions.contains { $0.kind == .publish })

        if remote {
            let result = await harness.monitor.publishRemoteDrafts(of: item.id, head: head, expectedDrafts: remaining.drafts)
            #expect(result.remoteStatus == .changed)
        } else {
            await harness.monitor.publishDrafts(of: item.id)
        }
        #expect(!harness.log("selected.log").contains("/12/publish"))

        let target = MRDiscussionTarget(host: host, username: "me", projectID: 1, iid: 2, url: item.url)
        await harness.monitor.publishDrafts(remaining.drafts, for: target)
        #expect(harness.log("selected.log").contains("/12/publish"))
    }

    @Test func remotePublicationSendsOnlyTheExactDisplayedDraftIDs() async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        let result = await harness.monitor.publishRemoteDrafts(of: item.id, head: head, expectedDrafts: item.drafts)
        #expect(result.remoteStatus == .completed)
        #expect(harness.log("publish.log").isEmpty)
        #expect(harness.log("selected.log").contains("/11/publish"))
        #expect(harness.log("selected.log").contains("/12/publish"))
        #expect(!harness.log("selected.log").contains("/13/publish"))
        #expect(harness.settings.pendingCommentReviews.isEmpty)
    }

    @Test(arguments: [false, true])
    func remotePublicationRequiresLiveDuplicateCheck(discussionReadFails: Bool) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", #"[{"id":11,"author_id":3,"note":"Reply","discussion_id":"review"}]"#)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        #expect(RemoteBoardAdapter.card(item, account: "me@\(host)").actions.contains { $0.kind == .publish })
        if discussionReadFails {
            try harness.write("fail-discussion-read", "yes")
        } else {
            try harness.write("discussions.json", #"""
                [{"id":"review","notes":[{"id":40,"author":{"id":3,"username":"me"},"system":false,"body":"Reply"}]}]
                """#)
        }
        let observedReadCount = harness.gitlab.requests.filter { $0.endpoint.contains("/discussions?") }.count

        let result = await harness.monitor.publishRemoteDrafts(of: item.id, head: head, expectedDrafts: item.drafts)
        #expect(result.remoteStatus == .changed)
        #expect(harness.log("selected.log").isEmpty && harness.log("publish.log").isEmpty)
        let readCount = harness.gitlab.requests.filter { $0.endpoint.contains("/discussions?") }.count - observedReadCount
        #expect(readCount > 0)
        #expect(harness.monitor.currentOpenItems.first(where: { $0.id == item.id })?.drafts == item.drafts)
    }

    @Test(arguments: ["account", "executable"])
    func remotePublicationRejectsAChangedSessionDuringTheDraftRead(_ change: String) async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        try #require(harness.monitor.hasSyncedCurrentCatalog)
        try #require(item.mergeRequest?.sha == head && item.drafts.compactMap(\.id) == [11, 12])
        let handler = try #require(harness.gitlab.handler)
        var changed = false
        harness.gitlab.handler = { request in
            let response = try await handler(request)
            if !changed, request.method == "GET", request.endpoint.contains("/draft_notes?") {
                changed = true
                if change == "account" {
                    harness.glab.currentUsername = "other"; harness.glab.currentUsername = "me"
                } else { harness.glab.glabPath = URL(fileURLWithPath: "/in-memory/replaced-glab") }
            }
            return response
        }
        let result = await harness.monitor.publishRemoteDrafts(of: item.id, head: head, expectedDrafts: item.drafts)
        #expect(changed)
        #expect(result.remoteStatus == .changed)
        #expect(harness.log("selected.log").isEmpty && harness.log("publish.log").isEmpty)
        #expect(harness.monitor.confirmationStates[item.id] != .publishing)
    }

    @Test func remotePublicationRechecksTheAuthenticatedPrincipalBeforePosting() async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        try harness.write("live-user.json", #"{"id":99,"username":"me"}"#)
        let result = await harness.monitor.publishRemoteDrafts(of: item.id, head: head, expectedDrafts: item.drafts)
        #expect(result.remoteStatus == .changed)
        #expect(harness.log("selected.log").isEmpty && harness.log("publish.log").isEmpty)
    }

    @Test(arguments: ["account", "executable"])
    func remotePublicationStopsAfterASessionChangeDuringTheFirstWrite(_ change: String) async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        let handler = try #require(harness.gitlab.handler)
        var changed = false
        harness.gitlab.handler = { request in
            let response = try await handler(request)
            if request.method == "PUT", request.endpoint.hasSuffix("/11/publish") {
                changed = true
                if change == "account" {
                    harness.glab.currentUsername = "other"; harness.glab.currentUsername = "me"
                } else { harness.glab.glabPath = URL(fileURLWithPath: "/in-memory/replaced-glab") }
            }
            return response
        }
        let result = await harness.monitor.publishRemoteDrafts(of: item.id, head: head, expectedDrafts: item.drafts)
        try #require(changed)
        #expect(result.remoteStatus == .uncertain)
        #expect(harness.log("selected.log").contains("/11/publish"))
        #expect(!harness.log("selected.log").contains("/12/publish"))
        #expect(harness.log("publish.log").isEmpty)
        #expect(harness.monitor.confirmationStates[item.id] != .publishing)
    }

    @Test func selectedPublicationRejectsAnAccountRoundTripDuringTheDraftRead() async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        let target = MRDiscussionTarget(host: host, username: "me", projectID: 1, iid: 2, url: item.url)
        let handler = try #require(harness.gitlab.handler)
        var changed = false
        harness.gitlab.handler = { request in
            let response = try await handler(request)
            if !changed, request.method == "GET", request.endpoint.contains("/draft_notes?") {
                changed = true
                harness.glab.currentUsername = "other"; harness.glab.currentUsername = "me"
            }
            return response
        }
        await harness.monitor.publishDrafts(item.drafts, for: target)
        #expect(changed)
        #expect(harness.log("selected.log").isEmpty && harness.log("publish.log").isEmpty)
        #expect(harness.monitor.confirmationStates[item.id] != .publishing)
    }

    @Test func remotePublicationKeepsAnUnseenDraftPrivateBetweenWrites() async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        try harness.write("inject-unseen-draft", "")
        let result = await harness.monitor.publishRemoteDrafts(of: item.id, head: head, expectedDrafts: item.drafts)
        #expect(result.remoteStatus == .completed)
        #expect(harness.log("selected.log").contains("/11/publish"))
        #expect(harness.log("selected.log").contains("/12/publish"))
        #expect(!harness.log("selected.log").contains("/99/publish"))
    }

    @Test(arguments: ["head", "draft", "quick-action", "resolve"])
    func remotePublicationRejectsChangedOrUnsafeContent(_ change: String) async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        var json = draftJSON
        if change == "quick-action" { json = json.replacingOccurrences(of: "Handle nil here.", with: "/merge") }
        if change == "resolve" { json = json.replacingOccurrences(of: "\"id\":11", with: "\"resolve_discussion\":true,\"id\":11") }
        try harness.write("drafts.json", json)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        if change == "draft" { try harness.write("drafts.json", json.replacingOccurrences(of: "Handle nil here.", with: "Edited")) }
        let result = await harness.monitor.publishRemoteDrafts(of: item.id, head: change == "head" ? "old" : head, expectedDrafts: item.drafts)
        #expect(result.remoteStatus == .changed)
        #expect(harness.log("selected.log").isEmpty && harness.log("publish.log").isEmpty)
    }

    @Test(arguments: [false, true])
    func remotePublishAllRejectsAReplyAfterTheSourceQuestionChanges(_ afterFirstWrite: Bool) async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        let drafts = #"[{"id":11,"author_id":3,"note":"The export uses CSV.","discussion_id":"review"},{"id":12,"author_id":3,"note":"The export is UTF-8.","discussion_id":"review"}]"#
        let original = #"[{"id":"review","notes":[{"id":40,"author":{"id":8,"username":"reviewer"},"system":false,"body":"Which format does the export use?"}]}]"#
        let published = #"[{"id":"review","notes":[{"id":40,"author":{"id":8,"username":"reviewer"},"system":false,"body":"Which format does the export use?"},{"id":41,"author":{"id":3,"username":"me"},"system":false,"body":"The export uses CSV."}]}]"#
        try harness.write("drafts.json", drafts)
        try harness.write("discussions.json", original)
        try harness.write("published-discussions.json", published)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        try #require(RemoteBoardAdapter.card(item, account: "me@\(host)").actions.contains { $0.kind == .publish })
        try #require(item.commentReviewSnapshot != nil)
        let transport = try #require(harness.gitlab.handler)
        var edited = false
        harness.gitlab.handler = { call in
            if !edited, call.endpoint.contains("/discussions?"),
               !afterFirstWrite || harness.log("selected.log").contains("/11/publish") {
                edited = true
                let current = harness.log("discussions.json")
                try harness.write("discussions.json", current.replacingOccurrences(
                    of: "Which format does the export use?", with: "Can the export switch to JSON before approval?"))
            }
            return try await transport(call)
        }

        let result = await harness.monitor.publishRemoteDrafts(of: item.id, head: head, expectedDrafts: item.drafts)

        #expect(edited)
        #expect(result.remoteStatus == (afterFirstWrite ? .partial : .changed))
        let writes = harness.gitlab.requests.filter { $0.endpoint.hasSuffix("/publish") }
        let remaining = try JSONDecoder().decode([GitLabDraftNote].self, from: harness.gitlab.data("drafts.json"))
        #expect(writes.count == (afterFirstWrite ? 1 : 0))
        #expect(remaining == (afterFirstWrite ? Array(item.drafts.dropFirst()) : item.drafts))
    }

    private let othersThread = #"""
        [{"notes":[{"id":40,"author":{"id":8},"system":false,"body":"Please check this","resolvable":true,"resolved":false}]}]
        """#

    private let missingFileClaim = "The configured route catalog was absent from my diff. Please confirm it is included."

    @Test(arguments: ["verified", "unmarked", "spoof", "edited", "humanReply", "otherThread", "preflight"])
    func autoApprovalCanProceedPastOnlyTheVerifiedDuoFalsePositive(_ scenario: String) async throws {
        // given
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        let source = #"{"id":40,"body":"\#(missingFileClaim)","author":{"id":8,"username":"GitLabDuo"},"system":false,"resolvable":true,"resolved":false}"#
        let human = #"{"id":41,"body":"There is still a missing resource.","author":{"id":9,"username":"reviewer"},"system":false,"resolvable":true,"resolved":false}"#
        let reply = scenario == "humanReply" ? "," + human : ""
        let other = scenario == "otherThread" ? #",{"id":"other","notes":[\#(human)]}"# : ""
        let discussions = #"[{"id":"duo","notes":[\#(source)\#(reply)]}\#(other)]"#
        try harness.write("discussions.json", discussions)
        if scenario == "spoof" {
            try harness.write("duo.json", #"{"id":8,"username":"GitLabDuo","bot":false}"#)
        }
        try harness.recordVerdict("no_objections", head: head, nonBlockingDuoNotes:
            scenario == "unmarked" ? nil : ["40": AICommentAssessmentStore.digest(missingFileClaim)])
        if scenario == "edited" {
            try harness.write("discussions.json", discussions.replacingOccurrences(of: missingFileClaim, with: "The new route crashes."))
        }
        if scenario == "preflight" {
            let original = try #require(harness.gitlab.handler)
            harness.gitlab.handler = { request in
                if request.endpoint == "/users/8", !harness.monitor.confirmationStates.isEmpty {
                    harness.gitlab.write("duo-preflight-checked")
                    return InMemoryGitLab.output(#"{"id":8,"username":"GitLabDuo","bot":false}"#)
                }
                return try await original(request)
            }
        }

        // when
        try await harness.poll()

        // then
        #expect(harness.log("approve.log").contains("sha=\(head)") == (scenario == "verified"))
        #expect(harness.gitlab.requests.filter { $0.method != "GET" }.allSatisfy { $0.endpoint.hasSuffix("/approve") })
        if scenario == "preflight" { #expect(harness.gitlab.has("duo-preflight-checked")) }
        if scenario == "verified" {
            try await harness.poll()
            #expect(harness.monitor.currentOpenItems.first?.reviewingProgress == .current)
            #expect(harness.log("approve.log").split(separator: "\n").count == 1)
        }
    }

    @Test func optionalDuoClarificationCanBePublishedBeforeApproval() async throws {
        // given
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publicationMode = .aiReplies
        let source = #"{"id":40,"body":"\#(missingFileClaim)","author":{"id":8,"username":"GitLabDuo"},"system":false,"resolvable":true,"resolved":false}"#
        let reply = "The generated catalog is included in this diff."
        try harness.write("discussions.json", #"[{"id":"duo","notes":[\#(source)]}]"#)
        try harness.write("drafts.json", #"[{"id":11,"author_id":3,"note":"\#(reply)","discussion_id":"duo"}]"#)
        try harness.write("published-discussions.json", #"[{"id":"duo","notes":[\#(source),{"id":42,"body":"\#(reply)","author":{"id":3,"username":"me"},"system":false,"resolvable":true,"resolved":false}]}]"#)
        try harness.recordVerdict("no_objections", head: head,
            nonBlockingDuoNotes: ["40": AICommentAssessmentStore.digest(missingFileClaim)])

        // when
        try await harness.poll()
        try await harness.poll()
        try await harness.poll()

        // then
        let writes = harness.gitlab.requests.filter { $0.method != "GET" }.map(\.endpoint)
        #expect(writes == ["/projects/1/merge_requests/2/draft_notes/11/publish", "/projects/1/merge_requests/2/approve"])
    }

    @Test func pendingDraftsLeaveReadyWhenDiscussionContentChanges() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        #expect(harness.monitor.currentItems.first?.section == .unpublishedComments)

        try harness.write("discussions.json", othersThread)
        try await harness.poll()
        let stale = try #require(harness.monitor.currentItems.first)
        #expect(stale.section == .open)
        #expect(stale.drafts.count == 2)

        // A new completed review of the same head can make the drafts ready again.
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        #expect(harness.monitor.currentItems.first?.section == .unpublishedComments)
    }

    @Test func visibleInboxRechecksCommentsEvenWhenDraftsHaveNotChanged() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        #expect(harness.monitor.currentItems.first?.section == .unpublishedComments)
        try harness.write("discussions.json", othersThread)
        await harness.monitor.refreshPendingDrafts()
        #expect(harness.monitor.currentItems.first?.section == .open)
        #expect(harness.monitor.currentOpenItems.first?.section == .open)
    }

    @Test func identicalQuickChecksDoNotNotifyDraftEvidenceButChangedCommentsDo() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        await harness.monitor.refreshPendingDrafts()
        let changes = PendingDraftObservationChanges()
        let pending = PendingDraftObservationChanges()
        let progress = PendingDraftObservationChanges()
        withObservationTracking { _ = harness.monitor.items } onChange: { changes.record() }
        withObservationTracking { _ = harness.settings.pendingCommentReviews } onChange: { pending.record() }
        withObservationTracking { _ = harness.settings.commentReviewProgress } onChange: { progress.record() }
        await harness.monitor.refreshPendingDrafts()
        #expect(changes.count == 0)
        #expect(pending.count == 0)
        #expect(progress.count == 0)
        try harness.write("discussions.json", othersThread)
        await harness.monitor.refreshPendingDrafts()
        #expect(changes.count == 1)
        #expect(harness.monitor.currentItems.first?.requiresDiscussionRecheck == true)
        #expect(harness.monitor.currentOpenItems.first?.requiresDiscussionRecheck == true)
    }

    @Test func onlyNewDraftIDsChangeProgressForAnExistingCheckpoint() throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        let settings = harness.settings
        let target = MRAutomationScope.Target.mergeRequest(host: host, username: "me", projectID: 1, iid: 2)
        let pending = PendingDraftObservationChanges()
        let progress = PendingDraftObservationChanges()
        withObservationTracking { _ = settings.pendingCommentReviews } onChange: { pending.record() }
        settings.completeCommentReview(for: target)
        #expect(pending.count == 0)
        let first = GitLabDraftNote(id: 1, authorID: 3, note: "First", discussionID: nil, position: nil)
        let second = GitLabDraftNote(id: 2, authorID: 3, note: "New", discussionID: nil, position: nil)
        let revision = settings.commentReviewRevision(for: target)
        settings.observeCommentReview([first], for: target, revision: revision)
        #expect(pending.count == 1)
        let existing = PendingDraftObservationChanges()
        withObservationTracking { _ = settings.pendingCommentReviews } onChange: { existing.record() }
        withObservationTracking { _ = settings.commentReviewProgress } onChange: { progress.record() }
        settings.observeCommentReview([second, first], for: target, revision: revision)
        #expect(existing.count == 0)
        #expect(progress.count == 1)
        #expect(settings.commentReviewProgress[target]?.observedDraftIDs == [1, 2])
    }

    @Test(arguments: ["cancel", "account-round-trip"])
    func interruptedQuickCheckCannotReplaceConfirmedEvidence(_ interruption: String) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        let original = try #require(harness.gitlab.handler)
        harness.gitlab.handler = { call in
            if call.endpoint.contains("/discussions") {
                harness.gitlab.write("poll-entered")
                try await harness.gitlab.waitFor("release-poll")
                return InMemoryGitLab.output(othersThread)
            }
            return try await original(call)
        }
        let check = Task { await harness.monitor.refreshPendingDrafts() }
        defer { check.cancel(); harness.gitlab.write("release-poll") }
        try await harness.gitlab.waitFor("poll-entered")
        if interruption == "cancel" { check.cancel() }
        else { harness.glab.currentUsername = "other"; harness.glab.currentUsername = "me" }
        harness.gitlab.write("release-poll")
        await check.value
        if interruption == "cancel" {
            #expect(harness.monitor.currentItems.first?.section == .unpublishedComments)
        } else {
            #expect(harness.monitor.currentItems.isEmpty)
        }
        #expect(harness.gitlab.requests.allSatisfy { $0.method == "GET" })
    }

    @Test(arguments: ["head", "title", "description", "source_branch", "target_branch", "source_project_id", "target_project_id", "author", "discussion-body", "discussion-author", "draft-body", "draft-count", "draft-failure", "discussion-failure"])
    func changedQuickCheckEvidenceStillNotifiesAndRetainsTheMRLink(_ change: String) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try harness.write("discussions.json", othersThread)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        await harness.monitor.refreshPendingDrafts()
        let previous = try #require(harness.monitor.currentOpenItems.first)
        let changes = PendingDraftObservationChanges()
        withObservationTracking { _ = harness.monitor.currentOpenItems } onChange: { changes.record() }
        switch change {
        case "head":
            try harness.write("request.json", harness.log("request.json").replacingOccurrences(of: head, with: String(repeating: "b", count: 40)))
        case "title", "description", "source_branch", "target_branch", "source_project_id", "target_project_id", "author":
            var json = try #require(JSONSerialization.jsonObject(with: harness.gitlab.data("request.json")) as? [String: Any])
            if change.hasSuffix("_project_id") { json[change] = 77 }
            else if change == "author" { json[change] = ["id": 18, "username": "other-author", "name": "Other author"] }
            else { json[change] = "Edited requirements" }
            try JSONSerialization.data(withJSONObject: json).store(in: harness.gitlab, as: "request.json")
        case "discussion-body":
            try harness.write("discussions.json", othersThread.replacingOccurrences(of: "Please check this", with: "Edited request"))
        case "discussion-author":
            try harness.write("discussions.json", othersThread.replacingOccurrences(of: "\"id\":8", with: "\"id\":9"))
        case "draft-body":
            try harness.gitlab.editArray("drafts.json") { $0[0]["note"] = "Edited draft" }
        case "draft-count":
            try harness.gitlab.editArray("drafts.json") { $0.removeFirst() }
        case "draft-failure": try harness.write("fail-next-draft-read", "yes")
        default: try harness.write("fail-discussion-read", "yes")
        }
        await harness.monitor.refreshPendingDrafts()
        #expect(changes.count == 1)
        let current = try #require(harness.monitor.currentOpenItems.first)
        #expect(current.url == previous.url)
        #expect(current.draftCount > 0)
        let changedRequest = ["head", "title", "description", "source_branch", "target_branch", "source_project_id", "target_project_id", "author"].contains(change)
        if changedRequest || change.hasSuffix("failure") { #expect(current.requiresDiscussionRecheck) }
        if changedRequest {
            #expect(!current.canApprove && !current.canConfirmReReview)
            #expect(current.reviewingProgress == nil)
            #expect(current.mergeRequest?.sourceBranch == previous.mergeRequest?.sourceBranch)
            #expect(current.mergeRequest?.targetBranch == previous.mergeRequest?.targetBranch)
        }
    }

    @Test(arguments: ["fail-next-draft-read", "fail-discussion-read"])
    func repeatedQuickReadFailureDoesNotChurnButRecoveryPublishesFreshEvidence(_ failure: String) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        var catalogPasses = 0
        harness.monitor.onRefreshed = { catalogPasses += 1 }
        try harness.write("drafts.json", draftJSON)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        // Finish optional catalog dependencies before observing only quick-read evidence changes.
        let settled = ContinuousClock.now + .seconds(3)
        while catalogPasses < 2, ContinuousClock.now < settled { try await Task.sleep(for: .milliseconds(10)) }
        try #require(catalogPasses >= 2)
        let link = try #require(harness.monitor.currentItems.first?.url)
        try harness.write(failure, "yes")
        await harness.monitor.refreshPendingDrafts()
        try #require(harness.monitor.currentItems.first?.requiresDiscussionRecheck == true)
        let changes = PendingDraftObservationChanges()
        withObservationTracking { _ = harness.monitor.currentOpenItems } onChange: { changes.record() }
        try harness.write(failure, "yes")
        await harness.monitor.refreshPendingDrafts()
        #expect(changes.count == 0)
        #expect(harness.monitor.currentItems.first?.url == link)
        harness.gitlab.remove(failure)
        await harness.monitor.refreshPendingDrafts()
        #expect(changes.count == 1)
        #expect(harness.monitor.currentItems.first?.requiresDiscussionRecheck == false)
        #expect(harness.monitor.currentItems.first?.url == link)
    }

    @Test(arguments: [false, true])
    func draftsWithoutCurrentDiscussionEvidenceRemainAvailableOutsideReady(authored: Bool) async throws {
        let harness = try makeHarness(assistantWorked: true, authored: authored)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        #expect(item.section == .open)
        #expect(item.needsConfirmation && item.drafts.count == 2)
    }

    @Test func authorRepliesNeedCurrentDiscussionEvidence() async throws {
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publishAIRepliesWithoutConfirmation = false
        try harness.write("drafts.json", draftJSON)
        try harness.verifyFollowUpDrafts()
        try harness.assessFollowUpClaims()
        try harness.bindFollowUpDiscussions()
        try await harness.poll()
        #expect(harness.monitor.currentItems.first?.section == .unpublishedComments)

        try harness.write("discussions.json", #"[{"notes":[{"id":50,"author":{"id":8},"body":"Another question","system":false,"resolvable":false}]}]"#)
        await harness.monitor.refreshPendingDrafts()
        #expect(harness.monitor.currentItems.first?.section == .open)
        #expect(harness.monitor.currentItems.first?.drafts.count == 2)
    }

    @Test func quickRefreshInvalidatesManualApprovalAfterNewComment() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.autoApproveEnabled = false
        try harness.recordVerdict("no_objections", head: head)
        try await harness.poll()
        #expect(harness.monitor.currentItems.first?.canApprove == true)
        try harness.write("discussions.json", othersThread)
        await harness.monitor.refreshPendingDrafts()
        #expect(harness.monitor.currentItems.first?.canApprove != true)
        #expect(harness.log("approve.log").isEmpty)
    }

    @Test(arguments: ["fail-next-draft-read", "fail-discussion-read"])
    func failedQuickCheckKeepsDraftsOutsideReady(failure: String) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        #expect(harness.monitor.currentItems.first?.section == .unpublishedComments)
        try harness.write(failure, "yes")
        await harness.monitor.refreshPendingDrafts()
        #expect(harness.monitor.currentItems.first?.section == .open)
        #expect(harness.monitor.currentItems.first?.drafts.count == 2)
    }

    @Test func editedCommentsInvalidateDraftReadinessButResolutionChangesDoNot() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try harness.write("discussions.json", othersThread)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        #expect(harness.monitor.currentItems.first?.section == .unpublishedComments)
        try harness.write("discussions.json", othersThread.replacingOccurrences(of: "\"resolved\":false", with: "\"resolved\":true"))
        await harness.monitor.refreshPendingDrafts()
        #expect(harness.monitor.currentItems.first?.section == .unpublishedComments)
        try harness.write("discussions.json", othersThread.replacingOccurrences(of: "Please check this", with: "Edited request"))
        await harness.monitor.refreshPendingDrafts()
        #expect(harness.monitor.currentItems.first?.section == .open)
    }

    @Test func quickRefreshChecksTheLiveHeadInsteadOfTheListSnapshot() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        #expect(harness.monitor.currentItems.first?.section == .unpublishedComments)
        try harness.write("request.json", harness.log("request.json").replacingOccurrences(of: head, with: String(repeating: "f", count: 40)))
        await harness.monitor.refreshPendingDrafts()
        #expect(harness.monitor.currentItems.first?.section == .open)
    }

    @Test func delayedQuickCheckCannotOverwriteANewerFullPoll() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        try harness.write("capture-one-discussion", "yes")
        let quickCheck = Task { await harness.monitor.refreshPendingDrafts() }
        defer { try? harness.write("release-discussion", "yes") }
        let deadline = ContinuousClock.now + .seconds(5)
        while !harness.gitlab.has("discussion-captured"),
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(harness.gitlab.has("discussion-captured"))
        try harness.write("discussions.json", othersThread)
        try await harness.poll()
        #expect(harness.monitor.currentItems.first?.section == .open)
        try harness.write("release-discussion", "yes")
        await quickCheck.value
        #expect(harness.monitor.currentItems.first?.section == .open)
    }

    @Test func automaticPublicationStopsWhenGitLabRecordsOurApprovalAndResumesAfterReset() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publicationMode = .all
        try harness.write("drafts.json", #"[{"id":11,"author_id":3,"note":"Checked finding"}]"#)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        try harness.write("approvals.json", #"{"approved_by":[{"user":{"id":3}}]}"#)
        try await harness.poll()
        #expect(harness.log("selected.log").isEmpty)
        #expect(harness.monitor.currentItems.first?.drafts.map(\.id) == [11])

        try harness.write("approvals.json", #"{"approved_by":[{"user":{"id":8}}]}"#)
        try await harness.poll()
        #expect(harness.log("selected.log").split(separator: "\n").count == 1)
    }

    @Test(arguments: [false, true])
    func confirmedPublicationKeepsDraftsPrivateWhileOurApprovalIsActive(remote: Bool) async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        try harness.write("approvals.json", #"{"approved_by":[{"user":{"id":3}}]}"#)

        if remote {
            _ = await harness.monitor.publishRemoteDrafts(of: item.id, head: head, expectedDrafts: item.drafts)
        } else {
            await harness.monitor.publishDrafts(of: item.id)
        }

        #expect(harness.log("selected.log").isEmpty)
        #expect(harness.monitor.currentItems.first?.drafts == item.drafts)
    }

    @Test(arguments: [false, true])
    func automaticPublicationRejectsDraftsAfterNewComment(authored: Bool) async throws {
        let harness = try makeHarness(assistantWorked: true, authored: authored)
        defer { harness.cleanUp() }
        harness.settings.automation.publishDraftsWithoutConfirmation = true
        harness.settings.automation.publishAIRepliesWithoutConfirmation = false
        try harness.write("drafts.json", draftJSON)
        if authored { try harness.verifyFollowUpDrafts() }
        else { try harness.recordVerdict("objections", head: head) }
        try await harness.poll()
        #expect(harness.log("selected.log").isEmpty)
        try harness.write("discussions.json", othersThread)
        try await harness.poll()
        #expect(harness.log("selected.log").isEmpty)
        #expect(harness.monitor.currentItems.first?.drafts.count == 2)
    }

    @Test func automaticPublicationRechecksTheExactDraftAfterDiscussionCheck() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publishDraftsWithoutConfirmation = true
        harness.settings.automation.publishAIRepliesWithoutConfirmation = false
        try harness.write("drafts.json", #"[{"id":11,"author_id":3,"note":"Checked finding"}]"#)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        // The full poll reads discussions once; the final publication check reads
        // them again, after its earlier draft read. The ID stays the same.
        try harness.write("edit-after-next-discussion", "yes")
        try await harness.poll()
        #expect(harness.log("selected.log").isEmpty)
        #expect(harness.log("drafts.json").contains("/merge"))
    }

    @Test(arguments: [false, true])
    func removingApprovalDisablesAutomaticApprovalInInheritedScopeAndAcrossRestart(_ losesResponse: Bool) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        let target = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: 2)
        harness.settings.automation.scope.setManualChoice(.inherit, for: target)
        harness.settings.automation.applyPreset(.full, for: .codex)
        try #require(harness.settings.save())
        try harness.write("approvals.json", #"{"approvals_required":1,"approvals_left":0,"approved_by":[{"user":{"id":3,"username":"me"}}]}"#)
        let original = try #require(harness.gitlab.handler)
        harness.gitlab.handler = { call in
            guard call.endpoint.hasSuffix("/unapprove") else { return try await original(call) }
            #expect(harness.settings.actionPreference(.approval, for: target) == .off)
            let response = #"{"approvals_required":1,"approvals_left":1,"approved_by":[]}"#
            harness.gitlab.write("approvals.json", response)
            return losesResponse ? InMemoryGitLab.output(code: 1) : InMemoryGitLab.output(response)
        }
        try await harness.poll()

        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: harness.gitlab.data("request.json"))
        #expect(harness.monitor.autoApproveApplies(to: request, host: host, username: "me"))
        let result = await harness.monitor.changePersonalApproval(.remove, for: request, accountRevision: harness.glab.accountRevision)
        #expect(result == .completed)
        #expect(harness.gitlab.requests.filter { $0.method == "POST" }.map(\.endpoint) == ["/projects/1/merge_requests/2/unapprove"])
        #expect(!harness.monitor.autoApproveApplies(to: request, host: host, username: "me"))
        let restarted = SettingsManager(defaults: harness.defaults)
        #expect(restarted.actionPreference(.approval, for: target) == .off)
        #expect(!restarted.permitsAutomaticAction(.approval, for: request, target: target))
        #expect(restarted.automation.scope[target] == .inherit)
        #expect(restarted.actionPreference(.commentPublication, for: target) == .default)
        let service = TodoMonitorService(settings: restarted, glab: harness.glab)
        defer { service.stopTimer() }
        let editor = MRAutomationScopeEditor(monitor: service, target: target)
        #expect(editor.choice == .default && editor.stateColor == .orange)
        #expect(editor.displayedPreference(for: .approval) == .off && editor.canChoose(.approval))
        await editor.choose(.default, for: .approval)
        #expect(restarted.permitsAutomaticAction(.approval, for: request, target: target))
    }

    @Test(arguments: [false, true])
    func personalApprovalChecksTheDisplayedRevisionAndWorksWithoutAnAssistantVerdict(_ stale: Bool) async throws {
        let harness = try makeHarness(assistantWorked: false, consent: .disabled)
        defer { harness.cleanUp() }
        try harness.write("approvals.json", #"{"approvals_required":1,"approvals_left":1,"approved_by":[],"user_can_approve":true}"#)
        try await harness.poll()
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: harness.gitlab.data("request.json"))
        if stale {
            try harness.write("request.json", harness.gitlab.text("request.json")
                .replacingOccurrences(of: head, with: String(repeating: "f", count: 40)))
        }
        let result = await harness.monitor.changePersonalApproval(.approve, for: request, accountRevision: harness.glab.accountRevision)
        #expect(result == (stale ? .changed : .completed))
        #expect(harness.log("approve.log").contains("sha=\(head)") == !stale)
    }

    @Test func manualApprovalNeedsANoObjectionsVerdictForTheCurrentHead() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.autoApproveEnabled = false
        try await harness.poll()
        #expect(harness.monitor.currentItems.isEmpty)

        try harness.recordVerdict("no_objections", head: String(repeating: "f", count: 40))
        try await harness.poll()
        #expect(harness.monitor.currentItems.isEmpty)

        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        #expect(harness.monitor.currentItems.isEmpty)

        try harness.recordVerdict("no_objections", head: head)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        #expect(item.canApprove && !item.autoApproveReady)
        #expect(harness.log("approve.log").isEmpty)

        await harness.monitor.approve(item.id)
        #expect(harness.log("approve.log").contains("sha=\(head)"))
        #expect(harness.monitor.currentItems.isEmpty)

        // Until GitLab reports the approval, the same head is not offered again.
        try await harness.poll()
        #expect(harness.monitor.currentItems.isEmpty)
        #expect(harness.log("approve.log").split(separator: "\n").count == 1)
    }

    @Test(arguments: ["raw", "otherAccount", "substitutedRun", "tamperedCheckpoint"])
    func automaticApprovalRequiresTheExactAccountAndAuthenticatedCompletedReview(_ evidence: String) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.recordVerdict("no_objections", head: head, authenticated: evidence != "raw")
        let path = harness.folder.appending(path: "verdicts/gitlab.example.org/1-2.json")
        if evidence == "otherAccount" || evidence == "substitutedRun" {
            var value = try JSONDecoder().decode(ReviewVerdict.self, from: Data(contentsOf: path))
            if evidence == "otherAccount" { value.username = "other"; value.userID = 9 }
            else { value.runID = UUID() }
            try JSONEncoder().encode(value).write(to: path)
        }
        if evidence == "tamperedCheckpoint" {
            let run = try #require(harness.settings.assistantHandoffs.last)
            try Data("worker-written completion".utf8).write(to: AssistantJobJournal.checkpointURL(for: run.id))
        }
        try await harness.poll()
        #expect(harness.log("approve.log").isEmpty)
        if evidence == "raw" {
            let item = try #require(harness.monitor.currentItems.first)
            #expect(item.canApprove && !item.autoApproveReady)
            await harness.monitor.approve(item.id)
            #expect(harness.log("approve.log").contains("/approve"))
        }
        if evidence == "otherAccount" {
            #expect(harness.monitor.currentOpenItems.allSatisfy { !$0.canApprove && !$0.autoApproveReady })
        }
    }

    @Test(arguments: [false, true])
    func automaticApprovalWaitsForAFreshReviewAfterADescriptionEdit(_ bound: Bool) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.recordVerdict("no_objections", head: head, bindSemanticContext: bound)
        let directory = harness.folder.appending(path: "verdicts")
        let user = try await harness.glab.fetchAuthenticatedUser(host: host, expectedUsername: "me")
        let verdict = try #require(ReviewVerdictStore.authenticatedVerdict(host: host, projectID: 1,
            iid: 2, user: user, settings: harness.settings, in: directory))
        try #require(verdict.verdict == .noObjections && (verdict.semanticContextFingerprint != nil) == bound)
        let workflow = MergeWorkflowMonitor(defaults: harness.defaults, verdictDirectory: directory)
        var updates: [MergeWorkflowEvent] = []
        if bound {
            await workflow.poll(glab: harness.glab, host: host, user: user, authored: [],
                enabled: [.reviewUpdate], reviewSLA: 3600) { updates += $0; return true }
            try #require(updates.isEmpty)
        }

        let changed = harness.log("request.json").replacingOccurrences(of: #""title":"Fix""#,
            with: #""title":"Fix","description":"Before approval, verify that the export format meets the requirements.""#)
        try harness.write("request.json", changed)
        try harness.write("reviewing.json", "[\(changed)]")
        try await harness.poll()

        #expect(harness.monitor.currentOpenItems.first?.reviewingProgress == .needsReview)
        #expect(harness.log("approve.log").isEmpty)
        await workflow.poll(glab: harness.glab, host: host, user: user, authored: [],
            enabled: [.reviewUpdate], reviewSLA: 3600) { updates += $0; return true }
        #expect(updates.count == 1)
        #expect(updates.first?.context.contains("title and description") == true)
        #expect(updates.first?.reviewUpdateReasons == (bound ? [.metadataChanged] : [.metadataCoverageMissing]))
        #expect(updates.first?.context.contains("Do not review again") == false)
        try harness.recordVerdict("classified_findings", head: head, findingLevels: [:])
        try await harness.poll()
        #expect(harness.log("approve.log").split(separator: "\n").count == 1)
    }

    @Test(arguments: [false, true])
    func aRetargetSchedulesOneFreshReviewEvenWithASimultaneousPush(_ pushed: Bool) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.recordVerdict("no_objections", head: head, bindSemanticContext: true)
        let user = try await harness.glab.fetchAuthenticatedUser(host: host, expectedUsername: "me")
        let workflow = MergeWorkflowMonitor(defaults: harness.defaults, verdictDirectory: harness.folder.appending(path: "verdicts"))
        var updates: [MergeWorkflowEvent] = []
        func poll() async {
            await workflow.poll(glab: harness.glab, host: host, user: user, authored: [],
                enabled: [.reviewUpdate], reviewSLA: 3600, reviewHistory: harness.settings.assistantHandoffs) { updates += $0; return true }
        }
        await poll()
        #expect(updates.isEmpty)

        var changed = harness.log("request.json").replacingOccurrences(of: #""target_branch":"main""#, with: #""target_branch":"release""#)
        try #require(changed != harness.log("request.json"))
        if pushed { changed = changed.replacingOccurrences(of: head, with: String(repeating: "b", count: 40)) }
        try harness.write("request.json", changed)
        try harness.write("reviewing.json", "[\(changed)]")
        await poll()
        await poll()

        #expect(updates.count == 1)
        #expect(updates.first?.context.contains("entire current diff") == true)
        #expect(updates.first?.context.contains("Do not review the code again") == false)
        #expect(updates.first?.reviewUpdateReasons == (pushed ? [.headChanged, .targetChanged] : [.targetChanged]))
    }

    @Test func persistenceHoldStopsAutomaticApprovalButKeepsExplicitFreshApproval() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.recordPersistenceFailure("workflowActivity")
        try harness.recordVerdict("no_objections", head: head)
        try await harness.poll()
        #expect(harness.log("approve.log").isEmpty)
        let item = try #require(harness.monitor.currentItems.first)
        #expect(item.canApprove)
        await harness.monitor.approve(item.id)
        #expect(harness.log("approve.log").split(separator: "\n").count == 1)
    }

    @Test func forgingObservedDraftHistoryCannotNormalizeNewFeedbackForAutomaticApproval() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.recordVerdict("no_objections", head: head)
        try harness.write("discussions.json", #"[{"id":"own","notes":[{"id":40,"author":{"id":3,"username":"me"},"body":"Block this merge","system":false}]}]"#)
        ReviewVerdictStore.rememberDrafts([.init(id: 11, authorID: 3, note: "Block this merge", discussionID: nil, position: nil)],
            host: host, projectID: 1, iid: 2, in: harness.folder.appending(path: "verdicts"))
        try await harness.poll()
        #expect(harness.log("approve.log").isEmpty)
        #expect(harness.monitor.currentOpenItems.allSatisfy { !$0.autoApproveReady })
    }

    @Test func confirmedAppPublicationPreservesAutomaticApprovalWithoutAIOriginEvidence() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publishDraftsWithoutConfirmation = false
        try harness.write("drafts.json", #"[{"id":11,"author_id":3,"note":"Checked reply","discussion_id":"own"}]"#)
        try harness.write("discussions.json", #"[{"id":"own","notes":[]}]"#)
        try harness.recordVerdict("no_objections", head: head)
        try harness.write("published-discussions.json", #"[{"id":"own","notes":[{"id":40,"author":{"id":3,"username":"me"},"body":"Checked reply","system":false}]}]"#)
        try await harness.poll()
        #expect(harness.log("selected.log").isEmpty)
        await harness.monitor.publishDrafts(of: .init(projectID: 1, iid: 2))
        try await harness.poll()
        #expect(harness.log("selected.log").contains("/draft_notes/11/publish"))
        #expect(harness.log("approve.log").contains("/approve"))
    }

    @Test(arguments: ["unchanged", "retargeted", "retargetedProject", "newBase", "legacyUnbound", "noDiffRefs",
                      "pipelineRunning", "pipelineOtherHead", "noPipeline", "tooManyFiles", "cappedSize", "unknownSize"])
    func automaticApprovalUsesTheReviewedTargetRegardlessOfPipelineOrDiffSize(_ change: String) async throws {
        // given
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.applyPreset(.full, for: .codex)
        try harness.recordVerdict("no_objections", head: head, bindTarget: change != "legacyUnbound")
        var request = try #require(JSONSerialization.jsonObject(with: harness.gitlab.data("request.json")) as? [String: Any])
        switch change {
        case "retargeted": request["target_branch"] = "feature-base"
        case "retargetedProject": request["target_project_id"] = 77
        case "newBase": request["diff_refs"] = ["base_sha": String(repeating: "c", count: 40), "head_sha": head]
        case "noDiffRefs": request.removeValue(forKey: "diff_refs")
        case "pipelineRunning": request["head_pipeline"] = ["id": 5, "status": "running", "sha": head]
        case "pipelineOtherHead": request["head_pipeline"] = ["id": 5, "status": "success", "sha": String(repeating: "e", count: 40)]
        case "noPipeline": request.removeValue(forKey: "head_pipeline")
        case "tooManyFiles": request["changes_count"] = "500"
        case "cappedSize": request["changes_count"] = "1000+"
        case "unknownSize": request.removeValue(forKey: "changes_count")
        default: break
        }
        try JSONSerialization.data(withJSONObject: request).store(in: harness.gitlab, as: "request.json")

        // when
        try await harness.poll()

        // then
        let approved = harness.log("approve.log").contains("sha=\(head)")
        let needsFreshEvidence = ["retargeted", "retargetedProject", "newBase", "legacyUnbound", "noDiffRefs"].contains(change)
        #expect(approved == !needsFreshEvidence)
        if needsFreshEvidence {
            // The verdict still offers a manual approval; only the automatic write is withheld.
            let item = try #require(harness.monitor.currentItems.first)
            #expect(!item.autoApproveReady)
            if !change.hasPrefix("retargeted") && change != "newBase" { #expect(item.canApprove) }
        }
    }

    @Test func retargetingBeforeTheFinalApprovalReadPreventsTheAutomaticWrite() async throws {
        // given
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("discussions.json", othersThread)
        try harness.recordVerdict("classified_findings", head: head, findingLevels: ["40": "none"])
        let original = try #require(harness.gitlab.handler)
        let id = MergeRequestAttentionMonitor.Item.ID(projectID: 1, iid: 2)
        var reads = 0
        harness.gitlab.handler = { call in
            if call.endpoint == "/projects/1/merge_requests/2", harness.monitor.confirmationStates[id] == .approving {
                reads += 1
                // The first approval read passes; the final read before the write observes a retarget.
                if reads == 2, var request = try JSONSerialization.jsonObject(with: harness.gitlab.data("request.json")) as? [String: Any] {
                    request["target_branch"] = "feature-base"
                    try JSONSerialization.data(withJSONObject: request).store(in: harness.gitlab, as: "request.json")
                }
            }
            return try await original(call)
        }

        // when
        try await harness.poll()

        // then
        #expect(reads >= 2)
        #expect(harness.log("approve.log").isEmpty)
        #expect(harness.settings.automationEvents.filter { $0.action == .approve || $0.action == .approval }.isEmpty)
    }

    @Test func reviewCompletionBindsOnlyATargetThatStayedTheSameDuringTheReview() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.recordVerdict("no_objections", head: head)
        let index = try #require(harness.settings.assistantHandoffs.indices.last)
        harness.settings.assistantHandoffs[index].execution?.state = .running
        harness.settings.assistantHandoffs[index].mergeRequestURL = URL(string: "https://gitlab.example.org/g/p/-/merge_requests/2")
        let run = harness.settings.assistantHandoffs[index]
        let result = AssistantJobResult(status: .succeeded, summary: "Reviewed")
        let launched = try JSONDecoder().decode(GitLabMergeRequest.self, from: harness.gitlab.data("request.json"))
        let verdicts = harness.folder.appending(path: "verdicts")

        let same = await AssistantJobExecutor.reviewVerdictForCompletion(result, user: .init(id: 3, username: "me"),
            handoff: run, settings: harness.settings, glab: harness.glab, reviewedRequest: launched, directory: verdicts)
        #expect(try #require(same).target == ReviewTargetBinding(launched))
        #expect(same?.target?.targetBranch == "main" && same?.target?.baseSHA == reviewBase)

        var moved = try #require(JSONSerialization.jsonObject(with: harness.gitlab.data("request.json")) as? [String: Any])
        moved["target_branch"] = "feature-base"
        try JSONSerialization.data(withJSONObject: moved).store(in: harness.gitlab, as: "request.json")
        let retargeted = await AssistantJobExecutor.reviewVerdictForCompletion(result, user: .init(id: 3, username: "me"),
            handoff: run, settings: harness.settings, glab: harness.glab, reviewedRequest: launched, directory: verdicts)
        // The review itself is still recorded, but it cannot authorize automatic approval.
        #expect(retargeted != nil && retargeted?.target == nil)
        #expect(retargeted?.launchTarget == ReviewTargetBinding(launched))
    }

    @Test(arguments: [false, true])
    func reviewSummaryIncludesOtherReviewersOpenDiscussions(_ resolvedDuringReview: Bool) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        let discussions = #"""
            [
              {"id":"own","notes":[{"id":40,"author":{"id":3},"body":"My finding","resolvable":true,"resolved":false}]},
              {"id":"other","notes":[
                {"id":41,"author":{"id":8},"body":"Other reviewer's finding","resolvable":true,"resolved":false},
                {"id":45,"author":{"id":3},"body":"My reply","resolvable":true,"resolved":false}
              ]},
              {"id":"second-other","notes":[{"id":42,"author":{"id":8},"body":"Another finding","resolvable":true,"resolved":false}]},
              {"id":"general","notes":[{"id":43,"author":{"id":8},"body":"General comment","resolvable":false}]},
              {"id":"system","notes":[{"id":44,"system":true,"body":"Left review comments"}]}
            ]
            """#
        try harness.write("discussions.json", discussions)
        try harness.recordVerdict("classified_findings", head: head,
            findingLevels: ["40": "major", "41": "major", "42": "minor_code", "43": "none"])
        if resolvedDuringReview {
            try harness.write("discussions.json", discussions.replacingOccurrences(
                of: #""Another finding","resolvable":true,"resolved":false"#,
                with: #""Another finding","resolvable":true,"resolved":true"#))
        }
        let index = try #require(harness.settings.assistantHandoffs.indices.last)
        harness.settings.assistantHandoffs[index].execution?.state = .running
        harness.settings.assistantHandoffs[index].mergeRequestURL = URL(string: "https://gitlab.example.org/g/p/-/merge_requests/2")
        let run = harness.settings.assistantHandoffs[index]
        let outcome = AssistantJobCoordinator.Outcome(result: .init(status: .succeeded,
            summary: "One finding from your account remains open."), output: "")

        let captured = await AssistantJobExecutor.reviewVerdictForCompletion(outcome.result,
            user: .init(id: 3, username: "me"), handoff: run, settings: harness.settings,
            glab: harness.glab, directory: harness.folder.appending(path: "verdicts"))
        let evidence = try #require(captured)
        let reported = evidence.applyingDiscussionSummary(to: outcome)
        try AssistantJobJournal.saveWithLoadedKey(reported, for: run, reviewVerdict: evidence.verdict)

        let total = resolvedDuringReview ? 2 : 3
        let others = resolvedDuringReview ? 1 : 2
        let expected = "Open discussions at review completion (\(total) total, 1 started by your account, \(others) started by others)"
            + "\n\n" + outcome.result.summary
        #expect(reported.summary == expected)
        #expect(AssistantJobJournal.recover(run)?.summary == expected)
    }

    @Test func validatedReviewCompletionCapturesExactPendingDraftsAndFailsClosedWhenTheyCannotBeRead() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", #"[{"id":11,"author_id":3,"note":"Reviewed draft","discussion_id":"own"}]"#)
        try harness.recordVerdict("no_objections", head: head)
        let index = try #require(harness.settings.assistantHandoffs.indices.last)
        harness.settings.assistantHandoffs[index].execution?.state = .running
        harness.settings.assistantHandoffs[index].mergeRequestURL = URL(string: "https://gitlab.example.org/g/p/-/merge_requests/2")
        let run = harness.settings.assistantHandoffs[index]
        let result = AssistantJobResult(status: .succeeded, summary: "Reviewed")
        let captured = await AssistantJobExecutor.reviewVerdictForCompletion(result, user: .init(id: 3, username: "me"),
            handoff: run, settings: harness.settings, glab: harness.glab, directory: harness.folder.appending(path: "verdicts"))
        let evidence = try #require(captured)
        #expect(evidence.drafts == [.init(id: 11, authorID: 3, note: "Reviewed draft", discussionID: "own", position: nil)])
        try harness.write("fail-next-draft-read", "yes")
        let missing = await AssistantJobExecutor.reviewVerdictForCompletion(result, user: .init(id: 3, username: "me"),
            handoff: run, settings: harness.settings, glab: harness.glab, directory: harness.folder.appending(path: "verdicts"))
        #expect(missing == nil)
    }

    @Test(arguments: ["created", "edited"])
    func publishingALaterDraftCannotNormalizeAnOlderCompletedReview(_ change: String) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publishDraftsWithoutConfirmation = false
        try harness.write("discussions.json", #"[{"id":"own","notes":[]}]"#)
        if change == "edited" {
            try harness.write("drafts.json", #"[{"id":11,"author_id":3,"note":"Earlier draft","discussion_id":"own"}]"#)
        }
        try harness.recordVerdict("no_objections", head: head)
        try harness.write("drafts.json", #"[{"id":11,"author_id":3,"note":"New blocking concern","discussion_id":"own"}]"#)
        try harness.write("published-discussions.json", #"[{"id":"own","notes":[{"id":40,"author":{"id":3,"username":"me"},"body":"New blocking concern","system":false}]}]"#)
        try await harness.poll()
        await harness.monitor.publishDrafts(of: .init(projectID: 1, iid: 2))
        try await harness.poll()
        #expect(harness.log("selected.log").contains("/draft_notes/11/publish"))
        #expect(harness.log("approve.log").isEmpty)
    }

    @Test func persistenceFailureDuringTheFinalApprovalAuthReadCannotSubmit() async throws {
        // given
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.recordVerdict("no_objections", head: head)
        let original = try #require(harness.gitlab.handler)
        let id = MergeRequestAttentionMonitor.Item.ID(projectID: 1, iid: 2)
        var approvalAuthReads = 0
        harness.gitlab.handler = { call in
            if call.endpoint == "/user", harness.monitor.confirmationStates[id] == .approving {
                approvalAuthReads += 1
                if approvalAuthReads == 2 { harness.settings.recordPersistenceFailure("automationAttemptReceipts") }
            }
            return try await original(call)
        }

        // when
        try await harness.poll()

        // then
        #expect(approvalAuthReads == 2)
        #expect(harness.log("approve.log").isEmpty)
        #expect(!harness.settings.automaticActionsAllowed)
    }

    @Test(arguments: [1, 3])
    func automaticApprovalReadFailuresDoNotPermanentlyRequireManualApproval(_ failures: Int) async throws {
        let probe = ApprovalUserReadProbe()
        let harness = try makeHarness(assistantWorked: true, approvalReadClock: { probe.now })
        defer { harness.cleanUp() }
        try harness.recordVerdict("no_objections", head: head)
        try harness.write("approval-preflight-failures", String(failures))

        try await harness.poll(timeout: .seconds(15))

        #expect(harness.log("approval-preflight.log").split(separator: "\n").count == failures)
        #expect(harness.log("approve.log").split(separator: "\n").count == (failures == 1 ? 1 : 0))
        #expect(harness.monitor.confirmationStates[.init(projectID: 1, iid: 2)] == nil)
        try harness.write("approval-preflight-failures", "0")
        try await harness.poll()
        #expect(harness.log("approve.log").split(separator: "\n").count == (failures == 1 ? 1 : 0))
        #expect(harness.log("approval-preflight.log").split(separator: "\n").count == failures)
        probe.now = probe.now.addingTimeInterval(ReadOnlyAssessmentRetry.cooldown + 1)
        try await harness.poll()
        #expect(harness.log("approve.log").split(separator: "\n").count == 1)
        #expect(harness.monitor.currentItems.first?.canApprove != true)
    }

    @Test func theAdaptersFinalUserReadCannotCreateAnApprovalWriteFence() async throws {
        let probe = ApprovalUserReadProbe()
        let harness = try makeHarness(assistantWorked: true, duringAutomationCheck: { folder in
            guard probe.armed else { return }
            probe.armed = false
            folder.write("fail-next-approval-user", "yes")
        }, approvalReadClock: { probe.now })
        defer { harness.cleanUp() }
        try harness.recordVerdict("no_objections", head: head)
        try await harness.poll()
        #expect(harness.log("approve.log").isEmpty)
        #expect(harness.monitor.confirmationStates[.init(projectID: 1, iid: 2)] == nil)

        try await harness.poll()
        #expect(harness.log("approve.log").isEmpty)
        probe.now = probe.now.addingTimeInterval(ReadOnlyAssessmentRetry.cooldown + 1)
        try await harness.poll()

        #expect(harness.log("approve.log").split(separator: "\n").count == 1)
        #expect(harness.monitor.currentItems.first?.canApprove != true)
    }

    @Test func anAmbiguousApprovalResponseIsReconciledWithoutAnotherSubmission() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.recordVerdict("no_objections", head: head)
        try harness.write("approval-response-lost", "yes")

        try await harness.poll()

        #expect(harness.log("approve.log").split(separator: "\n").count == 1)
        #expect(harness.monitor.confirmationStates[.init(projectID: 1, iid: 2)] == nil)
        try await harness.poll()
        #expect(harness.log("approve.log").split(separator: "\n").count == 1)
        #expect(harness.monitor.currentItems.first?.canApprove != true)
    }

    @Test func anUnconfirmedApprovalWriteRemainsFencedButManualRetryFirstReconcilesItsEffect() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.recordVerdict("no_objections", head: head)
        try harness.write("fail-approval-write", "yes")
        try await harness.poll()
        try await harness.poll()
        #expect(harness.log("approve.log").split(separator: "\n").count == 1)
        let item = try #require(harness.monitor.currentItems.first)
        #expect(item.canApprove && harness.monitor.confirmationStates[item.id] == .failed)

        // GitLab confirms the original effect only after the unsuccessful readback.
        try harness.write("approvals.json", #"{"approved_by":[{"user":{"id":3,"username":"me"}}]}"#)
        harness.gitlab.remove("fail-approval-write")
        await harness.monitor.approve(item.id)

        #expect(harness.log("approve.log").split(separator: "\n").count == 1)
        #expect(harness.monitor.confirmationStates[item.id] == nil)
    }

    @Test func approvalIsNotOfferedOnceApproved() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.recordVerdict("no_objections", head: head)
        try harness.write("reviewers.json", #"[{"user":{"id":3},"state":"approved"}]"#)
        try await harness.poll()
        #expect(harness.monitor.currentItems.isEmpty)
        #expect(harness.log("approve.log").isEmpty)
    }

    @Test func aReassignedUsernameRechecksApprovalEligibilityOnTheSameHead() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.recordVerdict("no_objections", head: head)
        try await harness.poll()
        try #require(harness.log("approve.log").split(separator: "\n").count == 1)

        harness.settings.automation.autoApproveEnabled = false
        try harness.write("live-user.json", #"{"id":4,"username":"me"}"#)
        _ = try await harness.glab.refreshAuthenticatedAccount()
        try harness.write("reviewers.json", #"[{"user":{"id":4},"state":"reviewed"}]"#)
        try harness.recordVerdict("no_objections", head: head, authenticated: false, userID: 4)
        try await harness.poll()

        #expect(harness.monitor.currentItems.first?.canApprove == true)
    }

    @Test func anAuthorReplyOnTheSameHeadInvalidatesTheEarlierVerdict() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.autoApproveEnabled = false
        try harness.recordVerdict("no_objections", head: head)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        #expect(item.canApprove)
        try harness.write("discussions.json", #"[{"id":"reply","notes":[{"id":71,"author":{"id":9},"system":false,"body":"Please check this approach too","resolvable":false}]}]"#)
        await harness.monitor.approve(item.id)
        #expect(harness.log("approve.log").isEmpty)
        try await harness.poll()
        #expect(harness.monitor.currentItems.first?.canApprove != true)
    }

    @Test(arguments: ["allow", "deny", "uncertain", "blank", "off", "on", "onDenied", "onUncertain",
                      "onUnready", "unready", "switchOn", "changed", "editedPrompt"])
    func approvalPromptChecksReadinessEvenWhenTheUserQualifiesTheMR(_ scenario: String) async throws {
        let optedIn = ["on", "onDenied", "onUncertain", "onUnready"].contains(scenario)
        var scopes: [AutomaticActionPromptVerifier.EvaluationScope] = []
        var gitlab: InMemoryGitLab?
        var settings: SettingsManager?
        let harness = try makeHarness(assistantWorked: true, verifyActionPrompt: { input, _ in
            scopes.append(input.evaluationScope)
            #expect(input.action == .approval && input.target.iid == 2)
            #expect(input.criteria == "Approve Alice's MRs after QA signs off.")
            if scenario == "changed" { gitlab?.write("discussions.json", self.othersThread) }
            if scenario == "editedPrompt" { settings?.automation.autoApprovePrompt.criteria = "Deny all." }
            let decision: AutomaticActionPromptVerifier.Result.Decision = switch scenario {
            case "deny", "onDenied": .deny
            case "uncertain", "onUncertain": .uncertain
            case "switchOn" where input.evaluationScope == .qualificationAndReadiness: .deny
            default: .allow
            }
            return .init(decision: decision, reason: "Checked the author and QA status.")
        })
        defer { harness.cleanUp() }
        gitlab = harness.gitlab
        settings = harness.settings
        let target = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: 2)
        harness.settings.automation.autoApproveMode = .prompt
        harness.settings.automation.autoApprovePrompt.criteria = scenario == "blank" ? " " : "Approve Alice's MRs after QA signs off."
        if scenario == "off" || optedIn {
            harness.settings.setActionPreference(optedIn ? .on : .off, for: .approval, target: target)
        }
        if !["unready", "onUnready"].contains(scenario) { try harness.recordVerdict("no_objections", head: head) }

        try await harness.poll()
        if ["deny", "uncertain", "onDenied", "onUncertain"].contains(scenario) { try await harness.poll() }
        if scenario == "switchOn" {
            #expect(harness.log("approve.log").isEmpty)
            harness.settings.setActionPreference(.on, for: .approval, target: target)
            harness.settings.save()
            await harness.monitor.resumeAutomaticAction(.approval, for: target)
        }

        let expectedScopes: [AutomaticActionPromptVerifier.EvaluationScope] = switch scenario {
        case "blank", "off", "unready", "onUnready": []
        case "on", "onDenied", "onUncertain": [.readinessOnly]
        case "switchOn": [.qualificationAndReadiness, .readinessOnly]
        default: [.qualificationAndReadiness]
        }
        #expect(scopes == expectedScopes)
        #expect(harness.log("approve.log").contains("sha=\(head)") == ["allow", "on", "switchOn"].contains(scenario))
        let events = harness.settings.automationEvents.filter { $0.action == .approvalPrompt }
        #expect(events.count == (scenario == "blank" ? 1 : expectedScopes.count))
        #expect(events.allSatisfy { $0.origin == .automatic && $0.message?.isEmpty == false })
        if scenario == "deny" {
            await harness.monitor.approve(.init(projectID: 1, iid: 2))
            #expect(harness.log("approve.log").contains("sha=\(head)"))
            #expect(scopes == [.qualificationAndReadiness])
        }
    }

    @Test(arguments: [
        (MRAutomationPreference.default, "minor_code", false),
        (MRAutomationPreference.on, "minor_code", false),
        (MRAutomationPreference.on, "major", false),
        (MRAutomationPreference.off, "none", false)
    ])
    func explicitApprovalChoiceKeepsTheGlobalReadinessThreshold(_ scenario: (MRAutomationPreference, String, Bool)) async throws {
        let (preference, finding, approves) = scenario
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.autoApprovalThreshold = .noIssues
        try harness.write("discussions.json", othersThread)
        try harness.recordVerdict("classified_findings", head: head, findingLevels: ["40": finding])
        let target = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: 2)
        harness.settings.setActionPreference(.off, for: .approval, target: target)
        try await harness.poll()
        #expect(harness.log("approve.log").isEmpty)

        harness.settings.setActionPreference(preference, for: .approval, target: target)
        harness.settings.save()
        await harness.monitor.resumeAutomaticAction(.approval, for: target)

        #expect(harness.log("approve.log").contains("sha=\(head)") == approves)
    }

    @Test func explicitAutoApprovalWaitsForEveryDiscussion() async throws {
        #expect(!AutomationSettings().autoApproveEnabled && AutomationSettings().autoApprovalThreshold == .noMajorIssues)
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("discussions.json", othersThread)
        try harness.recordVerdict("no_objections", head: head)
        try await harness.poll()
        #expect(harness.log("approve.log").isEmpty)
        // Waiting on others is not something the user has to confirm.
        #expect(harness.monitor.currentItems.isEmpty)
        let item = try #require(harness.monitor.currentOpenItems.first)
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [],
            attentionPresentation: .init(evidence: item, humanActionRequired: false))
        func model(approval: Bool) -> MRCardPresentation {
            .init(row: row, reviewingContext: ReviewingContext(row: row, viewerUsername: "me"),
                  allowsRemoval: true, assistantReady: true, timelinePolicy: .init(enabled: true, approval: approval))
        }
        let active = model(approval: true)
        let focus = active.boardFocus()
        #expect(focus.summary?.title == "Open discussions block auto-approval")
        #expect(focus.summary?.kind == .blocker && focus.summary?.noteID == 40)
        #expect(focus.summary?.detail == "1 open thread")
        #expect(focus.summary?.detailIsQuote != true)
        #expect(focus.chain == nil && active.humanAction == nil)
        #expect(active.boardPrimary == .workflow)
        #expect(model(approval: false).boardFocus().summary == nil)

        // Another reviewer's thread gets resolved without our action.
        try harness.write("discussions.json", othersThread.replacingOccurrences(of: "\"resolved\":false", with: "\"resolved\":true"))
        try await harness.poll()
        #expect(harness.log("approve.log").contains("sha=\(head)"))
    }

    @Test(arguments: ["complete", "missingCounts", "responseLost", "rejected"])
    func automaticApprovalUpdatesTheBoardInTheSameRefresh(_ response: String) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        let before = #"{"approvals_required":2,"approvals_left":1,"approved_by":[{"user":{"id":7,"username":"reviewer"}}]}"#
        let after = #"{"approvals_required":2,"approvals_left":0,"approved_by":[{"user":{"id":7,"username":"reviewer"}},{"user":{"id":3,"username":"me"}}]}"#
        try harness.write("approvals.json", before)
        try harness.recordVerdict("no_objections", head: head)
        let original = try #require(harness.gitlab.handler)
        harness.gitlab.handler = { call in
            guard call.endpoint.hasSuffix("/approve") else { return try await original(call) }
            if response == "rejected" { return InMemoryGitLab.output(code: 1) }
            harness.gitlab.write("approvals.json", after)
            if response == "responseLost" { return InMemoryGitLab.output(code: 1) }
            if response == "missingCounts" { return InMemoryGitLab.output(#"{"approved_by":[{"user":{"id":3}}]}"#) }
            return InMemoryGitLab.output(after)
        }

        try await harness.poll()

        let snapshot = try #require(harness.monitor.presentationSnapshot)
        var input = MRBoardProjector.Input(account: .init(host: host, username: "me", revision: snapshot.revision))
        input.attention = snapshot
        input.trackedReviewedTargets = [.init(host: host, username: "me", projectID: 1, iid: 2)]
        let row = try #require(MRBoardProjector(input: input).board().reviewed.first)
        let progress = try #require(row.displayItem.approvalProgress)
        #expect(harness.gitlab.requests.filter { $0.method == "POST" }.map(\.endpoint) == ["/projects/1/merge_requests/2/approve"])
        #expect(progress.required == 2)
        #expect(progress.completed == (response == "rejected" ? 1 : 2))
        #expect(progress.isSatisfied == (response != "rejected"))
        #expect(progress.reviewHistory.activities[3] != nil)
        #expect(harness.monitor.personalApprovalAction(for: row) == (response == "rejected" ? .approve : .remove))
    }

    @Test(arguments: [
        ("noMajorIssues", "major", false), ("noMajorIssues", "minor_code", true),
        ("noCodeIssues", "minor_code", false), ("noCodeIssues", "non_code", true),
        ("noIssues", "non_code", false), ("noIssues", "none", true)
    ])
    func approvalThresholdAppliesToTheOtherReviewersFindings(_ threshold: String, _ level: String, _ approves: Bool) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.autoApprovalThreshold = try #require(AutoApprovalThreshold(rawValue: threshold))
        try harness.write("discussions.json", othersThread)
        try harness.recordVerdict("classified_findings", head: head, findingLevels: ["40": level])

        try await harness.poll()

        #expect(harness.log("approve.log").contains("sha=\(head)") == approves)
        let target = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: 2)
        let shouldShowNote = approves && level != "none"
        let approvalNotes = harness.settings.automationEvents.filter { $0.action == .approval }
        #expect(approvalNotes.count == (shouldShowNote ? 1 : 0))
        let ordinaryApprovals = harness.settings.automationEvents.filter { $0.action == .approve }
        #expect(ordinaryApprovals.count == (approves && !shouldShowNote ? 1 : 0))
        #expect(ordinaryApprovals.allSatisfy { $0.origin == .automatic && $0.state == .completed })
        let reopened = SettingsManager(defaults: harness.defaults)
        #expect(reopened.hasAutomaticApprovalWithOpenFindings(for: target, head: head) == shouldShowNote)
        #expect(!reopened.hasAutomaticApprovalWithOpenFindings(for: target, head: String(repeating: "b", count: 40)))
        if !approves {
            try harness.write("discussions.json", othersThread.replacingOccurrences(of: #""resolved":false"#, with: #""resolved":true"#))
            try await harness.poll()
            #expect(harness.log("approve.log").contains("sha=\(head)"))
            #expect(!harness.settings.hasAutomaticApprovalWithOpenFindings(for: target, head: head))
            #expect(harness.monitor.currentOpenItems.first?.approvalObservation.findingBlock == nil)
        }
    }

    @Test(arguments: ["own", "other", "mixed", "general"])
    func reviewCardExplainsOnlyTheCurrentFindingsAboveTheApprovalThreshold(_ scenario: String) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.autoApprovalThreshold = .noMajorIssues
        let threads = #"""
        [
            {"id":"mine","notes":[{"id":10,"author":{"id":3,"username":"me"},"system":false,"body":"**Wpływ:** 🟠 średni  \n**Ryzyko wystąpienia:** 🧩 edge case\n\n**Problem:**  \nPonowne wywołanie `submit()` może **powielić zamówienie**.\n\n**Propozycja zmiany:**  \nMożna dodać blokadę.","resolvable":true,"resolved":false}]},
            {"id":"also-mine","notes":[{"id":20,"author":{"id":3,"username":"me"},"system":false,"body":"Missing rollback","resolvable":true,"resolved":false}]},
            {"id":"other","notes":[{"id":30,"author":{"id":8,"username":"reviewer","name":"Reviewer"},"system":false,"body":"Concurrent requests can duplicate the refund.","resolvable":true,"resolved":false}]},
            {"id":"cosmetic","notes":[{"id":40,"author":{"id":8,"username":"reviewer","name":"Reviewer"},"system":false,"body":"Optional cleanup","resolvable":true,"resolved":false}]},
            {"id":"done","notes":[{"id":50,"author":{"id":8,"username":"reviewer"},"system":false,"body":"Resolved","resolvable":true,"resolved":true}]}
        ]
        """#
        try harness.write("discussions.json", threads)
        try harness.write("approvals.json", #"{"approvals_required":2,"approvals_left":2,"approved_by":[],"user_can_approve":true}"#)
        try harness.recordVerdict("classified_findings", head: head, findingLevels: [
            "10": ["own", "mixed"].contains(scenario) ? "major" : "none",
            "20": scenario == "mixed" ? "major" : "none",
            "30": ["other", "mixed"].contains(scenario) ? "major" : "minor_code",
            "40": "non_code", "50": "major"
        ], generalFindingLevel: scenario == "general" ? "major" : "none")
        try await harness.poll()
        var observed = try #require(harness.monitor.currentOpenItems.first)
        func projection() throws -> RemoteCard {
            let row = MergeRequestBoardSnapshot.Row(item: observed, latestJob: nil, intents: [])
            let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row, viewerUsername: "me"),
                allowsRemoval: true, assistantReady: true, timelinePolicy: .init(enabled: true, approval: true))
            let card = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(observed, account: "me@host"), model: model)
            return try JSONDecoder().decode(RemoteCard.self, from: JSONEncoder().encode(card))
        }
        let card = try projection()
        #expect(card.needsAttention == false)
        #expect(card.presentation?.steps == nil)
        #expect(harness.log("approve.log").isEmpty)
        let summary = try #require(card.presentation?.reviewSummary)
        #expect(summary.kind == .blocker)
        #expect((summary.detailIsQuote == true) == ["own", "other"].contains(scenario))
        #expect(card.boardStatus == nil && card.boardNextStep == nil)
        #expect(card.visibleNextStep != nil)
        switch scenario {
        case "own":
            #expect(summary.title == "Your finding blocks auto-approval")
            #expect(summary.detail == "Ponowne wywołanie `submit()` może **powielić zamówienie**.")
            #expect(summary.context?.contains("2 other open threads") == true)
            #expect(summary.noteID == 10)
        case "other":
            #expect(summary.title == "Reviewer’s finding blocks auto-approval")
            #expect(summary.detail == "Concurrent requests can duplicate the refund.")
            #expect(summary.context?.contains("1 other open thread") == true)
            #expect(summary.noteID == 30)
        case "mixed":
            #expect(summary.title == "3 issues block auto-approval")
            #expect(summary.detail == "2 from you · 1 from Reviewer")
            #expect(summary.noteID == nil)
        default:
            #expect(summary.title == "Review findings block auto-approval")
            #expect(summary.detail == nil && summary.noteID == nil)
        }
        observed.observedActiveDiscussionFingerprint = "another-snapshot"
        let changed = try projection()
        #expect(changed.presentation?.reviewSummary == nil)
    }

    @Test(arguments: ["current", "disabled", "edited"])
    func approvalCardIdentifiesTheOtherReviewersThreadAfterYouReply(_ scenario: String) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        let thread = #"[{"notes":[{"id":40,"author":{"id":8,"username":"reviewer","name":"Reviewer"},"system":false,"body":"Please check this","resolvable":true,"resolved":false},{"id":41,"author":{"id":3,"username":"me"},"system":false,"body":"This still needs a fix.","resolvable":true,"resolved":false}]}]"#
        try harness.write("discussions.json", thread)
        try harness.write("approvals.json", #"{"approvals_required":2,"approvals_left":1,"approved_by":[{"user":{"id":8,"username":"reviewer"}}],"user_can_approve":true}"#)
        try harness.recordVerdict("classified_findings", head: head, findingLevels: ["40": "major"])
        if scenario == "disabled" { harness.settings.automation.autoApproveEnabled = false }
        if scenario == "edited" {
            try harness.write("discussions.json", thread.replacingOccurrences(of: "Please check this", with: "New information"))
        }
        try await harness.poll()

        let observed = try #require(harness.monitor.currentOpenItems.first)
        let row = MergeRequestBoardSnapshot.Row(item: observed, latestJob: nil, intents: [])
        let card = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: true, assistantReady: true, timelinePolicy: .init(enabled: true, approval: scenario != "disabled"))
        #expect(card.showsManualApprovalShortcut == (scenario == "current"))
        if scenario == "current" {
            let summary = try #require(card.boardFocus().summary)
            #expect(summary.title == "Reviewer’s finding blocks auto-approval")
            #expect(summary.noteID == 40)
            #expect(summary.context == "No reply to your comment yet")
        } else {
            #expect(card.boardFocus().summary?.kind != .blocker)
        }
        switch scenario {
        case "current": #expect(card.cardNextStep == "Auto-approval blocked by Reviewer’s finding.")
        case "disabled": #expect(card.cardNextStep == "Watching for updates to open review discussions.")
        default: #expect(card.cardNextStep == "Discussion content changed")
        }
        let phone = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(observed, account: "me@host"), model: card)
        #expect(phone.visibleNextStep == card.cardNextStep)
        #expect(phone.boardNextStep == (scenario == "disabled" ? card.cardNextStep : nil))
        if scenario != "edited" { #expect(phone.primaryCTA?.destination == .discussions) }
        #expect(harness.monitor.personalApprovalAction(for: row) == .approve)
        #expect(harness.log("approve.log").isEmpty)
        if scenario == "current" {
            let request = try #require(row.displayRequest)
            let result = await harness.monitor.changePersonalApproval(.approve, for: request, accountRevision: harness.glab.accountRevision)
            #expect(result == .completed)
            #expect(harness.log("approve.log").contains("sha=\(head)"))
        }
    }

    @Test(arguments: ["failed", "alreadyApproved", "manual", "responseLost"])
    func openFindingsNoteRequiresConfirmedAutomaticApproval(_ scenario: String) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("discussions.json", othersThread)
        try harness.recordVerdict("classified_findings", head: head, findingLevels: ["40": "non_code"])
        switch scenario {
        case "failed": try harness.write("fail-approval-write", "yes")
        case "alreadyApproved":
            try harness.write("approvals.json", #"{"approved_by":[{"user":{"id":3,"username":"me"}}]}"#)
        case "manual": harness.settings.automation.autoApproveEnabled = false
        case "responseLost": try harness.write("approval-response-lost", "yes")
        default: break
        }

        try await harness.poll()
        if scenario == "manual" {
            await harness.monitor.approve(.init(projectID: 1, iid: 2))
        }
        try await harness.poll()

        #expect(harness.log("approve.log").split(separator: "\n").count == (scenario == "alreadyApproved" ? 0 : 1))
        #expect(harness.settings.automationEvents.filter { $0.action == .approval }.count == (scenario == "responseLost" ? 1 : 0))
        let ordinaryApprovals = harness.settings.automationEvents.filter { $0.action == .approve }
        #expect(ordinaryApprovals.count == (scenario == "manual" ? 1 : 0))
        #expect(ordinaryApprovals.allSatisfy { $0.origin == .manual && $0.state == .completed })
    }

    @Test func manualApprovalShowsTheMetThresholdAndTheOpenMinorFinding() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.autoApproveEnabled = false
        try harness.write("discussions.json", othersThread.replacingOccurrences(of: #""id":8"#,
            with: #""id":8,"username":"reviewer","name":"Ola""#))
        try harness.recordVerdict("classified_findings", head: head, findingLevels: ["40": "minor_code"])

        try await harness.poll()

        let item = try #require(harness.monitor.currentOpenItems.first)
        #expect(item.canApprove)
        #expect(item.metApprovalThreshold == .noMajorIssues)
        #expect(item.remainingApprovalFindings.map(\.noteID) == [40])
        #expect(item.remainingApprovalFindings.map(\.level) == [.minorCode])
        func summary(for value: MergeRequestAttentionMonitor.Item) -> RemoteReviewSummary? {
            let row = MergeRequestBoardSnapshot.Row(item: value, latestJob: nil, intents: [],
                attentionPresentation: .init(evidence: value, humanActionRequired: true))
            return MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
                allowsRemoval: true, assistantReady: true).boardFocus().summary
        }
        #expect(summary(for: item)?.title == "Ready for your approval")
        #expect(summary(for: item)?.context == "1 open thread from Ola · Non-blocking suggestion")
        var changed = item
        changed.observedActiveDiscussionFingerprint = "different"
        #expect(summary(for: changed) == nil)
        #expect(harness.log("approve.log").isEmpty)
    }

    @Test(arguments: ["edited", "metadata", "lateMajor", "stricterPolicy", "unsigned"])
    func approvalRechecksTheCurrentFindingsAndThreshold(_ change: String) async throws {
        var settings: SettingsManager?
        weak var monitor: MergeRequestAttentionMonitor?
        let harness = try makeHarness(assistantWorked: true, duringAutomationCheck: { gitlab in
            guard monitor?.confirmationStates[.init(projectID: 1, iid: 2)] == .approving else { return }
            if change == "stricterPolicy" { settings?.automation.autoApprovalThreshold = .noIssues }
            if change == "lateMajor" {
                gitlab.write("discussions.json", #"[{"notes":[{"id":41,"author":{"id":8},"system":false,"body":"Validation is broken."}]}]"#)
            }
        })
        defer { harness.cleanUp() }
        settings = harness.settings
        monitor = harness.monitor
        let editorial = #"[{"notes":[{"id":40,"author":{"id":3},"system":false,"body":"Clarify the MR title.","resolvable":true,"resolved":false}]}]"#
        try harness.write("discussions.json", editorial)
        try harness.recordVerdict("classified_findings", head: head, authenticated: change != "unsigned", findingLevels: ["40": "non_code"])
        if change == "edited" {
            try harness.write("discussions.json", editorial.replacingOccurrences(of: "Clarify the MR title.", with: "Fix the validation regression."))
        }
        if change == "metadata" {
            try harness.write("request.json", harness.log("request.json").replacingOccurrences(of: #""title":"Fix""#, with: #""title":"An edited title""#))
        }

        try await harness.poll()

        #expect(harness.log("approve.log").isEmpty)
    }

    @Test func unassessedDiscussionCannotAuthorizeAutomaticApproval() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("discussions.json", othersThread)
        try harness.recordVerdict("classified_findings", head: head, findingLevels: [:])

        try await harness.poll()

        #expect(harness.log("approve.log").isEmpty)
    }

    @Test func optingOutOneMergeRequestFallsBackToManualApproval() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.autoApproveOptOuts.insert(
            .init(host: host, username: "me", projectID: 1, iid: 2)
        )
        try harness.recordVerdict("no_objections", head: head)
        try await harness.poll()
        #expect(harness.log("approve.log").isEmpty)
        #expect(harness.monitor.currentItems.first?.canApprove == true)
    }

    @Test(arguments: [AutomationPackageDecision.undecided, .disabled])
    func missingConsentStopsAutomaticPublicationButKeepsExplicitFreshPublication(_ decision: AutomationPackageDecision) async throws {
        // given
        let harness = try makeHarness(assistantWorked: true, consent: decision)
        defer { harness.cleanUp() }
        harness.settings.automation.publicationMode = .all
        try harness.write("drafts.json", draftJSON)
        try harness.recordVerdict("objections", head: head)

        // when
        try await harness.poll()
        try await harness.poll()

        // then
        #expect(harness.log("selected.log").isEmpty && harness.log("publish.log").isEmpty)
        #expect(harness.monitor.currentItems.first?.drafts.count == 2)
        await harness.monitor.publishDrafts(of: .init(projectID: 1, iid: 2))
        #expect(harness.log("publish.log").isEmpty && !harness.log("selected.log").isEmpty)
    }

    @Test func persistenceHoldStopsAutomaticPublicationButKeepsExplicitFreshPublication() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publishDraftsWithoutConfirmation = true
        harness.settings.recordPersistenceFailure("assistantHandoffs")
        try harness.write("drafts.json", draftJSON)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        try await harness.poll()
        #expect(harness.log("selected.log").isEmpty && harness.log("publish.log").isEmpty)
        #expect(harness.monitor.currentItems.first?.drafts.count == 2)

        await harness.monitor.publishDrafts(of: .init(projectID: 1, iid: 2))
        #expect(harness.log("publish.log").isEmpty && !harness.log("selected.log").isEmpty)
    }

    @Test func unavailableCLIBlocksAutomaticPublicationButKeepsManualPublication() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publishDraftsWithoutConfirmation = true
        try harness.write("assistant-unavailable", "yes")
        try harness.write("drafts.json", draftJSON)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        try await harness.poll()
        #expect(harness.log("publish.log").isEmpty)
        #expect(harness.monitor.currentItems.first?.drafts.count == 2)

        await harness.monitor.publishDrafts(of: .init(projectID: 1, iid: 2))
        #expect(harness.log("publish.log").isEmpty)
        let writes = harness.gitlab.requests.filter { $0.method != "GET" && $0.endpoint.contains("/draft_notes") }
        #expect(writes.map(\.method) == ["PUT", "PUT"])
        #expect(writes.map(\.endpoint) == [
            "/projects/1/merge_requests/2/draft_notes/11/publish",
            "/projects/1/merge_requests/2/draft_notes/12/publish"
        ])
        #expect(harness.monitor.currentOpenItems.first?.drafts.isEmpty == true)
    }

    @Test func unavailableCLIBlocksAutomaticAIReplyPublication() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("assistant-unavailable", "yes")
        try harness.write("drafts.json", draftJSON)
        try harness.write("discussions.json", duoDiscussion)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        try await harness.poll()
        #expect(harness.log("selected.log").isEmpty)
        #expect(harness.monitor.currentItems.first?.draftCount == 2)
    }

    @Test func unavailableCLIBlocksAutomaticApprovalButKeepsManualApproval() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("assistant-unavailable", "yes")
        try harness.recordVerdict("no_objections", head: head)
        try await harness.poll()
        #expect(harness.log("approve.log").isEmpty)
        await harness.monitor.approve(.init(projectID: 1, iid: 2))
        #expect(!harness.log("approve.log").isEmpty)
    }

    @Test func automaticPublishingIsOffByDefaultAndWaitsForSettledDrafts() async throws {
        #expect(AutomationSettings().publishDraftsWithoutConfirmation == false)

        let manual = try makeHarness(assistantWorked: true)
        defer { manual.cleanUp() }
        try manual.write("drafts.json", draftJSON)
        try await manual.poll()
        try await manual.poll()
        #expect(manual.log("publish.log").isEmpty)

        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publishDraftsWithoutConfirmation = true
        try harness.write("drafts.json", draftJSON)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        #expect(harness.log("publish.log").isEmpty)
        try harness.write("drafts.json", draftJSON.replacingOccurrences(of: "looks fixed", with: "looks fixed now"))
        try await harness.poll()
        #expect(harness.log("publish.log").isEmpty)
        try await harness.poll()
        #expect(harness.log("publish.log").isEmpty)
        #expect(harness.log("selected.log").split(separator: "\n").count == 2)
    }
    private let duoDiscussion = #"[{"id":"abc","notes":[{"id":40,"body":"AI finding","author":{"id":8,"username":"GitLabDuo"},"system":false,"resolvable":true,"resolved":false}]}]"#

    @Test(arguments: ["verified", "locallyDeclared", "displayCacheOnly", "disabled", "unknown", "human", "mixed"])
    func verifiedOrDeclaredBotRepliesQualifyInAIReplyMode(_ evidence: String) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publicationMode = .aiReplies
        var stored = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(harness.settings.automation)) as? [String: Any])
        var restrictions = try #require(stored["publicationRestrictions"] as? [String: Any])
        restrictions["allowBotReplies"] = evidence != "disabled"
        stored["publicationRestrictions"] = restrictions
        harness.settings.automation = try JSONDecoder().decode(AutomationSettings.self, from: JSONSerialization.data(withJSONObject: stored))
        try harness.write("drafts.json", draftJSON)
        var discussion = duoDiscussion.replacingOccurrences(of: "GitLabDuo", with: "botnet")
            .replacingOccurrences(of: "AI finding", with: "Automated check")
        if evidence == "mixed" {
            discussion = discussion.replacingOccurrences(of: "}]}]", with:
                #"},{"id":41,"body":"Additional question","author":{"id":9,"username":"reviewer"},"system":false}]}]"#)
        }
        try harness.write("discussions.json", discussion)
        let account = evidence == "unknown"
            ? #"{"id":8,"username":"botnet"}"#
            : #"{"id":8,"username":"botnet","bot":\#(evidence == "human" || evidence == "locallyDeclared" || evidence == "displayCacheOnly" ? "false" : "true")}"#
        try harness.write("duo.json", account)
        if evidence == "locallyDeclared" {
            let marked = harness.settings.markAutomationAuthor(.init(host: host, entityID: 8, label: "@botnet"),
                host: host, user: .init(id: 3, username: "me"))
            #expect(marked)
        } else if evidence == "displayCacheOnly" {
            harness.glab.updateLocalAutomationAuthors([8], host: host, username: "me")
        }
        let qualifies = ["verified", "locallyDeclared", "disabled"].contains(evidence)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        let preview = try #require(harness.monitor.currentItems.first)
        #expect(preview.automaticDraftIDs == (qualifies ? [12] : []))
        try await harness.poll()
        #expect(harness.log("selected.log").contains("/draft_notes/12/publish") == qualifies)
        #expect(harness.log("publish.log").isEmpty)
        #expect(!harness.log("selected.log").contains("/draft_notes/11/publish"))
    }

    @Test(arguments: ["server", "local"])
    func botIdentityIsRecheckedAfterThePublicationPreview(_ source: String) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publicationMode = .aiReplies
        var stored = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(harness.settings.automation)) as? [String: Any])
        var restrictions = try #require(stored["publicationRestrictions"] as? [String: Any])
        restrictions["allowBotReplies"] = true
        stored["publicationRestrictions"] = restrictions
        harness.settings.automation = try JSONDecoder().decode(AutomationSettings.self, from: JSONSerialization.data(withJSONObject: stored))
        try harness.write("drafts.json", draftJSON)
        try harness.write("discussions.json", duoDiscussion.replacingOccurrences(of: "GitLabDuo", with: "botnet")
            .replacingOccurrences(of: "AI finding", with: "Automated check"))
        try harness.write("duo.json", #"{"id":8,"username":"botnet","bot":\#(source == "server" ? "true" : "false")}"#)
        if source == "local" {
            let marked = harness.settings.markAutomationAuthor(.init(host: host, entityID: 8, label: "@botnet"),
                host: host, user: .init(id: 3, username: "me"))
            #expect(marked)
        }
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        #expect(harness.monitor.currentItems.first?.automaticDraftIDs == [12])
        try harness.write("duo.json", #"{"id":8,"username":"botnet","bot":false}"#)
        if source == "local" {
            let declaration = try #require(harness.settings.reviewParticipationPreferences.localAutomationAuthors.first)
            let removed = harness.settings.unmarkAutomationAuthor(declaration.id, host: host, username: "me")
            #expect(removed)
        }
        try await harness.poll()
        #expect(harness.log("selected.log").isEmpty)
        #expect(harness.monitor.currentItems.first?.draftCount == 2)
    }

    @Test func duoRepliesPublishSelectivelyWithoutSendingOtherDrafts() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try harness.write("discussions.json", duoDiscussion)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        #expect(harness.log("selected.log").isEmpty)
        try await harness.poll()
        #expect(harness.log("selected.log").contains("/draft_notes/12/publish"))
        #expect(harness.log("selected.log").contains("--method PUT"))
        #expect(harness.log("publish.log").isEmpty)
        #expect(harness.monitor.currentItems.first?.drafts.map(\.id) == [11])
        #expect(harness.monitor.currentOpenItems.first?.draftCount == 1)
        try await harness.poll()
        #expect(harness.log("selected.log").split(separator: "\n").count == 1)
    }

    @Test func humanAICommentRequiresCurrentContentBoundAssessment() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        let human = duoDiscussion.replacingOccurrences(of: "GitLabDuo", with: "alice")
        try harness.write("discussions.json", human)
        try harness.write("duo.json", #"{"id":8,"username":"alice","bot":false}"#)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        try await harness.poll()
        #expect(harness.log("selected.log").isEmpty)
        try harness.assess(noteID: 40, body: "old text")
        try await harness.poll()
        try await harness.poll()
        #expect(harness.log("selected.log").isEmpty)
        try harness.assess(noteID: 40, body: "AI finding")
        try await harness.poll()
        #expect(harness.log("selected.log").contains("/draft_notes/12/publish"))
    }

    @Test func aNewPrivateReplyCountsTowardTheAuthorshipUndoWindowBeforeTheNextPoll() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publicationMode = .aiReplies
        let discussionJSON = duoDiscussion.replacingOccurrences(of: "GitLabDuo", with: "reviewer")
        try harness.write("discussions.json", discussionJSON)
        try harness.write("duo.json", #"{"id":8,"username":"reviewer","bot":false}"#)
        try harness.write("drafts.json", "[]")
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        let id = MergeRequestAttentionMonitor.Item.ID(projectID: 1, iid: 2)
        #expect(harness.monitor.currentOpenItems.first(where: { $0.id == id })?.drafts.isEmpty == true)
        let discussions = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: Data(discussionJSON.utf8))

        try harness.write("drafts.json", draftJSON)

        let count = try await harness.monitor.automaticPublicationGain(for: id, discussions: discussions, becomingAI: [40])
        #expect(count == 1)
        #expect(harness.log("selected.log").isEmpty)
    }

    @Test(arguments: [MRAutomationPreference.on, .off], [AutomationPublicationMode.aiReplies, .manual, .all])
    func threadPreferenceChangesWhichRepliesTheLivePolicyPublishes(_ preference: MRAutomationPreference,
                                                                   _ mode: AutomationPublicationMode) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publicationMode = mode
        let isEnabled = preference == .on
        let discussion = isEnabled ? duoDiscussion.replacingOccurrences(of: "GitLabDuo", with: "reviewer") : duoDiscussion
        try harness.write("drafts.json", draftJSON)
        try harness.write("discussions.json", discussion)
        if isEnabled { try harness.write("duo.json", #"{"id":8,"username":"reviewer","bot":false}"#) }
        try harness.recordVerdict("objections", head: head)
        let target = MRAutomationScope.Target.mergeRequest(host: host, username: "me", projectID: 1, iid: 2)
        try #require(harness.settings.bindAuthenticatedAccount(.init(host: host, username: "me", userID: 3)))
        if mode != .aiReplies {
            harness.settings.setActionPreference(isEnabled ? .off : .on, for: .commentPublication, target: target)
        }
        try #require(harness.settings.setThreadPublication(preference, discussionID: "abc", for: target))

        try await harness.poll()
        try await harness.poll()

        #expect(harness.log("selected.log").contains("/draft_notes/12/publish") == isEnabled)
        if mode == .aiReplies || isEnabled {
            #expect(!harness.log("selected.log").contains("/draft_notes/11/publish"))
        }
    }

    @Test(arguments: ["undecided", "legacyConfirmations", "allowed", "alwaysAsk"])
    func sealedStyleEvidenceOnlyPublishesForAllowedAuthors(_ scenario: String) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try harness.write("discussions.json", duoDiscussion.replacingOccurrences(of: "GitLabDuo", with: "reviewer"))
        try harness.write("duo.json", #"{"id":8,"username":"reviewer","bot":false}"#)
        try harness.recordVerdict("objections", head: head)
        // Labels counted by the former threshold never promote an author on their own.
        if scenario == "legacyConfirmations" { harness.confirmAIComments(3) }
        if scenario == "allowed" { harness.allowAuthor() }
        if scenario == "alwaysAsk" { harness.allowAuthor(choice: .alwaysAsk) }
        try harness.assess(noteID: 40, body: "AI finding", trustAuthor: false)

        let allowed = scenario == "allowed"
        let asks = scenario == "undecided" || scenario == "legacyConfirmations"
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        #expect(item.automaticDraftIDs == (allowed ? [12] : []))
        #expect(item.aiReplyDecisions[12]?.map(\.id) == (asks ? [40] : nil))
        #expect(item.needsAttention)
        try await harness.poll()
        #expect(harness.log("selected.log").contains("/draft_notes/12/publish") == allowed)
        let loggedTrust = harness.settings.automationEvents.contains { event in
            event.origin == .automatic && event.publicationBasedOnAuthorTrust == true
        }
        #expect(loggedTrust == allowed)
    }

    @Test(arguments: ["mention", "aiCheck", "neutral", "unanswered"])
    func personalMessagesWaitEvenForAllowedAuthors(_ scenario: String) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        let body = switch scenario {
        case "mention": "@me could you take a look before Friday?"
        case "aiCheck": "Pawle, czemu wybrałeś tutaj globalny cache?"
        default: "AI finding"
        }
        try harness.write("drafts.json", draftJSON)
        let encodedBody = String(decoding: try JSONEncoder().encode(body), as: UTF8.self)
        try harness.write("discussions.json", duoDiscussion.replacingOccurrences(of: "GitLabDuo", with: "reviewer")
            .replacingOccurrences(of: #""AI finding""#, with: encodedBody))
        try harness.write("duo.json", #"{"id":8,"username":"reviewer","bot":false}"#)
        try harness.recordVerdict("objections", head: head)
        // The mention holds the reply even when the AI check calls the comment impersonal.
        let reason = "Pyta o Twój powód wyboru globalnego cache."
        switch scenario {
        case "aiCheck": try harness.assess(noteID: 40, body: body, addressesUser: true, addressReason: reason)
        case "unanswered": try harness.assess(noteID: 40, body: body, addressesUser: nil)
        default: try harness.assess(noteID: 40, body: body)
        }

        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        let personal = scenario == "mention" || scenario == "aiCheck"
        #expect(item.personalReplySources[12]?.map(\.id) == (personal ? [40] : nil))
        #expect(item.personalReplySources[12]?.first?.reason == (scenario == "aiCheck" ? reason : nil))
        #expect(item.aiReplyDecisions[12] == nil)
        #expect(item.automaticDraftIDs.isEmpty == (scenario != "neutral"))
        try await harness.poll()
        // A check that has not answered whether the comment is personal never publishes.
        #expect(harness.log("selected.log").contains("/draft_notes/12/publish") == (scenario == "neutral"))
        if personal {
            let row = MergeRequestBoardSnapshot.Row(item: try #require(harness.monitor.currentOpenItems.first),
                latestJob: harness.settings.assistantHandoffs.last, intents: [])
            let action = try #require(MRHumanAction(row: row, assistantReady: true))
            #expect(action.explanation.contains(String(localized: .CommentReview.commentReviewPersonalMessage("reviewer"))))
        }
    }

    @Test func aReassignedUsernameCannotReuseThePriorAccountsAIDecision() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        let previous = GitLabAccountIdentity(host: host, username: "me", userID: 21)
        let current = GitLabAccountIdentity(host: host, username: "me", userID: 3)
        #expect(harness.settings.bindAuthenticatedAccount(previous))
        try AICommentOriginOverrideStore.save(.init(version: 1, host: host, username: previous.username,
            projectID: 1, iid: 2, noteID: 40, authorID: 8, bodySHA256: AICommentAssessmentStore.digest("AI finding"),
            classification: .ai, createdAt: .distantPast, activatesAt: .distantPast),
            in: harness.folder.appending(path: "ai-assessments"))
        #expect(harness.settings.bindAuthenticatedAccount(current))
        try harness.write("drafts.json", draftJSON)
        try harness.write("discussions.json", duoDiscussion.replacingOccurrences(of: "GitLabDuo", with: "reviewer"))
        try harness.write("duo.json", #"{"id":8,"username":"reviewer","bot":false}"#)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        try await harness.poll()
        #expect(!harness.log("selected.log").contains("/draft_notes/12/publish"))
    }

    @Test func theLivePublicationGateCanReuseASealedDetailsVerdictWithoutCallingTheAssessor() async throws {
        let harness = try makeHarness(assistantWorked: true, assessAIOrigin: { _, _, _, _, _, _, _ in
            Issue.record("The source already has a completed verdict")
            throw CancellationError()
        })
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try harness.write("discussions.json", duoDiscussion.replacingOccurrences(of: "GitLabDuo", with: "reviewer"))
        try harness.write("duo.json", #"{"id":8,"username":"reviewer","bot":false}"#)
        try harness.recordVerdict("objections", head: head)
        harness.allowAuthor()
        let note = GitLabMergeRequestDiscussion.Note(id: 40, author: .init(id: 8, username: "reviewer", name: nil),
            system: false, resolvable: true, resolved: false, resolvedBy: nil, body: "AI finding")
        let target = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: 2)
            .forAccount(.init(host: host, username: "me", userID: 3))
        let display = AICommentAssessmentStore.displayDirectory(for: harness.folder.appending(path: "ai-assessments"))
        try AICommentAssessmentStore.persist(.init(notes: [.init(noteID: 40, classification: .aiAssisted,
            confidence: .high, evidence: "Saved classification", addressesUser: false)]), target: target, notes: [note],
            assistant: .codex, model: "test", purpose: .display, in: display)

        try await harness.poll()
        try await harness.poll()
        #expect(harness.log("selected.log").contains("/draft_notes/12/publish"))
        #expect(!harness.log("selected.log").contains("/draft_notes/11/publish"))
    }

    @Test func renamingAnAccountPreservesItsHumanOverride() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        let previous = GitLabAccountIdentity(host: host, username: "old-name", userID: 3)
        let current = GitLabAccountIdentity(host: host, username: "me", userID: 3)
        #expect(harness.settings.bindAuthenticatedAccount(previous))
        try AICommentOriginOverrideStore.save(.init(version: 1, host: host, username: previous.username,
            projectID: 1, iid: 2, noteID: 40, authorID: 8, bodySHA256: AICommentAssessmentStore.digest("AI finding"),
            classification: .human, createdAt: .distantPast, activatesAt: .distantPast),
            in: harness.folder.appending(path: "ai-assessments"))
        #expect(harness.settings.bindAuthenticatedAccount(current))
        harness.settings.automation.publicationRestrictions.allowBotReplies = false
        try harness.write("drafts.json", draftJSON)
        try harness.write("discussions.json", duoDiscussion)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        try await harness.poll()
        #expect(!harness.log("selected.log").contains("/draft_notes/12/publish"))
    }

    @Test(arguments: [false, true], [false, true])
    func styleEvidenceFollowsAnUnambiguousRenameOnly(_ renamed: Bool, _ legacy: Bool) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        let previous = GitLabAccountIdentity(host: host, username: renamed ? "old-name" : "me", userID: renamed ? 3 : 21)
        #expect(harness.settings.bindAuthenticatedAccount(previous))
        harness.allowAuthor(account: .init(id: renamed ? 3 : 21, username: previous.username))
        try harness.assess(noteID: 40, body: "AI finding", trustAuthor: false,
            username: previous.username, ownerID: legacy ? nil : previous.userID)
        #expect(harness.settings.bindAuthenticatedAccount(.init(host: host, username: "me", userID: 3)))
        harness.allowAuthor()
        try harness.write("drafts.json", draftJSON)
        try harness.write("discussions.json", duoDiscussion.replacingOccurrences(of: "GitLabDuo", with: "reviewer"))
        try harness.write("duo.json", #"{"id":8,"username":"reviewer","bot":false}"#)
        try harness.recordVerdict("objections", head: head)

        try await harness.poll()
        try await harness.poll()

        #expect(harness.log("selected.log").contains("/draft_notes/12/publish") == renamed)
    }

    @Test(arguments: ["allow", "always ask", "changed draft", "missing proof"])
    func authorDecisionsOnlyPublishTheCheckedDraft(_ scenario: String) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try harness.write("discussions.json", duoDiscussion.replacingOccurrences(of: "GitLabDuo", with: "reviewer"))
        try harness.write("duo.json", #"{"id":8,"username":"reviewer","bot":false}"#)
        try harness.recordVerdict("objections", head: head)
        try harness.assess(noteID: 40, body: "AI finding", trustAuthor: false)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        let source = try #require(item.aiReplyDecisions[12]?.first)
        let draft = try #require(item.drafts.first(where: { $0.id == 12 }))
        if scenario == "changed draft" {
            try harness.write("drafts.json", draftJSON.replacingOccurrences(of: "Thanks, looks fixed.", with: "/merge"))
        } else if scenario == "missing proof" {
            try FileManager.default.removeItem(at: harness.folder.appending(path: "verdicts/\(host)/1-2.json"))
        }
        let result = await harness.monitor.decideAIReply(scenario == "always ask" ? .alwaysAsk : .publishAndAllow,
            source: source, draft: draft, displayed: item)
        let expected: MergeRequestAttentionMonitor.AIReplyDecisionResult = switch scenario {
        case "changed draft": .changed
        case "missing proof": .draftStillPrivate
        default: .completed
        }
        #expect(result == expected)
        try await harness.poll()
        let record = harness.settings.reviewParticipationPreferences.aiReplyTrust(host: host, accountID: 3, authorID: 8)
        let key = AICommentOriginOverrideStore.Key(host: host, projectID: 1, iid: 2, noteID: 40)
        // The answer is about replies to the author; it never labels the comment's origin.
        #expect(AICommentOriginOverrideStore.stored(key, in: harness.folder.appending(path: "ai-assessments")) == nil)
        #expect(record?.confirmedAINotes.isEmpty != false && record?.humanNotes.isEmpty != false)
        let manualPublication = harness.settings.automationEvents.contains { event in
            event.action == .publication && event.origin == .manual
        }
        switch scenario {
        case "allow":
            #expect(record?.choice == .replyAutomatically)
            #expect(harness.log("selected.log").contains("/draft_notes/12/publish"))
            #expect(manualPublication)
        case "always ask":
            #expect(record?.choice == .alwaysAsk)
            let current = try #require(harness.monitor.currentItems.first)
            #expect(current.needsAttention)
            #expect(current.aiReplyDecisions[12] == nil)
            #expect(harness.log("selected.log").isEmpty)
        case "missing proof":
            #expect(record?.choice == .replyAutomatically)
            #expect(harness.log("selected.log").isEmpty)
        default:
            #expect(record == nil)
            #expect(harness.log("selected.log").isEmpty)
        }
        #expect(!harness.log("selected.log").contains("/draft_notes/11/publish"))
        #expect(harness.log("publish.log").isEmpty)
    }

    @Test(arguments: [true, false])
    func manuallyPublishingAReplyLeavesTheAuthorUndecided(_ assessedAI: Bool) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try harness.write("discussions.json", duoDiscussion.replacingOccurrences(of: "GitLabDuo", with: "reviewer"))
        try harness.write("duo.json", #"{"id":8,"username":"reviewer","bot":false}"#)
        try harness.recordVerdict("objections", head: head)
        if assessedAI { try harness.assess(noteID: 40, body: "AI finding", trustAuthor: false) }
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        let draft = try #require(item.drafts.first(where: { $0.id == 12 }))
        await harness.monitor.publishDrafts([draft],
            for: .init(host: host, username: "me", projectID: 1, iid: 2, url: item.url))
        #expect(harness.log("selected.log").contains("/draft_notes/12/publish"))
        #expect(harness.settings.reviewParticipationPreferences.aiReplyTrust(host: host, accountID: 3, authorID: 8) == nil)
    }

    @Test(arguments: ["footer", "footer personal", "override", "old assessment"])
    func definiteCommentSignalsDoNotDependOnAuthorHistory(_ scenario: String) async throws {
        // A generation footer settles origin; the AI check still answers whether the comment is personal.
        let harness = try makeHarness(assistantWorked: true, assessAIOrigin: { _, notes, _, _, _, _, _ in
            .init(notes: notes.compactMap { note in note.id.map {
                .init(noteID: $0, classification: .uncertain, confidence: .uncertain, evidence: "Footer fixture.",
                    addressesUser: scenario == "footer personal", addressReason: scenario == "footer personal" ? "Asks you to call." : nil)
            } })
        })
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        let body = scenario.hasPrefix("footer") ? "AI finding\n\nGenerated by SoftNet AI Test Review powered by Claude" : "AI finding"
        let base = duoDiscussion.replacingOccurrences(of: "GitLabDuo", with: "reviewer")
        let encodedBody = String(decoding: try JSONEncoder().encode(body), as: UTF8.self)
        try harness.write("discussions.json", base.replacingOccurrences(of: #""AI finding""#, with: encodedBody))
        try harness.write("duo.json", #"{"id":8,"username":"reviewer","bot":false}"#)
        try harness.recordVerdict("objections", head: head)
        if scenario == "override" {
            try AICommentOriginOverrideStore.save(.init(version: 1, host: host, username: "me",
                projectID: 1, iid: 2, noteID: 40, authorID: 8, bodySHA256: AICommentAssessmentStore.digest(body),
                classification: .ai, createdAt: .distantPast, activatesAt: .distantPast),
                in: harness.folder.appending(path: "ai-assessments"))
        } else if scenario == "old assessment" {
            try harness.assess(noteID: 40, body: body, criteriaVersion: AICommentOriginAssessor.criteriaVersion - 1)
        }
        try await harness.poll()
        try await harness.poll()
        let publishes = scenario == "footer" || scenario == "override"
        #expect(harness.log("selected.log").contains("/draft_notes/12/publish") == publishes)
        #expect(!harness.settings.automationEvents.contains(where: { $0.publicationBasedOnAuthorTrust == true }))
        if scenario == "footer personal" {
            let item = try #require(harness.monitor.currentItems.first)
            #expect(item.personalReplySources[12]?.first?.reason == "Asks you to call.")
        }
    }

    @Test func aiPublicationRespectsScopeOptOutAndVerifiedDuoIdentity() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try harness.write("discussions.json", duoDiscussion)
        harness.settings.automation.publishAIRepliesWithoutConfirmation = false
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        try await harness.poll()
        #expect(harness.log("selected.log").isEmpty)
        harness.settings.automation.publishAIRepliesWithoutConfirmation = true
        harness.settings.automation.scope.mode = .selected
        try await harness.poll()
        #expect(harness.log("selected.log").isEmpty)
        harness.settings.automation.scope.mode = .all
        try harness.write("duo.json", #"{"id":8,"username":"GitLabDuo","bot":false}"#)
        try await harness.poll()
        #expect(harness.log("selected.log").isEmpty)
    }

    @Test func aiPublicationFailureKeepsDraftsAndReportsFailure() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try harness.write("discussions.json", duoDiscussion)
        try harness.write("fail-publish", "yes")
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        try await harness.poll()
        #expect(harness.monitor.currentItems.first?.draftCount == 2)
        #expect(harness.monitor.confirmationStates[.init(projectID: 1, iid: 2)] == .failed)
    }

    @Test func externalPublicationKeepsTheCompletionActionWithoutFullPolling() async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try await harness.poll()
        try harness.write("drafts.json", "[]")
        await harness.monitor.refreshPendingDrafts()
        #expect(harness.monitor.currentItems.first?.requiresCommentReview == true)
        #expect(harness.monitor.currentOpenItems.first?.draftCount == 0)
    }

    @Test func editingReplyDuringEligibilityCheckPreventsPublication() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try harness.write("discussions.json", duoDiscussion)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        try harness.write("change-during-discussions", "yes")
        try await harness.poll()
        #expect(harness.log("selected.log").isEmpty)
        #expect(harness.monitor.currentItems.first?.draftCount == 2)
    }

    @Test func unmanagedAIRepliesStayPrivate() async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try harness.write("discussions.json", duoDiscussion)
        // Raw helper evidence does not create an app-owned review run for this unmanaged MR.
        try harness.recordVerdict("objections", head: head, authenticated: false)
        try await harness.poll()
        try await harness.poll()
        #expect(harness.log("selected.log").isEmpty)
        #expect(harness.monitor.currentItems.first?.draftCount == 2)
    }

    @Test func allCommentPublishingTakesPrecedenceOverAIOnly() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publishDraftsWithoutConfirmation = true
        try harness.write("drafts.json", draftJSON)
        try harness.write("discussions.json", duoDiscussion)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        try await harness.poll()
        #expect(harness.log("publish.log").isEmpty)
        #expect(harness.log("selected.log").contains("/draft_notes/11/publish"))
        #expect(harness.log("selected.log").contains("/draft_notes/12/publish"))
        #expect(harness.monitor.currentOpenItems.first?.draftCount == 0)
    }

    @Test func automaticPublishingRejectsGitLabQuickActions() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON.replacingOccurrences(of: "Thanks, looks fixed.", with: "/submit_review approve"))
        try harness.write("discussions.json", duoDiscussion)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        try await harness.poll()
        #expect(harness.log("selected.log").isEmpty)
        harness.settings.automation.publishDraftsWithoutConfirmation = true
        try await harness.poll()
        #expect(harness.log("publish.log").isEmpty)
    }

    @Test func publicationRepositoryRestrictionKeepsDraftsPrivateAndNeedingHumanAction() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publicationMode = .filtered
        harness.settings.automation.publicationRestrictions.repositories = [
            .init(host: host, entityID: 99, label: "other/project")
        ]
        try harness.write("drafts.json", draftJSON)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        try await harness.poll()
        #expect(harness.log("selected.log").isEmpty)
        let item = try #require(harness.monitor.currentItems.first)
        #expect(item.draftCount == 2)
        let target = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: 2)
        #expect(item.draftIDsHandledAutomatically(automation: harness.settings.automation,
            target: target, assistantPreparing: true).isEmpty)
    }

    @Test(arguments: [AutomationPublicationMode.filtered, .aiReplies])
    func automaticPublicationCannotExpandBeyondCheckedPreviewWhenLiveAIProofImproves(mode: AutomationPublicationMode) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publicationMode = mode
        harness.settings.automation.publicationRestrictions.requireAI = true
        try harness.write("drafts.json", #"[{"id":12,"author_id":3,"note":"First reply","discussion_id":"abc"},{"id":14,"author_id":3,"note":"Second reply","discussion_id":"later"}]"#)
        try harness.write("discussions.json", #"[{"id":"abc","notes":[{"id":40,"body":"AI finding","author":{"id":8,"username":"GitLabDuo"},"system":false}]},{"id":"later","notes":[{"id":41,"body":"Later AI finding","author":{"id":9,"username":"alice"},"system":false}]}]"#)
        try harness.recordVerdict("objections", head: head)
        harness.allowAuthor(9)
        let bodyDigest = AICommentAssessmentStore.digest("Later AI finding")
        let expectedPath = harness.folder.appending(path: "ai-assessments/\(host)/1-2-41.json")
        try FileManager.default.createDirectory(at: expectedPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        let uncertain = AICommentAssessment(version: 2, host: host, projectID: 1, iid: 2, noteID: 41,
            bodySHA256: bodyDigest, confidence: "uncertain", evidence: "Insufficient evidence", classification: "uncertain",
            provider: "codex", model: "test", criteriaVersion: AICommentOriginAssessor.criteriaVersion, username: "me",
            authorID: 9, purpose: .publication)
        try SealedAssessmentFile.write(uncertain, to: expectedPath)
        try await harness.poll()
        let preview = try #require(harness.monitor.currentItems.first)
        #expect(preview.automaticDraftIDs == [12])
        let lateProof = AICommentAssessment(version: 2, host: host, projectID: 1, iid: 2, noteID: 41,
            bodySHA256: bodyDigest, confidence: "very_high", evidence: "Style assessment",
            provider: "codex", model: "test", criteriaVersion: AICommentOriginAssessor.criteriaVersion, username: "me",
            authorID: 9, purpose: .publication)
        try SealedAssessmentFile.write(lateProof, to: expectedPath)

        await harness.monitor.publishCheckedDrafts(of: preview.id, checkedDraftIDs: preview.automaticDraftIDs)

        #expect(harness.log("selected.log").contains("/draft_notes/12/publish"))
        #expect(!harness.log("selected.log").contains("/draft_notes/14/publish"))
        #expect(harness.monitor.currentItems.first?.drafts.map(\.id) == [14])
    }

    @Test(arguments: ["repository", "mrAuthor"])
    func excludedOwnDraftsDoNotRequireAutomaticRemoteVerification(condition: String) async throws {
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publicationMode = .filtered
        harness.settings.automation.allowFollowUpPush = false
        let excluded = PublicationIdentity(host: host, entityID: 99, label: "Excluded")
        if condition == "repository" { harness.settings.automation.publicationRestrictions.repositories = [excluded] }
        else { harness.settings.automation.publicationRestrictions.mergeRequestAuthors = [excluded] }
        try harness.write("drafts.json", #"[{"id":12,"author_id":3,"note":"Verified fix","discussion_id":"abc"}]"#)
        try harness.write("discussions.json", duoDiscussion)
        try harness.verifyFollowUpDrafts()
        try harness.assessFollowUpClaims()

        try await harness.poll()

        let item = try #require(harness.monitor.currentItems.first)
        #expect(!item.awaitingRemoteVerification && !item.requiresDiscussionRecheck)
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [])
        #expect(MRHumanAction(row: row, assistantReady: true)?.kind == .publication)
        #expect(harness.log("selected.log").isEmpty && item.draftCount == 1)
    }

    @Test func addingAnExcludingFilterClearsStaleAutomaticVerificationWarningDuringDraftRefresh() async throws {
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publicationMode = .filtered
        harness.settings.automation.publicationRestrictions.repositories = [.init(host: host, entityID: 1, label: "g/p")]
        harness.settings.automation.allowFollowUpPush = false
        try harness.write("drafts.json", #"[{"id":12,"author_id":3,"note":"Verified fix","discussion_id":"abc"}]"#)
        try harness.write("discussions.json", duoDiscussion)
        try harness.verifyFollowUpDrafts()
        try harness.assessFollowUpClaims()
        try await harness.poll()
        #expect(harness.monitor.currentItems.first?.awaitingRemoteVerification == true)
        harness.settings.automation.publicationRestrictions.repositories = [.init(host: host, entityID: 99, label: "other/repo")]

        await harness.monitor.refreshPendingDrafts()

        #expect(harness.monitor.currentItems.first?.awaitingRemoteVerification == false)
        #expect(harness.monitor.currentItems.first?.requiresDiscussionRecheck == false)
    }

    @Test func authorDraftEditedToQuickActionDuringFinalAIIdentityLookupStaysPrivate() async throws {
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publicationMode = .filtered
        harness.settings.automation.publicationRestrictions.requireAI = true
        try harness.write("drafts.json", #"[{"id":12,"author_id":3,"note":"Verified fix","discussion_id":"abc"}]"#)
        try harness.write("discussions.json", duoDiscussion)
        try harness.verifyFollowUpDrafts()
        try harness.assessFollowUpClaims()
        try await harness.poll()
        try harness.write("edit-after-proof-draft-read", "yes")

        try await harness.poll()

        #expect(harness.gitlab.has("edited-after-proof-draft-read"))
        #expect(harness.log("selected.log").isEmpty)
        #expect(harness.monitor.currentOpenItems.first?.draftCount == 1)
    }

    @Test func sourceAndAIRestrictionsSelectMatchingReplyIDsOnly() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publicationMode = .filtered
        harness.settings.automation.publicationRestrictions = .init(
            repositories: [.init(host: host, entityID: 1, label: "g/p")],
            mergeRequestAuthors: [.init(host: host, entityID: 9, label: "@alice")],
            sourceCommentAuthors: [.init(host: host, entityID: 8, label: "@GitLabDuo")], requireAI: true)
        try harness.write("drafts.json", draftJSON)
        try harness.write("discussions.json", duoDiscussion)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        let target = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: 2)
        #expect(item.draftIDsHandledAutomatically(automation: harness.settings.automation,
            target: target, assistantPreparing: true) == [12])
        try await harness.poll()
        #expect(harness.log("selected.log").contains("/draft_notes/12/publish"))
        #expect(!harness.log("selected.log").contains("/draft_notes/11/publish"))
        #expect(harness.monitor.currentItems.first?.drafts.map(\.id) == [11])
    }

    @Test func editingPublicationRestrictionsImmediatelyInvalidatesAutomaticDraftPreview() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publicationMode = .all
        try harness.write("drafts.json", draftJSON)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        let target = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: 2)
        #expect(!item.draftIDsHandledAutomatically(automation: harness.settings.automation,
            target: target, assistantPreparing: true).isEmpty)
        harness.settings.automation.publicationRestrictions.requireAI = true
        #expect(item.draftIDsHandledAutomatically(automation: harness.settings.automation,
            target: target, assistantPreparing: true).isEmpty)
    }

    @Test func finalPublicationUsesLiveMRAuthorRatherThanListSnapshot() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publicationMode = .filtered
        harness.settings.automation.publicationRestrictions.mergeRequestAuthors = [
            .init(host: host, entityID: 9, label: "@alice")
        ]
        try harness.write("drafts.json", draftJSON)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        let live = harness.log("request.json").replacingOccurrences(of: "\"id\":9,\"username\":\"alice\"", with: "\"id\":7,\"username\":\"someone-else\"")
        try harness.write("request.json", live)
        try await harness.poll()
        #expect(harness.log("selected.log").isEmpty)
        #expect(harness.monitor.currentItems.first?.draftCount == 2)
    }

    @Test func aVerifierCompletionCannotRequestReviewAfterItsAuthoredRowWasRemoved() async throws {
        // given
        let gate = InMemoryGitLab()
        let harness = try makeHarness(assistantWorked: true, authored: true, reReviewGate: {
            gate.write("verifier-entered")
            try await gate.waitFor("release-verifier")
        })
        defer {
            gate.close()
            harness.monitor.automationConfigurationChanged()
            harness.cleanUp()
        }
        try prepareAuthoredFeedback(harness)
        harness.settings.automation.authorFeedback.isEnabled = false
        harness.settings.automation.workflowRules[.newDiscussion].mode = .off
        try harness.write("drafts.json", "[]")
        try harness.write("discussions.json", harness.log("published-discussions.json"))
        try harness.write("reviewers.json", #"[{"user":{"id":8},"state":"unapproved"}]"#)
        harness.monitor.refresh(host: host, username: "me", todos: [])
        try await gate.waitFor("verifier-entered")
        let initialDeadline = ContinuousClock.now + .seconds(5)
        while harness.monitor.isLoading, ContinuousClock.now < initialDeadline { await Task.yield() }
        try #require(!harness.monitor.isLoading && harness.monitor.isVerifyingReReview)
        try #require(harness.monitor.currentOpenItems.first?.isAuthored == true)

        // when
        harness.settings.ignoredMergeRequests.insert(.init(host: host, username: "me", projectID: 1, iid: 2))
        try harness.write("authored.json", "[]")
        harness.monitor.onRefreshed = { gate.write("row-removal-observed") }
        harness.monitor.refresh(host: host, username: "me", todos: [])
        try await gate.waitFor("row-removal-observed")
        try #require(harness.monitor.currentOpenItems.isEmpty)
        gate.write("release-verifier")
        let completionDeadline = ContinuousClock.now + .seconds(5)
        while harness.monitor.isVerifyingReReview, ContinuousClock.now < completionDeadline { await Task.yield() }

        // then
        #expect(!harness.monitor.isVerifyingReReview)
        #expect(harness.log("re-review.log").isEmpty && harness.settings.reReviewReceipts.isEmpty)
        #expect(harness.monitor.currentOpenItems.isEmpty)
    }

    @Test(arguments: ["draft", "closed"])
    func runtimeRevocationStopsAPollOwnedReReviewAfterItsFinalReadySnapshot(_ state: String) async throws {
        var armFinalRead = false
        let harness = try makeHarness(assistantWorked: true, authored: true, duringAutomationCheck: { folder in
            if armFinalRead {
                armFinalRead = false
                folder.write("pause-selected-read")
            }
        })
        defer {
            try? harness.write("release-selected-read", "yes")
            harness.monitor.automationConfigurationChanged()
            harness.cleanUp()
        }
        try prepareAuthoredFeedback(harness)
        try await harness.poll()
        try harness.write("drafts.json", "[]")
        try harness.write("discussions.json", harness.log("published-discussions.json"))
        // Keep the completed assessment while an unavailable dependency prevents its first write.
        try harness.write("assistant-unavailable", "yes")
        try await harness.poll()
        try #require(!harness.monitor.isVerifyingReReview && harness.log("verification.log") == "verified\n")
        try #require(harness.log("re-review.log").isEmpty)
        await harness.monitor.finishCommentReview(try #require(harness.monitor.currentOpenItems.first))
        harness.gitlab.remove("assistant-unavailable")
        armFinalRead = true
        harness.monitor.refresh(host: host, username: "me", todos: [])
        let deadline = ContinuousClock.now + .seconds(5)
        while (!harness.gitlab.has("selected-read-entered")
               || !harness.gitlab.has("captured-ready-rereview-mr")),
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(harness.gitlab.has("selected-read-entered"))
        try #require(harness.gitlab.has("captured-ready-rereview-mr"))
        try #require(!harness.monitor.isVerifyingReReview)
        let original = harness.log("request.json")
        let current = state == "draft" ? original.replacingOccurrences(of: "\"draft\":false", with: "\"draft\":true")
            : original.replacingOccurrences(of: "\"state\":\"opened\"", with: "\"state\":\"closed\"")
        try harness.write("request.json", current)
        var projected = harness.settings.automation.scope
        projected[.init(host: host, username: "me", projectID: 1, iid: 2)] = .paused
        try #require(harness.settings.reReviewReceipts.isEmpty)
        harness.monitor.cancelRuntimePreparation(outsideScope: projected)
        try harness.write("release-selected-read", "yes")
        let settled = ContinuousClock.now + .seconds(5)
        while harness.monitor.isLoading, ContinuousClock.now < settled { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!harness.monitor.isLoading)
        #expect(harness.log("re-review.log").isEmpty)
        #expect(harness.settings.reReviewReceipts.isEmpty)
    }

    @Test func runtimeScopeRevocationCancelsReReviewWithoutLosingItsBaselineAndCanResume() async throws {
        var calls = 0
        var cancelled = false
        let harness = try makeHarness(assistantWorked: true, authored: true, reReviewGate: {
            calls += 1
            if calls == 1 {
                do { try await Task.sleep(for: .seconds(60)) }
                catch { cancelled = true; throw error }
            }
        })
        defer { harness.monitor.automationConfigurationChanged(); harness.cleanUp() }
        try prepareAuthoredFeedback(harness)
        try await harness.poll()
        try harness.write("drafts.json", "[]")
        try harness.write("discussions.json", harness.log("published-discussions.json"))
        harness.monitor.refresh(host: host, username: "me", todos: [])
        let deadline = ContinuousClock.now + .seconds(5)
        while (calls == 0 || harness.monitor.isLoading), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(calls == 1 && harness.monitor.isVerifyingReReview)
        let target = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: 2)
        let baseline = harness.settings.reReviewDraftBaselines[target]
        let configuration = harness.settings.automation
        var projected = configuration.scope
        projected[target] = .paused
        harness.monitor.cancelRuntimePreparation(outsideScope: projected)
        for _ in 0..<50 where !cancelled { try await Task.sleep(for: .milliseconds(10)) }
        #expect(cancelled && !harness.monitor.isVerifyingReReview)
        #expect(harness.settings.automation == configuration)
        #expect(harness.settings.reReviewDraftBaselines[target] == baseline)
        #expect(harness.log("re-review.log").isEmpty)
        #expect(harness.monitor.currentOpenItems.first?.reReviewReadiness == nil)
        if !cancelled { return }
        await harness.monitor.finishCommentReview(try #require(harness.monitor.currentOpenItems.first))
        harness.monitor.cancelRuntimePreparation(outsideScope: configuration.scope)
        try await harness.poll()
        #expect(calls == 2)
        #expect(harness.log("re-review.log") == "requested\n")
    }

    @Test func persistenceHoldAllowsReReviewChecksButCannotRequestReviewer() async throws {
        // given
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        try prepareAuthoredFeedback(harness)
        try await harness.poll()
        try harness.write("drafts.json", "[]")
        try harness.write("discussions.json", harness.log("published-discussions.json"))
        harness.settings.recordPersistenceFailure("reReviewReceipts")
        try await harness.poll()
        let displayed = try #require(harness.monitor.currentOpenItems.first)

        // when
        let finished = await harness.monitor.finishCommentReview(displayed)
        try await harness.settleVerification()

        // then
        #expect(finished)
        #expect(!harness.log("verification.log").isEmpty)
        #expect(harness.log("re-review.log").isEmpty)
    }

    private func prepareAuthoredFeedback(_ harness: Harness) throws {
        harness.settings.automation.autoReReviewEnabled = true
        try harness.write("drafts.json", draftJSON.replacingOccurrences(of: "Thanks, looks fixed.", with: "Verified correction"))
        try harness.write("reviewers.json", #"[{"user":{"id":8},"state":"reviewed"}]"#)
        try harness.write("duo.json", #"{"id":8,"username":"reviewer","bot":false,"state":"active"}"#)
        try harness.write("discussions.json", #"[{"id":"abc","notes":[{"id":40,"author":{"id":8},"body":"Review feedback","system":false,"resolvable":true,"resolved":false}]}]"#)
        try harness.write("published-discussions.json", #"[{"id":"abc","notes":[{"id":40,"author":{"id":8},"body":"Review feedback","system":false,"resolvable":true,"resolved":false},{"id":41,"author":{"id":3},"body":"Verified correction","system":false}]}]"#)
    }

    @Test(arguments: ["title", "description"])
    func reReviewIncludesDescriptionAndRechecksSameHeadContextEdits(_ field: String) async throws {
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        try prepareAuthoredFeedback(harness)
        harness.settings.automation.verificationThinking = .low
        try harness.write("fail-verification", "yes")
        let original = harness.log("request.json").replacingOccurrences(of: "\"title\":\"Fix\"",
            with: "\"title\":\"Fix\",\"description\":\"Current fallback documented\"")
        try harness.write("request.json", original)
        try harness.write("authored.json", "[\(original)]")
        try await harness.poll()
        try harness.write("drafts.json", "[]")
        try harness.write("discussions.json", harness.log("published-discussions.json"))
        try await harness.poll()
        let input = try #require(JSONSerialization.jsonObject(with: Data(harness.log("verifier-input.json").utf8)) as? [String: Any])
        #expect(input["description"] as? String == "Current fallback documented")
        #expect(input["thinking"] as? String == "low")
        let target = input["target"] as? [String: Any]
        #expect(target?["host"] as? String == host)
        #expect(target?["projectID"] as? Int == 1)
        #expect(target?["iid"] as? Int == 2)
        #expect(target?["url"] as? String == "https://gitlab.example.org/g/p/-/merge_requests/2")
        #expect(target?["expectedUsername"] as? String == "me")
        let snapshot = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(original.utf8))
        #expect(input["semanticContextFingerprint"] as? String == snapshot.semanticContextFingerprint)
        #expect(harness.log("verification.log") == "verified\n")
        let edited = original.replacingOccurrences(of: field == "title" ? "\"title\":\"Fix\"" : "Current fallback documented",
            with: field == "title" ? "\"title\":\"Changed scope\"" : "New fallback requirement")
        try harness.write("request.json", edited)
        try harness.write("authored.json", "[\(edited)]")
        try await harness.poll()
        #expect(harness.log("verification.log") == "verified\nverified\n")
        #expect(harness.log("re-review.log").isEmpty)
    }

    @Test(arguments: ["unapproved", "reviewed"])
    func readyFeedbackAlsoRequestsEarlierReviewersWithoutComments(_ state: String) async throws {
        // given
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        try prepareAuthoredFeedback(harness)
        try await harness.poll()
        try harness.write("drafts.json", "[]")
        try harness.write("discussions.json", harness.log("published-discussions.json"))
        try harness.write("reviewers.json", """
            [{"user":{"id":8},"state":"reviewed"},
             {"user":{"id":9},"state":"\(state)"},
             {"user":{"id":10},"state":"unreviewed"}]
            """)

        // when
        try await harness.poll()
        #expect(harness.log("re-review.log").isEmpty)
        let displayed = try #require(harness.monitor.currentOpenItems.first)
        try #require(displayed.requiresCommentReview)
        let finished = await harness.monitor.finishCommentReview(displayed)
        try #require(finished)
        try await harness.settleVerification()
        try await harness.poll()

        // then
        #expect(harness.log("re-review.log") == "requested\nrequested\n")
        let requests = harness.log("re-review-targets.log")
        #expect(requests.contains("userId=gid://gitlab/User/8"))
        #expect(requests.contains("userId=gid://gitlab/User/9"))
        #expect(!requests.contains("userId=gid://gitlab/User/10"))
    }

    @Test(arguments: [ReReviewAssessment.Note.State.blocking, .uncertain])
    func earlierApproversWaitUntilAllFeedbackIsReady(_ state: ReReviewAssessment.Note.State) async throws {
        // given
        let harness = try makeHarness(assistantWorked: true, authored: true, assessment: .init(notes: [
            .init(noteID: 40, state: state, reason: "Remaining work or missing evidence")
        ]))
        defer { harness.cleanUp() }
        try prepareAuthoredFeedback(harness)
        try await harness.poll()
        try harness.write("drafts.json", "[]")
        try harness.write("discussions.json", harness.log("published-discussions.json"))
        try harness.write("reviewers.json", #"[{"user":{"id":8},"state":"reviewed"},{"user":{"id":9},"state":"unapproved"}]"#)

        // when
        try await harness.poll()
        #expect(harness.log("re-review.log").isEmpty)
        let displayed = try #require(harness.monitor.currentOpenItems.first)
        try #require(displayed.requiresCommentReview)
        let finished = await harness.monitor.finishCommentReview(displayed)
        try #require(finished)
        try await harness.settleVerification()

        // then
        #expect(harness.log("re-review.log").isEmpty)
    }

    @Test func resolvedEarlierCommentsDoNotNeedANewAuthorReplyToRequestReReview() async throws {
        // given
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        try prepareAuthoredFeedback(harness)
        try await harness.poll()
        try harness.write("drafts.json", "[]")
        let threads = harness.log("published-discussions.json").dropLast() + #",{"id":"earlier","notes":[{"id":30,"author":{"id":9},"body":"Earlier finding","system":false,"resolvable":true,"resolved":true,"resolved_by":{"id":9}}]}]"#
        try harness.write("discussions.json", String(threads))
        try harness.write("reviewers.json", #"[{"user":{"id":8},"state":"reviewed"},{"user":{"id":9},"state":"reviewed"}]"#)

        // when
        try await harness.poll()
        #expect(harness.log("re-review.log").isEmpty)
        let displayed = try #require(harness.monitor.currentOpenItems.first)
        try #require(displayed.requiresCommentReview)
        let finished = await harness.monitor.finishCommentReview(displayed)
        try #require(finished)
        try await harness.settleVerification()

        // then
        #expect(harness.log("re-review.log") == "requested\nrequested\n")
        #expect(harness.log("re-review-targets.log").contains("userId=gid://gitlab/User/9"))
    }

    @Test func aLaterHeadCanRequestEarlierApprovalAgainWithoutNewCommentIDs() async throws {
        // given
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        try prepareAuthoredFeedback(harness)
        try await harness.poll()
        try harness.write("drafts.json", "[]")
        try harness.write("discussions.json", harness.log("published-discussions.json"))
        try harness.write("reviewers.json", #"[{"user":{"id":8},"state":"unreviewed"},{"user":{"id":9},"state":"unapproved"}]"#)
        try await harness.poll()
        #expect(harness.log("re-review.log").isEmpty)
        let displayed = try #require(harness.monitor.currentOpenItems.first)
        try #require(displayed.requiresCommentReview)
        let finished = await harness.monitor.finishCommentReview(displayed)
        try #require(finished)
        try await harness.settleVerification()
        try #require(harness.log("re-review.log") == "requested\n")

        // when
        let nextHead = String(repeating: "b", count: 40)
        for file in ["request.json", "authored.json"] {
            try harness.write(file, harness.log(file).replacingOccurrences(of: head, with: nextHead))
        }
        try await harness.poll()
        try await harness.poll()

        // then
        #expect(harness.log("re-review.log") == "requested\nrequested\n")
    }

    @Test(arguments: ["unapproved", "unreviewed"])
    func approvalHoverOrdersCurrentThenEarlierThenCommentOnlyThenAssigned(_ state: String) async throws {
        // given
        let harness = try makeHarness(assistantWorked: false, authored: true)
        defer { harness.cleanUp() }
        let people = #"[{"id":10,"username":"waiting","name":"Waiting"},{"id":9,"username":"past","name":"Past"},{"id":8,"username":"comments","name":"Comments"}]"#
        for file in ["request.json", "authored.json"] {
            try harness.write(file, harness.log(file).replacingOccurrences(of: "\"labels\":[]", with: "\"labels\":[],\"reviewers\":\(people)"))
        }
        try harness.write("approvals.json", #"{"approvals_required":2,"approvals_left":1,"approved_by":[{"user":{"id":7,"username":"current","name":"Current"}}]}"#)
        try harness.write("reviewers.json", """
            [{"user":{"id":10},"state":"unreviewed"},{"user":{"id":9},"state":"\(state)"},{"user":{"id":8},"state":"reviewed"}]
            """)
        try harness.write("discussions.json", #"[{"notes":[{"id":30,"author":{"id":9,"username":"past"},"system":true,"body":"approved this merge request","created_at":"2026-01-01T12:00:00Z"}]},{"notes":[{"id":40,"author":{"id":8,"username":"comments"},"system":false,"body":"A comment","created_at":"2026-01-02T12:00:00Z"}]}]"#)

        // when
        try await harness.poll()

        // then
        let item = try #require(harness.monitor.currentOpenItems.first)
        let progress = try #require(item.approvalProgress)
        let participants = progress.participants(reviewers: item.mergeRequest?.reviewers ?? [])
        #expect(participants.map(\.id) == [7, 9, 8, 10])
        #expect(participants.map(\.status) == [.approved, .previouslyApproved, .commented, .assigned])
    }

    @Test func currentApprovalDoesNotGetResetByAReReviewRequest() async throws {
        // given
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        try prepareAuthoredFeedback(harness)
        try await harness.poll()
        try harness.write("drafts.json", "[]")
        try harness.write("discussions.json", harness.log("published-discussions.json"))
        try harness.write("approvals.json", #"{"approved_by":[{"user":{"id":8}}]}"#)
        try harness.write("reviewers.json", #"[{"user":{"id":8},"state":"approved"}]"#)

        // when
        try await harness.poll()
        #expect(harness.log("re-review.log").isEmpty)
        let displayed = try #require(harness.monitor.currentOpenItems.first)
        try #require(displayed.requiresCommentReview)
        let finished = await harness.monitor.finishCommentReview(displayed)
        try #require(finished)
        try await harness.settleVerification()

        // then
        #expect(harness.log("re-review.log").isEmpty)
    }

    @Test func informationalOnlyReviewerCompletesReReviewWithoutARequestOrStaleReadiness() async throws {
        let harness = try makeHarness(assistantWorked: true, authored: true, assessment: .init(notes: [
            .init(noteID: 40, state: .informational, reason: "Informational review summary")
        ]))
        defer { harness.cleanUp() }
        try prepareAuthoredFeedback(harness)
        try await harness.poll()
        let target = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: 2)
        try #require(harness.settings.reReviewDraftBaselines[target] != nil)
        try harness.write("drafts.json", "[]")
        try harness.write("discussions.json", harness.log("published-discussions.json"))

        try await harness.poll()

        let item = try #require(harness.monitor.currentOpenItems.first)
        #expect(harness.log("re-review.log").isEmpty)
        #expect(item.reReviewReadiness == nil && !item.canConfirmReReview)
        #expect(harness.settings.reReviewDraftBaselines[target] == nil)
        #expect(harness.settings.reReviewReceipts.values.allSatisfy { $0.requested != true && !$0.unconfirmed })
        try await harness.poll()
        #expect(harness.monitor.currentOpenItems.first?.reReviewReadiness == nil)
        #expect(harness.log("re-review.log").isEmpty)
    }

    @Test(arguments: [ReReviewAssessment.Note.State.informational, .uncertain])
    func informationalReviewerDoesNotHideMixedReadyAndBlockingReviewers(_ firstState: ReReviewAssessment.Note.State) async throws {
        let harness = try makeHarness(assistantWorked: true, authored: true, assessment: .init(notes: [
            .init(noteID: 40, state: firstState, reason: "Review summary needing no action or more verification"),
            .init(noteID: 50, state: .addressed, reason: "Verified correction is ready for review"),
            .init(noteID: 60, state: .blocking, reason: "Missing required regression test")
        ]))
        defer { harness.cleanUp() }
        try prepareAuthoredFeedback(harness)
        try await harness.poll()
        let target = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: 2)
        try #require(harness.settings.reReviewDraftBaselines[target] != nil)
        try harness.write("drafts.json", "[]")
        try harness.write("reviewers.json", #"[{"user":{"id":8},"state":"reviewed"},{"user":{"id":9},"state":"reviewed"},{"user":{"id":10},"state":"reviewed"}]"#)
        try harness.write("discussions.json", #"[{"id":"info","notes":[{"id":40,"author":{"id":8,"username":"reviewer"},"body":"Informational summary","system":false,"resolvable":false},{"id":41,"author":{"id":3,"username":"me"},"body":"Acknowledged","system":false}]},{"id":"ready","notes":[{"id":50,"author":{"id":9,"username":"reviewer9"},"body":"Please fix A","system":false,"resolvable":false},{"id":51,"author":{"id":3,"username":"me"},"body":"Fixed A","system":false}]},{"id":"blocked","notes":[{"id":60,"author":{"id":10,"username":"reviewer10"},"body":"Please fix B","system":false,"resolvable":false},{"id":61,"author":{"id":3,"username":"me"},"body":"Fix B is pending","system":false}]}]"#)

        try await harness.poll()
        await harness.monitor.finishCommentReview(try #require(harness.monitor.currentOpenItems.first))
        try await harness.settleVerification()

        #expect(harness.log("re-review.log") == "requested\n")
        let requests = harness.log("re-review-targets.log")
        #expect(requests.contains("userId=gid://gitlab/User/9"))
        #expect(!requests.contains("userId=gid://gitlab/User/8") && !requests.contains("userId=gid://gitlab/User/10"))
        let item = try #require(harness.monitor.currentOpenItems.first)
        guard case .blocked(let blockers) = item.reReviewReadiness else {
            Issue.record("The unaddressed reviewer's blocker must remain visible")
            return
        }
        #expect(blockers.map(\.noteID) == (firstState == .uncertain ? [60, 40] : [60]))
        #expect(blockers.filter(\.isUncertain).map(\.noteID) == (firstState == .uncertain ? [40] : []))
        #expect(harness.settings.reReviewDraftBaselines[target] != nil)
    }

    @Test(arguments: ["title", "description"])
    func finalReReviewDependencyCheckCannotAuthorizeAChangedSemanticContext(_ field: String) async throws {
        var armed = false
        var changed = false
        let harness = try makeHarness(assistantWorked: true, authored: true, duringAutomationCheck: { folder in
            guard armed else { return }
            armed = false
            let current = folder.text("request.json")
            let edited = current.replacingOccurrences(of: "\"title\":\"Fix\"",
                with: field == "title" ? "\"title\":\"New acceptance criteria\""
                    : "\"title\":\"Fix\",\"description\":\"New acceptance criteria\"")
            folder.write("request.json", edited)
            changed = true
        })
        defer { harness.cleanUp() }
        try prepareAuthoredFeedback(harness)
        harness.settings.automation.authorFeedback.isEnabled = false
        harness.settings.automation.workflowRules[.newDiscussion].mode = .off
        try await harness.poll()
        try harness.write("drafts.json", "[]")
        try harness.write("discussions.json", harness.log("published-discussions.json"))
        await harness.monitor.refreshPendingDrafts()
        try await harness.settleVerification()
        armed = true
        await harness.monitor.finishCommentReview(try #require(harness.monitor.currentOpenItems.first))
        try await harness.settleVerification()

        #expect(changed)
        #expect(harness.log("verification.log").contains("verified"))
        #expect(harness.log("re-review.log").isEmpty)
        #expect(harness.settings.reReviewReceipts.values.allSatisfy { $0.requested != true && !$0.unconfirmed })
    }

    @Test(arguments: ["title", "description"])
    func manualReReviewCannotConfirmAnUndisplayedContextEdit(_ field: String) async throws {
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        try prepareAuthoredFeedback(harness)
        harness.settings.automation.autoVerifyReReview = false
        try await harness.poll()
        try harness.write("drafts.json", "[]")
        try harness.write("discussions.json", harness.log("published-discussions.json"))
        try await harness.poll()
        await harness.monitor.finishCommentReview(try #require(harness.monitor.currentOpenItems.first))
        try await harness.settleVerification()
        let item = try #require(harness.monitor.currentOpenItems.first)
        try #require(item.canConfirmReReview)
        let edited = harness.log("request.json").replacingOccurrences(of: "\"title\":\"Fix\"",
            with: field == "title" ? "\"title\":\"Changed scope\"" : "\"title\":\"Fix\",\"description\":\"New acceptance criteria\"")
        try harness.write("request.json", edited)
        await harness.monitor.confirmReReview(item.id, head: head,
            fingerprint: try #require(item.reReviewFingerprint))
        #expect(harness.log("re-review.log").isEmpty)
        #expect(harness.monitor.confirmationStates[item.id] == .changed)
    }


    @Test(arguments: [AssistantJobExecution.State.succeeded, .queued, .running, .blocked, .failed, .cancelled, .interrupted])
    func onlyCompletedHeadlessFeedbackStartsReReviewWithoutPublicationBaseline(state: AssistantJobExecution.State) async throws {
        let harness = try makeHarness(assistantWorked: false, authored: true)
        defer { harness.cleanUp() }
        try prepareAuthoredFeedback(harness)
        try harness.write("drafts.json", "[]")
        try harness.write("discussions.json", harness.log("published-discussions.json"))
        let work = AssistantAutomationRunner.MergeRequestWork(host: host, projectID: 1, iid: 2)
        let key = AssistantAutomationRunner.JobKey(assistant: .codex, work: work, username: "me", workspace: "", access: .gitLabRead)
        harness.settings.assistantHandoffs = [.init(id: UUID(), key: key, title: "Follow up", prompt: "", createdAt: Date(),
            allowsPush: false, feedbackNoteIDs: [40], execution: .init(state: state))]

        try await harness.poll()

        #expect(harness.log("re-review.log") == (state == .succeeded ? "requested\n" : ""))
        #expect(harness.log("publish.log").isEmpty && harness.log("selected.log").isEmpty)
    }

    @Test func disablingVerificationWaitsForExplicitConfirmationAndRejectsChangedDiscussions() async throws {
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        try prepareAuthoredFeedback(harness)
        harness.settings.automation.autoVerifyReReview = false
        try await harness.poll()
        try harness.write("drafts.json", "[]")
        try harness.write("discussions.json", harness.log("published-discussions.json"))
        try await harness.poll()
        await harness.monitor.finishCommentReview(try #require(harness.monitor.currentOpenItems.first))
        try await harness.settleVerification()
        let item = try #require(harness.monitor.currentOpenItems.first)
        #expect(item.canConfirmReReview)
        #expect(harness.log("verification.log").isEmpty && harness.log("re-review.log").isEmpty)
        let fingerprint = try #require(item.reReviewFingerprint)
        let previous = harness.log("discussions.json")
        try harness.write("discussions.json", previous.replacingOccurrences(of: "Review feedback", with: "Edited feedback"))
        await harness.monitor.confirmReReview(item.id, head: head, fingerprint: fingerprint)
        #expect(harness.log("re-review.log").isEmpty)
        #expect(harness.monitor.confirmationStates[item.id] == .changed)
        try await harness.poll()
        let current = try #require(harness.monitor.currentOpenItems.first)
        await harness.monitor.confirmReReview(item.id, head: head, fingerprint: try #require(current.reReviewFingerprint))
        #expect(harness.log("re-review.log") == "requested\n")
        await harness.monitor.confirmReReview(item.id, head: head, fingerprint: fingerprint)
        #expect(harness.log("re-review.log") == "requested\n")
    }

    @Test func transientReReviewDiffFailureRecoversWithoutAnotherHeadOrDiscussion() async throws {
        let harness = try makeHarness(assistantWorked: false, authored: true)
        defer { harness.cleanUp() }
        harness.settings.automation.autoReReviewEnabled = true
        harness.settings.automation.autoVerifyReReview = true
        try harness.write("reviewers.json", #"[{"user":{"id":9},"state":"unapproved"}]"#)
        let original = try #require(harness.gitlab.handler)
        var diffReads = 0
        harness.gitlab.handler = { request in
            if request.endpoint.hasSuffix("/raw_diffs") {
                diffReads += 1
                if diffReads == 1 { return InMemoryGitLab.output(error: "HTTP 503 Service Unavailable", code: 1) }
            }
            return try await original(request)
        }

        try await harness.poll()
        try await harness.poll()

        #expect(diffReads == 2)
        #expect(harness.log("verification.log") == "verified\n")
        #expect(harness.log("re-review.log") == "requested\n")
        #expect(harness.log("re-review-targets.log").contains("userId=gid://gitlab/User/9"))
        #expect(harness.settings.reReviewReceipts.values.filter { $0.requested == true }.count == 1)
    }

    @Test func exhaustedReReviewDiffReadsWaitForCooldownBeforeRequestingOnce() async throws {
        let harness = try makeHarness(assistantWorked: false, authored: true)
        defer { harness.cleanUp() }
        harness.settings.automation.autoReReviewEnabled = true
        harness.settings.automation.autoVerifyReReview = true
        try harness.write("reviewers.json", #"[{"user":{"id":9},"state":"unapproved"}]"#)
        let original = try #require(harness.gitlab.handler)
        var diffReads = 0
        var failDiffRead = true
        harness.gitlab.handler = { request in
            if request.endpoint.hasSuffix("/raw_diffs") {
                diffReads += 1
                if failDiffRead { return InMemoryGitLab.output(error: "HTTP 503 Service Unavailable", code: 1) }
            }
            return try await original(request)
        }
        var clock = Date()
        var delays: [Duration] = []
        var verified = 0
        let coordinator = ReReviewCoordinator(settings: harness.settings, glab: harness.glab,
            canAutomate: { _ in true }, verify: { _, _, _ in
                verified += 1
                return .init(notes: [])
            }, retryWait: { delays.append($0) }, now: { clock })
        let user = GitLabAuthenticatedUser(id: 3, username: "me")
        let context = ReReviewCoordinator.Context(host: host, username: user.username,
            revision: harness.glab.accountRevision, projectID: 1, iid: 2)
        let request = try await harness.glab.fetchMergeRequest(projectID: 1, iid: 2, host: host)
        let feedback = ReReviewFeedback(discussions: [], authorID: user.id)
        @MainActor func refresh() async throws {
            await coordinator.refresh(for: request, feedback: feedback, draftCount: 0,
                context: context, user: user, discussions: [])
            let deadline = ContinuousClock.now + .seconds(5)
            while coordinator.isVerifying {
                try #require(ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        try await refresh()
        #expect(diffReads == 3)
        #expect(delays == [.seconds(2), .seconds(8)])
        #expect(coordinator.status(for: context, authorID: user.id).state == .failed)
        #expect(verified == 0 && harness.log("re-review.log").isEmpty)
        #expect(harness.settings.reReviewReceipts.isEmpty)

        failDiffRead = false
        clock.addTimeInterval(ReadOnlyAssessmentRetry.cooldown - 1)
        try await refresh()
        #expect(diffReads == 3)
        #expect(verified == 0 && harness.log("re-review.log").isEmpty)

        clock.addTimeInterval(2)
        try await refresh()
        try await refresh()
        #expect(diffReads == 4 && verified == 1)
        #expect(harness.log("re-review.log") == "requested\n")
        #expect(harness.settings.reReviewReceipts.values.filter { $0.requested == true }.count == 1)
    }

    @Test func failedVerificationIsVisibleCachedAndCanBeRetriedWithoutPublishingAnything() async throws {
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        try prepareAuthoredFeedback(harness)
        try await harness.poll()
        try harness.write("fail-verification", "yes")
        try harness.write("drafts.json", "[]")
        try harness.write("discussions.json", harness.log("published-discussions.json"))
        try await harness.poll()
        await harness.monitor.finishCommentReview(try #require(harness.monitor.currentOpenItems.first))
        try await harness.settleVerification()
        let item = try #require(harness.monitor.currentOpenItems.first)
        #expect(item.reReviewReadiness == .failed && item.canConfirmReReview)
        #expect(harness.log("re-review.log").isEmpty)
        try await harness.poll()
        #expect(harness.log("verification.log") == "verified\n")
        harness.gitlab.remove("fail-verification")
        await harness.monitor.retryReReview(item.id)
        try await harness.settleVerification()
        #expect(harness.log("re-review.log") == "requested\n")
        #expect(harness.log("publish.log").isEmpty && harness.log("selected.log").isEmpty)
    }
    @Test(arguments: ["failed", "unavailable"], [ReReviewAssessment.Note.State.addressed, .blocking])
    func aCurrentSharedAssessmentReplacesOnlyAnEmptyCachedVerifierFailure(_ failure: String, _ state: ReReviewAssessment.Note.State) async throws {
        let harness = try makeHarness(assistantWorked: true, authored: true, assessment: .init(notes: [
            .init(noteID: 40, state: state, reason: "Current source checked", summary: "The current correction needs reviewer attention.")
        ]))
        defer { harness.cleanUp() }
        try prepareAuthoredFeedback(harness)
        try await harness.poll()
        let marker = failure == "failed" ? "fail-verification" : "unavailable-verification"
        try harness.write(marker, "yes")
        try harness.write("drafts.json", "[]")
        try harness.write("discussions.json", harness.log("published-discussions.json"))
        try await harness.poll()
        await harness.monitor.finishCommentReview(try #require(harness.monitor.currentOpenItems.first))
        try await harness.settleVerification()
        let before = try #require(harness.monitor.currentOpenItems.first)
        #expect(before.reReviewReadiness == (failure == "failed" ? .failed : .unavailable))
        #expect(harness.log("re-review.log").isEmpty)

        harness.gitlab.remove(marker)
        try await completeSharedAuthorFeedback(harness)
        try await harness.poll()

        let current = try #require(harness.monitor.currentOpenItems.first)
        #expect(current.reReviewReadiness != .failed && current.reReviewReadiness != .unavailable)
        if state == .addressed {
            #expect(harness.log("re-review.log") == "requested\n")
            try await harness.poll()
            #expect(harness.log("re-review.log") == "requested\n")
        } else {
            guard case .blocked(let blockers) = current.reReviewReadiness else {
                Issue.record("The current semantic blocker must replace the obsolete transport failure")
                return
            }
            #expect(blockers.map(\.noteID) == [40])
            #expect(blockers.first?.summary == "The current correction needs reviewer attention.")
            #expect(harness.log("re-review.log").isEmpty)
        }
        #expect(harness.log("publish.log").isEmpty && harness.log("selected.log").isEmpty)
        #expect(harness.log("verification.log") == "verified\nverified\n")
    }

    @Test func aCatalogCommitCannotOverwriteAVerifierThatFinishedDuringItsFinalRead() async throws {
        var boundary: InMemoryGitLab?
        let harness = try makeHarness(assistantWorked: true, authored: true, reReviewGate: {
            boundary?.write("verifier-entered")
            try await boundary?.waitFor("finish-verification")
        })
        boundary = harness.gitlab
        defer { harness.cleanUp() }
        defer {
            harness.gitlab.write("finish-verification")
            harness.gitlab.write("release-catalog")
        }
        try prepareAuthoredFeedback(harness)
        try await harness.poll()
        try harness.write("drafts.json", "[]")
        try harness.write("discussions.json", harness.log("published-discussions.json"))
        try harness.write("fail-verification", "yes")
        // Start a verifier for the current row, then refresh the catalog again
        // while that existing verifier is suspended.
        harness.monitor.refresh(host: host, username: "me", todos: [])
        let firstDeadline = ContinuousClock.now + .seconds(5)
        while harness.monitor.isLoading || !harness.gitlab.has("verifier-entered"), ContinuousClock.now < firstDeadline {
            await Task.yield()
        }
        try #require(!harness.monitor.isLoading && harness.gitlab.has("verifier-entered"))
        let displayed = try #require(harness.monitor.currentOpenItems.first)
        let finished = await harness.monitor.finishCommentReview(displayed)
        try #require(finished)
        var other = try #require(JSONSerialization.jsonObject(with: harness.gitlab.data("request.json")) as? [String: Any])
        other["iid"] = 3
        other["author"] = ["id": 9, "username": "alice", "name": "Alice"]
        other["web_url"] = "https://gitlab.example.org/g/p/-/merge_requests/3"
        let otherJSON = String(decoding: try JSONSerialization.data(withJSONObject: other), as: UTF8.self)
        try harness.write("reviewing.json", "[" + otherJSON + "]")
        let original = try #require(harness.gitlab.handler)
        harness.gitlab.handler = { request in
            if request.endpoint.hasPrefix("/projects/1/merge_requests/3/draft_notes") {
                harness.gitlab.write("catalog-paused")
                try await harness.gitlab.waitFor("release-catalog")
                return InMemoryGitLab.output("[]")
            }
            if request.endpoint.hasPrefix("/projects/1/merge_requests/3/discussions") {
                return InMemoryGitLab.output("[]")
            }
            if request.endpoint == "/projects/1/merge_requests/3" { return InMemoryGitLab.output(otherJSON) }
            return try await original(request)
        }

        harness.monitor.refresh(host: host, username: "me", todos: [])
        let deadline = ContinuousClock.now + .seconds(5)
        while !harness.gitlab.has("catalog-paused") || !harness.gitlab.has("verifier-entered"), ContinuousClock.now < deadline {
            await Task.yield()
        }
        try #require(harness.gitlab.has("catalog-paused") && harness.gitlab.has("verifier-entered"))
        harness.gitlab.write("finish-verification")
        while harness.monitor.isVerifyingReReview, ContinuousClock.now < deadline { await Task.yield() }
        try #require(!harness.monitor.isVerifyingReReview)
        harness.gitlab.write("release-catalog")
        while harness.monitor.isLoading, ContinuousClock.now < deadline { await Task.yield() }
        try #require(!harness.monitor.isLoading && !harness.monitor.hasError)

        let item = try #require(harness.monitor.currentOpenItems.first { $0.id.iid == 2 })
        #expect(item.reReviewReadiness == .failed)
        #expect(item.canConfirmReReview)
        #expect(harness.log("re-review.log").isEmpty)
    }

    @Test(arguments: ["reviewed", "review_started"])
    func unconfirmedReviewerRequestIsReconciledWithLiveStateAfterRestart(_ reviewerState: String) async throws {
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        try prepareAuthoredFeedback(harness)
        try await harness.poll()
        try harness.write("fail-review-request", "yes")
        try harness.write("drafts.json", "[]")
        try harness.write("discussions.json", harness.log("published-discussions.json"))
        try await harness.poll()
        await harness.monitor.finishCommentReview(try #require(harness.monitor.currentOpenItems.first))
        try await harness.settleVerification()
        #expect(harness.log("re-review.log") == "requested\n")
        #expect(harness.settings.reReviewReceipts.values.contains { $0.unconfirmed })

        try await completeSharedAuthorFeedback(harness)
        try await harness.poll()

        let current = try #require(harness.monitor.currentOpenItems.first)
        #expect(current.reReviewUnconfirmed)
        #expect(harness.settings.reReviewReceipts.values.contains { $0.unconfirmed && $0.requested != true })
        #expect(harness.log("re-review.log") == "requested\n")
        #expect(harness.log("publish.log").isEmpty && harness.log("selected.log").isEmpty)

        try harness.write("reviewers.json", #"[{"user":{"id":8},"state":"\#(reviewerState)"}]"#)
        let reloaded = SettingsManager(defaults: harness.defaults)
        let receipt = ReReviewReceipt.Key(host: host, authorID: 3, projectID: 1, iid: 2, reviewerID: 8)
        try #require(reloaded.reReviewReceipts[receipt]?.unconfirmed == true)
        reloaded.automation.authorFeedback.isEnabled = false
        let glab = harness.gitlab.service(host: host, username: "me")
        let monitor = MergeRequestAttentionMonitor(glab: glab, settings: reloaded,
            verdictDirectory: harness.folder.appending(path: "verdicts"),
            aiAssessmentDirectory: harness.folder.appending(path: "ai-assessments"), followUpDirectory: harness.folder,
            provenanceDirectory: harness.folder.appending(path: "comment-origins"), canAutomate: { _ in false },
            verifyReReview: { _, _, _ in
                Issue.record("Reconciliation should only read GitLab reviewer state")
                throw ReReviewVerifier.VerificationError.unavailable
            })
        let restarted = Harness(folder: harness.folder, defaults: harness.defaults, suite: harness.suite,
            settings: reloaded, glab: glab, gitlab: harness.gitlab, monitor: monitor)

        try await restarted.poll()

        let displayed = try #require(monitor.currentOpenItems.first)
        let reviewStarted = reviewerState == "review_started"
        #expect(displayed.reReviewUnconfirmed == !reviewStarted)
        #expect(displayed.reReviewRequested == reviewStarted)
        let saved = SettingsManager(defaults: harness.defaults).reReviewReceipts[receipt]
        #expect(saved?.unconfirmed == !reviewStarted)
        #expect((saved?.requested == true) == reviewStarted)
        #expect(harness.log("re-review.log") == "requested\n")
    }

    private func completeSharedAuthorFeedback(_ harness: Harness) async throws {
        let coordinator = try #require(harness.monitor.authorFeedbackCoordinator)
        // Finish the independent verifier without clearing or retrying the failed
        // secondary gate. The next normal poll consumes its shared result.
        coordinator.onRemoteChange = nil
        harness.settings.automation.authorFeedback.isEnabled = true
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(harness.log("request.json").utf8))
        let discussions = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: Data(harness.log("discussions.json").utf8))
        coordinator.refresh(request: request, discussions: discussions, drafts: 0, host: host, user: .init(id: 3, username: "me"))
        let deadline = ContinuousClock.now + .seconds(5)
        while coordinator.status(projectID: 1, iid: 2)?.phase == .checking, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(coordinator.status(projectID: 1, iid: 2)?.phase == .complete)
        #expect(coordinator.assessment(for: request, fingerprint: try #require(ReviewVerdict.fingerprint(discussions))) != nil)
    }

    @Test func unavailableCLIBlocksAutomaticReReviewButKeepsManualConfirmation() async throws {
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        try prepareAuthoredFeedback(harness)
        try harness.write("assistant-unavailable", "yes")
        try await harness.poll()
        await harness.monitor.publishDrafts(of: .init(projectID: 1, iid: 2))
        try await harness.settleVerification()
        #expect(harness.log("re-review.log").isEmpty)
        let item = try #require(harness.monitor.currentOpenItems.first)
        #expect(item.reReviewReadiness == .unavailable && item.canConfirmReReview)
        await harness.monitor.confirmReReview(item.id, head: head,
                                              fingerprint: try #require(item.reReviewFingerprint))
        #expect(harness.log("re-review.log") == "requested\n")
    }

    @Test(arguments: [false, true])
    func partialDiscussionReadsDoNotRebindAnOlderFeedbackSnapshot(afterPublication: Bool) async throws {
        let harness = try makeHarness(assistantWorked: false, authored: true)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        let original = #"[{"id":"abc","notes":[{"id":40,"author":{"id":8},"body":"Original feedback","system":false,"resolvable":true,"resolved":false}]}]"#
        try harness.write("discussions.json", original)
        try await harness.poll()
        let before = try #require(harness.monitor.currentOpenItems.first)
        try #require(before.observedDiscussionFingerprint != nil)
        #expect(before.feedback.first?.body == "Original feedback")
        let edited = original.replacingOccurrences(of: "Original feedback", with: "New expectation after the snapshot")
        if afterPublication {
            try harness.write("published-discussions.json", edited)
            await harness.monitor.publishDrafts(of: before.id)
        } else {
            try harness.write("discussions.json", edited)
            await harness.monitor.refreshPendingDrafts()
        }
        let current = try #require(harness.monitor.currentOpenItems.first)
        #expect(current.feedback.first?.body == "Original feedback")
        #expect(current.observedDiscussionFingerprint == nil)
    }

    @Test func publishButtonImmediatelyRequestsEligibleReReview() async throws {
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        try prepareAuthoredFeedback(harness)
        try await harness.poll()
        #expect(harness.log("re-review.log").isEmpty)
        await harness.monitor.publishDrafts(of: .init(projectID: 1, iid: 2))
        try await harness.settleVerification()
        #expect(harness.log("re-review.log") == "requested\n")
        #expect(harness.monitor.currentOpenItems.first?.draftCount == 0)
        #expect(harness.monitor.currentOpenItems.first?.reReviewReadiness == nil)
        try await harness.poll()
        #expect(harness.log("re-review.log") == "requested\n")
    }

    @Test func browserPublicationWaitsForExplicitCompletionBeforeReReview() async throws {
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        try prepareAuthoredFeedback(harness)
        try await harness.poll()
        try harness.write("drafts.json", "[]")
        try harness.write("discussions.json", harness.log("published-discussions.json"))
        await harness.monitor.refreshPendingDrafts()
        #expect(harness.log("re-review.log").isEmpty)
        let displayed = try #require(harness.monitor.currentItems.first)
        #expect(displayed.requiresCommentReview)
        await harness.monitor.finishCommentReview(displayed)
        try await harness.settleVerification()
        #expect(harness.log("re-review.log") == "requested\n")
        #expect(harness.monitor.currentOpenItems.first?.draftCount == 0)
    }

    @Test func publicationAndPollingDoNotDuplicateReReviewRequests() async throws {
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        try prepareAuthoredFeedback(harness)
        try await harness.poll()
        try harness.write("pause-user-check", "yes")
        defer { try? harness.write("release-user-check", "") }
        let publisher = Task { await harness.monitor.publishDrafts(of: .init(projectID: 1, iid: 2)) }
        let deadline = ContinuousClock.now + .seconds(5)
        while harness.log("user-check.log").isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(!harness.log("user-check.log").isEmpty)
        try await harness.poll()
        try harness.write("release-user-check", "")
        let result = await publisher.value
        #expect(result.confirmed > 0)
        try await harness.settleVerification()
        #expect(harness.log("re-review.log") == "requested\n")
    }

    @Test func automaticPublishAllLeavesNewUncheckedDraftsPrivateAndVisible() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publishDraftsWithoutConfirmation = true
        try harness.write("drafts.json", draftJSON)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        let checkedIDs = try #require(harness.monitor.currentItems.first).automaticDraftIDs
        #expect(checkedIDs == [11, 12])
        try harness.write("inject-unseen-draft", "yes")
        try await harness.poll()
        #expect(harness.log("publish.log").isEmpty)
        #expect(!harness.log("selected.log").contains("/draft_notes/99/publish"))
        #expect(harness.monitor.currentItems.first?.drafts.map(\.id) == [99])
        let writes = harness.gitlab.requests.filter { $0.method != "GET" }
        let expected = checkedIDs.sorted().map { "/projects/1/merge_requests/2/draft_notes/\($0)/publish" }
        #expect(writes.map(\.endpoint) == expected)
        #expect(writes.allSatisfy { $0.method == "PUT" })
        #expect(!harness.gitlab.requests.contains { $0.endpoint.contains("/bulk_publish") })
        #expect(harness.log("drafts.json").contains("/merge"))
    }

    @Test(arguments: [false, true])
    func commentEditorSavesMarkdownAsAPrivateDraftEvenIfTheResponseIsLost(_ loseResponse: Bool) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.applyPreset(.full, for: .codex)
        try harness.write("drafts.json", "[]")
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        let request = try #require(harness.monitor.currentOpenItems.first?.mergeRequest)
        let body = "See **this** example:\n\n```swift\nlet name = \"żółć\"\n```"
        let handler = try #require(harness.gitlab.handler)
        harness.gitlab.handler = { command in
            guard command.method == "POST", command.endpoint.hasSuffix("/draft_notes") else {
                return try await handler(command)
            }
            let inputIndex = try #require(command.arguments.firstIndex(of: "--input"))
            let data = try Data(contentsOf: URL(fileURLWithPath: command.arguments[inputIndex + 1]))
            let payload = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(payload["note"] as? String == body)
            #expect(payload["resolve_discussion"] as? Bool == false)
            let draft: [String: Any] = ["id": 71, "author_id": 3, "note": body, "resolve_discussion": false]
            try JSONSerialization.data(withJSONObject: [draft]).store(in: harness.gitlab, as: "drafts.json")
            return loseResponse ? InMemoryGitLab.output(code: 1) : try InMemoryGitLab.json(draft)
        }

        try await harness.monitor.saveCommentDraft(.init(request: request, accountRevision: harness.glab.accountRevision,
            destination: .comment), body: body)
        try await harness.poll()
        try await harness.poll()

        let saved = try #require(harness.monitor.currentOpenItems.first?.drafts.first)
        #expect(saved.note == body)
        #expect(harness.gitlab.requests.filter { $0.method != "GET" }.map(\.method) == ["POST"])
        let target = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: 2)
        #expect(harness.settings.requiresManualPublication(saved, for: target))
    }

    @Test func commentEditorKeepsADraftChangedByAnotherClient() async throws {
        let harness = try makeHarness(assistantWorked: false)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try await harness.poll()
        let item = try #require(harness.monitor.currentOpenItems.first)
        let request = try #require(item.mergeRequest)
        let draft = try #require(item.drafts.first)
        try harness.gitlab.editArray("drafts.json") { $0[0]["note"] = "Changed in another client" }

        await #expect(throws: CommentDraftEditorTarget.SaveError.changed) {
            try await harness.monitor.saveCommentDraft(.init(request: request, accountRevision: harness.glab.accountRevision,
                destination: .edit(draft)), body: "My edit")
        }

        #expect(harness.monitor.currentOpenItems.first?.drafts.first?.note == "Changed in another client")
        #expect(harness.gitlab.requests.allSatisfy { $0.method == "GET" })
    }

    @Test func maxPublishesTheEligibleSiblingAndLeavesTheRegeneratedDraftForManualPublication() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.applyPreset(.full, for: .codex)
        try harness.write("drafts.json", draftJSON)
        try harness.recordVerdict("objections", head: head)
        let drafts = try JSONDecoder().decode([GitLabDraftNote].self, from: harness.gitlab.data("drafts.json"))
        let regenerated = try #require(drafts.first { $0.id == 11 })
        let target = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: 2)
        try #require(harness.settings.holdDraftForManualPublication(regenerated, for: target))

        try await harness.poll()
        try await harness.poll()

        let published = harness.gitlab.requests.filter { $0.method == "PUT" && $0.endpoint.hasSuffix("/publish") }
        #expect(published.map(\.endpoint) == ["/projects/1/merge_requests/2/draft_notes/12/publish"])
        #expect(harness.monitor.currentOpenItems.first?.drafts == [regenerated])

        await harness.monitor.publishDrafts([regenerated], for: manualTarget)

        let finalPublished = harness.gitlab.requests.filter { $0.method == "PUT" && $0.endpoint.hasSuffix("/publish") }
        #expect(finalPublished.map(\.endpoint) == [
            "/projects/1/merge_requests/2/draft_notes/12/publish", "/projects/1/merge_requests/2/draft_notes/11/publish"
        ])
        #expect(harness.monitor.currentOpenItems.first?.drafts.isEmpty == true)
    }

    @Test func automaticAIReplyPublicationImmediatelyRequestsEligibleReReview() async throws {
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        try prepareAuthoredFeedback(harness)
        try harness.write("drafts.json", #"[{"id":12,"author_id":3,"note":"Fixed","discussion_id":"abc"}]"#)
        try harness.assess(noteID: 40, body: "AI finding")
        try harness.write("discussions.json", #"[{"id":"abc","notes":[{"id":40,"author":{"id":8},"body":"AI finding","system":false,"resolvable":true,"resolved":false}]}]"#)
        try harness.write("published-discussions.json", #"[{"id":"abc","notes":[{"id":40,"author":{"id":8},"body":"AI finding","system":false,"resolvable":true,"resolved":false},{"id":41,"author":{"id":3},"body":"Fixed","system":false}]}]"#)
        try harness.verifyFollowUpDrafts()
        try harness.assessFollowUpClaims()
        try await harness.poll()
        try await harness.poll()
        #expect(harness.log("re-review.log") == "requested\n")
        #expect(harness.monitor.currentOpenItems.first?.draftCount == 0)
    }

    @Test(arguments: [false, true])
    func publishedVerifiedReplyReusesFeedbackUnlessAnotherCommentArrived(_ newFeedback: Bool) async throws {
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        try prepareAuthoredFeedback(harness)
        harness.settings.automation.autoReReviewEnabled = false
        harness.settings.automation.publicationMode = .aiReplies
        let finding = #"{"id":40,"author":{"id":8},"body":"AI finding","system":false,"resolvable":true,"resolved":false}"#
        let reply = #"{"id":41,"author":{"id":3},"body":"Fixed","system":false}"#
        let incoming = newFeedback ? #",{"id":42,"author":{"id":8},"body":"What about the retry case?","system":false}"# : ""
        try harness.assess(noteID: 40, body: "AI finding")
        try harness.write("discussions.json", #"[{"id":"abc","notes":[\#(finding)]}]"#)
        try harness.write("published-discussions.json", #"[{"id":"abc","notes":[\#(finding),\#(reply)\#(incoming)]}]"#)
        try harness.write("drafts.json", #"[{"id":12,"author_id":3,"note":"Fixed","discussion_id":"abc"}]"#)
        try harness.verifyFollowUpDrafts()
        try harness.assessFollowUpClaims(coveredFeedbackNoteID: 40)
        try await completeSharedAuthorFeedback(harness)
        try await harness.poll()
        let coordinator = try #require(harness.monitor.authorFeedbackCoordinator)
        let before = harness.log("verification.log").split(separator: "\n").count
        try await harness.poll()
        try await harness.poll()
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: harness.gitlab.data("request.json"))
        let threads = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: harness.gitlab.data("discussions.json"))
        let fingerprint = try #require(ReviewVerdict.fingerprint(threads))
        let deadline = ContinuousClock.now + .seconds(5)
        while coordinator.assessment(for: request, fingerprint: fingerprint) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let assessment = try #require(coordinator.assessment(for: request, fingerprint: fingerprint))
        #expect(harness.log("selected.log").split(separator: "\n").count == 1)
        #expect(harness.log("verification.log").split(separator: "\n").count == before + (newFeedback ? 1 : 0))
        if !newFeedback { #expect(assessment.notes.first?.publishedReplyNoteID == 41) }
    }

    @Test func appAcknowledgesAnAlreadyAddressedFindingWithoutStartingAnotherAgent() async throws {
        let harness = try makeHarness(assistantWorked: false, authored: true,
            assessment: .init(notes: [.init(noteID: 40, state: .addressed, reason: "The correction is already delivered",
                informationalPurpose: .concreteCodeReviewFeedback, addressedReplyAcknowledgementSafe: true)]))
        defer { harness.cleanUp() }
        try prepareAuthoredFeedback(harness)
        try harness.write("drafts.json", "[]")
        try harness.write("echo-created-reply-on-publication", "true")
        try harness.assess(noteID: 40, body: "Review feedback")
        harness.settings.automation.authorFeedback.isEnabled = true
        harness.settings.automation.publicationMode = .aiReplies
        let coordinator = try #require(harness.monitor.authorFeedbackCoordinator)
        var workerRequests: [Set<Int>] = []
        coordinator.onNeedsWork = { _, notes, _, _ in workerRequests.append(notes) }
        let deadline = ContinuousClock.now + .seconds(10)
        repeat {
            try await harness.poll()
            try await Task.sleep(for: .milliseconds(10))
        } while harness.log("re-review.log").isEmpty && ContinuousClock.now < deadline
        #expect(harness.log("created-drafts.log") == "abc\n")
        #expect(harness.log("selected.log").split(separator: "\n").count == 1)
        #expect(harness.log("re-review.log") == "requested\n")
        #expect(harness.log("verification.log") == "verified\n")
        #expect(workerRequests.isEmpty)
    }

    @Test func publishAllStillPublishesSafeRepliesAlongsideUnsafeDrafts() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publishDraftsWithoutConfirmation = true
        try harness.write("drafts.json", draftJSON.replacingOccurrences(of: "Handle nil here.", with: "/merge"))
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        try await harness.poll()
        #expect(harness.log("selected.log").contains("/draft_notes/12/publish"))
        #expect(!harness.log("selected.log").contains("/draft_notes/11/publish"))
        #expect(harness.monitor.currentItems.first?.drafts.map(\.id) == [11])
    }

    @Test func successfulPublicationResumesTheCheckpointAfterTheFinalDraftReadFails() async throws {
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        try prepareAuthoredFeedback(harness)
        harness.settings.automation.publishDraftsWithoutConfirmation = true
        try harness.write("drafts.json", #"[{"id":12,"author_id":3,"note":"Verified correction","discussion_id":"abc"}]"#)
        try await harness.poll()
        try harness.verifyFollowUpDrafts()
        try harness.assessFollowUpClaims()
        try harness.write("fail-read-after-publish", "yes")
        try await harness.poll()
        let sent = harness.log("selected.log")
        try #require(sent.contains("/draft_notes/12/publish"))
        #expect(harness.log("re-review.log").isEmpty)
        #expect(harness.monitor.currentOpenItems.first?.requiresCommentReview == true)
        #expect(harness.monitor.confirmationStates[.init(projectID: 1, iid: 2)] == nil)

        try await harness.poll()

        #expect(harness.monitor.currentOpenItems.first?.requiresCommentReview == false)
        #expect(harness.log("selected.log") == sent)
        #expect(harness.log("re-review.log") == "requested\n")
    }

    @Test(arguments: ["unchanged", "head", "discussion", "account"])
    func checkpointRecoveryAfterRestartStillRequiresThePublishedReviewContext(_ change: String) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publishDraftsWithoutConfirmation = true
        try harness.write("drafts.json", #"[{"id":11,"author_id":3,"note":"Handle nil here."}]"#)
        try harness.write("discussions.json", #"[{"id":"review","notes":[{"id":20,"author":{"id":9},"body":"Original discussion","system":false}]}]"#)
        try harness.write("published-discussions.json", #"[{"id":"review","notes":[{"id":20,"author":{"id":9},"body":"Original discussion","system":false}]},{"id":"new","notes":[{"id":21,"author":{"id":3},"body":"Handle nil here.","system":false}]}]"#)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        let original = try #require(harness.gitlab.handler)
        harness.gitlab.handler = { request in
            if request.method == "PUT", request.endpoint.hasSuffix("/draft_notes/11/publish") {
                let response = try await original(request)
                harness.gitlab.write("fail-discussion-read")
                return response
            }
            return try await original(request)
        }

        try await harness.poll()
        let target = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: 2)
        try #require(harness.settings.canAutomaticallyFinishCommentReview(for: target))
        try #require(harness.log("selected.log").contains("/draft_notes/11/publish"))
        try #require(harness.monitor.currentOpenItems.first?.requiresCommentReview == true)
        harness.gitlab.remove("fail-discussion-read")
        if change == "head" {
            for file in ["request.json", "reviewing.json"] {
                try harness.write(file, harness.log(file).replacingOccurrences(of: head, with: String(repeating: "b", count: 40)))
            }
        } else if change == "discussion" {
            try harness.write("discussions.json", harness.log("discussions.json")
                .replacingOccurrences(of: "Original discussion", with: "Edited discussion"))
        } else if change == "account" {
            try harness.write("live-user.json", #"{"id":4,"username":"me"}"#)
        }
        let reloaded = SettingsManager(defaults: harness.defaults)
        let glab = harness.gitlab.service(host: host, username: "me")
        let monitor = MergeRequestAttentionMonitor(glab: glab, settings: reloaded,
            verdictDirectory: harness.folder.appending(path: "verdicts"),
            aiAssessmentDirectory: harness.folder.appending(path: "ai-assessments"), followUpDirectory: harness.folder,
            provenanceDirectory: harness.folder.appending(path: "comment-origins"), canAutomate: { _ in false })
        let restarted = Harness(folder: harness.folder, defaults: harness.defaults, suite: harness.suite,
            settings: reloaded, glab: glab, gitlab: harness.gitlab, monitor: monitor)
        harness.gitlab.requests.removeAll()

        try await restarted.poll()

        #expect(reloaded.pendingCommentReviews.contains(target) == (change != "unchanged"))
        #expect(monitor.currentOpenItems.first?.requiresCommentReview == (change != "unchanged"))
        #expect(harness.gitlab.requests.allSatisfy { $0.method == "GET" })
    }

    @Test(arguments: [false, true])
    func draftReplyPreviewsIdentifyOtherThreadParticipants(authored: Bool) async throws {
        let harness = try makeHarness(assistantWorked: false, authored: authored)
        defer { harness.cleanUp() }
        try harness.write("drafts.json", draftJSON)
        try harness.write("discussions.json", #"[{"id":"abc","notes":[{"id":40,"author":{"id":8,"username":"GitLabDuo"},"system":false},{"id":41,"author":{"id":3,"username":"me"},"system":false},{"id":42,"author":{"id":9,"username":"alice"},"system":false},{"id":43,"author":{"id":8,"username":"GitLabDuo"},"system":false},{"id":44,"author":{"id":10,"username":"system-bot"},"system":true}]}]"#)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        #expect(item.replyRecipients["abc"]?.compactMap(\.normalizedUsername) == ["GitLabDuo", "alice"])
        #expect(item.replyRecipients["unknown"] == nil)
    }

    @Test(arguments: [true, false]) func automaticAuthorPublicationRejectsUnverifiedLocalOnlyDrafts(publishAll: Bool) async throws {
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publishDraftsWithoutConfirmation = publishAll
        try harness.write("drafts.json", draftJSON.replacingOccurrences(of: "Thanks, looks fixed.", with: "The local follow-up fixes the assertion."))
        try harness.write("discussions.json", duoDiscussion)
        try await harness.poll()
        try await harness.poll()
        #expect(harness.log("publish.log").isEmpty)
        #expect(harness.log("selected.log").isEmpty)
        #expect(harness.monitor.currentItems.first?.draftCount == 2)
    }

    private func prepareIndependentPublicationReply(_ harness: Harness, authored: Bool) async throws {
        try harness.write("drafts.json", #"[{"id":12,"author_id":3,"note":"Verified reply A","discussion_id":"abc"},{"id":13,"author_id":3,"note":"Reply B needs repair","discussion_id":"abc"}]"#)
        try harness.write("discussions.json", duoDiscussion)
        if authored {
            try harness.verifyFollowUpDrafts()
            try harness.assessFollowUpClaims(draftIDs: [12])
            // Keep the publication test independent of actual coder dispatch.
            harness.monitor.draftProofRecoveryCoordinator?.onNeedsRepair = nil
            harness.monitor.draftProofRecoveryCoordinator?.onChange = nil
        } else {
            try harness.recordVerdict("objections", head: head)
        }
        try await harness.poll()
        let deadline = ContinuousClock.now + .seconds(5)
        while harness.monitor.draftProofRecoveryCoordinator?.isChecking(work: .init(host: host, projectID: 1, iid: 2)) == true,
              ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(harness.log("selected.log").isEmpty)
    }

    private func publicationWorker(_ harness: Harness, authored: Bool, state: AssistantJobExecution.State) throws -> AssistantAutomationRunner.Handoff {
        let work = AssistantAutomationRunner.MergeRequestWork(host: host, projectID: 1, iid: 2)
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(harness.log("request.json").utf8))
        var repair: DraftReplyRepair.Context?
        if authored {
            let originURL = FollowUpVerificationStore.recordURL(kind: "follow-up-verifications", work: work, username: "me", in: harness.folder)
            let origin = try JSONDecoder().decode(FollowUpVerification.self, from: Data(contentsOf: originURL))
            let snapshot = DraftProofRecoveryCoordinator.Snapshot(request: request,
                discussions: try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: Data(harness.log("discussions.json").utf8)),
                drafts: try JSONDecoder().decode([GitLabDraftNote].self, from: Data(harness.log("drafts.json").utf8)),
                user: .init(id: 3, username: "me"), host: host, branchHead: head)
            repair = DraftReplyRepair.context(snapshot: snapshot, origin: origin,
                rejection: .init(draftID: 13, state: .uncertain, reason: "Reply B needs a correction"), configuration: harness.settings.automation)
            try #require(repair != nil)
        }
        return .init(id: UUID(), key: .init(assistant: .codex, work: work, username: "me", workspace: "", access: .gitLabRead),
            title: authored ? "Repair B" : "Review in progress", prompt: "Fixture work", createdAt: Date().addingTimeInterval(1),
            allowsPush: false, draftRepair: repair, followUpPushAllowed: authored ? true : nil,
            execution: .init(state: state), taskPrompt: "Fixture work", mergeRequestURL: request.webURL,
            workflow: authored ? .followUp : .review, expectedHeadSHA: head)
    }

    private func publicationProofIDs(_ harness: Harness) -> Set<UUID> {
        Set(FollowUpVerificationStore.publicationReceipts(work: .init(host: host, projectID: 1, iid: 2),
            username: "me", settings: harness.settings, in: harness.folder)
            .filter { $0.drafts.contains { $0.id == 12 } }.map(\.verificationID))
    }

    @Test(arguments: [(false, AutomationPublicationMode.all), (false, .aiReplies), (true, .all), (true, .aiReplies)],
          [AssistantJobExecution.State.queued, .running])
    func activeWorkPausesAutomaticPublicationWithoutRevokingIndependentProof(_ scenario: (Bool, AutomationPublicationMode),
                                                                         _ state: AssistantJobExecution.State) async throws {
        let (authored, mode) = scenario
        let harness = try makeHarness(assistantWorked: true, authored: authored, verifyDraftRecovery: { input, _, _ in
            .init(drafts: input.requestedDraftIDs.map { .init(draftID: $0, state: .uncertain, reason: "Reply B remains unverified") })
        })
        defer { harness.monitor.draftProofRecoveryCoordinator?.cancel(); harness.cleanUp() }
        harness.settings.automation.publicationMode = mode
        try await prepareIndependentPublicationReply(harness, authored: authored)
        let proofIDs = publicationProofIDs(harness)
        if authored { #expect(proofIDs.count == 1) }
        let job = try publicationWorker(harness, authored: authored, state: state)
        harness.settings.assistantHandoffs.append(job)

        try await harness.poll()

        #expect(harness.log("selected.log").isEmpty && harness.log("publish.log").isEmpty)
        if authored { #expect(publicationProofIDs(harness) == proofIDs) }
        let index = try #require(harness.settings.assistantHandoffs.firstIndex { $0.id == job.id })
        harness.settings.assistantHandoffs[index].execution?.state = .succeeded
        try await harness.poll()
        #expect(harness.log("selected.log").contains("/draft_notes/12/publish"))
        if authored {
            #expect(!harness.log("selected.log").contains("/draft_notes/13/publish"))
            #expect(publicationProofIDs(harness) == proofIDs)
        }
    }

    @Test(arguments: [false, true], [AutomationPublicationMode.all, .aiReplies])
    func workStartingDuringFinalReadsStopsTheAutomaticPublish(_ authored: Bool, _ mode: AutomationPublicationMode) async throws {
        let probe = ApprovalUserReadProbe()
        probe.armed = false
        let harness = try makeHarness(assistantWorked: true, authored: authored, duringAutomationCheck: { folder in
            guard probe.armed else { return }
            probe.armed = false
            folder.write("pause-selected-read", "yes")
        }, verifyDraftRecovery: { input, _, _ in
            .init(drafts: input.requestedDraftIDs.map { .init(draftID: $0, state: .uncertain, reason: "Reply B remains unverified") })
        })
        defer { harness.monitor.draftProofRecoveryCoordinator?.cancel(); harness.cleanUp() }
        harness.settings.automation.publicationMode = mode
        try await prepareIndependentPublicationReply(harness, authored: authored)
        let proofIDs = publicationProofIDs(harness)
        let job = try publicationWorker(harness, authored: authored, state: .running)
        probe.armed = true
        let polling = Task { try await harness.poll() }
        defer { try? harness.write("release-selected-read", "yes") }
        let deadline = ContinuousClock.now + .seconds(4)
        while !harness.gitlab.has("selected-read-entered"),
              ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(harness.gitlab.has("selected-read-entered"))
        harness.settings.assistantHandoffs.append(job)
        try harness.write("release-selected-read", "yes")
        try await polling.value

        #expect(harness.log("selected.log").isEmpty && harness.log("publish.log").isEmpty)
        if authored { #expect(publicationProofIDs(harness) == proofIDs) }
        let index = try #require(harness.settings.assistantHandoffs.firstIndex { $0.id == job.id })
        harness.settings.assistantHandoffs[index].execution?.state = .succeeded
        try await harness.poll()
        #expect(harness.log("selected.log").contains("/draft_notes/12/publish"))
    }

    @Test(arguments: ["account", "project", "iid", "host"])
    func unrelatedActiveWorkDoesNotBlockAutomaticPublication(_ difference: String) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publicationMode = .aiReplies
        try await prepareIndependentPublicationReply(harness, authored: false)
        harness.settings.assistantHandoffs.append(.init(id: UUID(), key: .init(assistant: .codex,
            work: .init(host: difference == "host" ? "other.example.org" : host,
                projectID: difference == "project" ? 99 : 1, iid: difference == "iid" ? 99 : 2),
            username: difference == "account" ? "other" : "me", workspace: "", access: .gitLabRead),
            title: "Other active work", prompt: "Fixture", createdAt: Date(), allowsPush: false,
            execution: .init(state: .running), workflow: .review))
        try await harness.poll()
        #expect(harness.log("selected.log").contains("/draft_notes/12/publish"))
    }

    @Test(arguments: [false, true])
    func activeWorkBlocksManualPublicationWithoutConfirmation(_ authored: Bool) async throws {
        let harness = try makeHarness(assistantWorked: true, authored: authored, verifyDraftRecovery: { input, _, _ in
            .init(drafts: input.requestedDraftIDs.map { .init(draftID: $0, state: .uncertain, reason: "Reply B remains unverified") })
        })
        defer { harness.monitor.draftProofRecoveryCoordinator?.cancel(); harness.cleanUp() }
        harness.settings.automation.publicationMode = .manual
        try await prepareIndependentPublicationReply(harness, authored: authored)
        let job = try publicationWorker(harness, authored: authored, state: .running)
        harness.settings.assistantHandoffs.append(job)
        await harness.monitor.publishDrafts(of: .init(projectID: 1, iid: 2))
        #expect(harness.log("publish.log").isEmpty && harness.log("selected.log").isEmpty)
        #expect(harness.monitor.confirmationStates[.init(projectID: 1, iid: 2)] == .workerActive)
        let index = try #require(harness.settings.assistantHandoffs.firstIndex { $0.id == job.id })
        harness.settings.assistantHandoffs[index].execution?.state = .succeeded
        await harness.monitor.publishDrafts(of: .init(projectID: 1, iid: 2))
        #expect(!harness.log("selected.log").isEmpty)
    }

    @Test func aVerifiedAuthorReplyIsEligibleAndPublishesWhileAnUnverifiedSiblingStaysPrivate() async throws {
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publicationMode = .aiReplies
        try harness.write("drafts.json", #"[{"id":11,"author_id":3,"note":"Unproven sibling","discussion_id":"abc"},{"id":12,"author_id":3,"note":"Verified sibling","discussion_id":"abc"}]"#)
        try harness.write("discussions.json", duoDiscussion)
        try harness.verifyFollowUpDrafts()
        let path = FollowUpVerificationStore.recordURL(kind: "follow-up-verifications",
            work: .init(host: host, projectID: 1, iid: 2), username: "me", in: harness.folder)
        var record = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
        record["drafts"] = (record["drafts"] as? [[String: Any]])?.filter { $0["id"] as? Int == 12 }
        try JSONSerialization.data(withJSONObject: record).write(to: path)
        try harness.assessFollowUpClaims(draftIDs: [12])
        try await harness.poll()
        let preview = try #require(harness.monitor.currentOpenItems.first)
        #expect(preview.awaitingRemoteVerification)
        #expect(preview.requiresDiscussionRecheck)
        #expect(preview.automaticDraftIDs == [12])
        try await harness.poll()
        #expect(harness.log("selected.log").contains("/draft_notes/12/publish"))
        #expect(!harness.log("selected.log").contains("/draft_notes/11/publish"))
        #expect(harness.monitor.currentOpenItems.first?.drafts.compactMap(\.id) == [11])
    }

    @Test func changedHeadAutomaticallyRechecksKnownDraftsAndPublishesOnlyValidAIReplies() async throws {
        var checkedHeads: [String] = []
        let harness = try makeHarness(assistantWorked: true, authored: true, verifyDraftRecovery: { input, _, _ in
            checkedHeads.append(input.snapshot.request.sha ?? "")
            return .init(drafts: input.requestedDraftIDs.map {
                .init(draftID: $0, state: $0 == 13 ? .uncertain : .valid,
                    reason: $0 == 13 ? "Missing current evidence" : "Verified current source and tests")
            })
        })
        defer { harness.cleanUp() }
        harness.settings.automation.publicationMode = .aiReplies
        try harness.write("drafts.json", #"[{"id":11,"author_id":3,"note":"Verified human reply","discussion_id":"human"},{"id":12,"author_id":3,"note":"Verified AI reply","discussion_id":"abc"},{"id":13,"author_id":3,"note":"Unverified AI reply","discussion_id":"abc"}]"#)
        try harness.write("discussions.json", #"[{"id":"abc","notes":[{"id":40,"author":{"id":8,"username":"GitLabDuo"},"body":"AI finding","system":false,"resolvable":true,"resolved":false}]},{"id":"human","notes":[{"id":41,"author":{"id":9,"username":"alice"},"body":"Human finding","system":false,"resolvable":true,"resolved":false}]}]"#)
        try harness.verifyFollowUpDrafts()
        let currentHead = String(repeating: "b", count: 40)
        for name in ["request.json", "authored.json"] {
            try harness.write(name, harness.log(name).replacingOccurrences(of: head, with: currentHead))
        }
        try harness.write("remote-head.txt", currentHead)
        try harness.write("remote-file-content.txt", "updated current source\n")
        for _ in 0..<4 {
            try await harness.poll()
            let deadline = ContinuousClock.now + .seconds(3)
            while harness.monitor.draftProofRecoveryCoordinator?.isChecking(work: .init(host: host, projectID: 1, iid: 2)) == true,
                  ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            if harness.log("selected.log").contains("/draft_notes/12/publish") { break }
        }
        #expect(!checkedHeads.isEmpty && checkedHeads.allSatisfy { $0 == currentHead })
        #expect(harness.log("selected.log").contains("/draft_notes/12/publish"))
        #expect(!harness.log("selected.log").contains("/draft_notes/11/publish"))
        #expect(!harness.log("selected.log").contains("/draft_notes/13/publish"))
        #expect(harness.log("publish.log").isEmpty)
        let remaining = try JSONDecoder().decode([GitLabDraftNote].self, from: Data(harness.log("drafts.json").utf8))
        #expect(Set(remaining.compactMap(\.id)) == [11, 13])
    }

    @Test func authorFollowUpPushOffBlocksEvenPreviouslyVerifiedDrafts() async throws {
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publishDraftsWithoutConfirmation = true
        try harness.write("discussions.json", duoDiscussion)
        try harness.write("drafts.json", authorReplyDraftJSON)
        try harness.verifyFollowUpDrafts()
        try harness.assessFollowUpClaims()
        harness.settings.automation.allowFollowUpPush = false
        try await harness.poll()
        try await harness.poll()
        #expect(harness.log("selected.log").isEmpty)
        #expect(harness.monitor.currentItems.first?.awaitingRemoteVerification == true)
        #expect(harness.monitor.currentItems.first?.draftCount == 2)
    }

    @Test func testedPushedCurrentHeadAllowsExactAuthorReplyDrafts() async throws {
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publishDraftsWithoutConfirmation = true
        try harness.write("discussions.json", duoDiscussion)
        try harness.write("drafts.json", authorReplyDraftJSON)
        try harness.verifyFollowUpDrafts()
        try harness.assessFollowUpClaims()
        try await harness.poll()
        try await harness.poll()
        #expect(harness.log("selected.log").split(separator: "\n").count == 2)
        #expect(harness.monitor.currentOpenItems.first?.draftCount == 0)
    }

    @Test func verifiedAuthorReplyPublishesWithoutPublishingAStandaloneRepairSummary() async throws {
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publishDraftsWithoutConfirmation = true
        let drafts = draftJSON.replacingOccurrences(of: "Handle nil here.", with: "Pipeline repair completed.")
        try harness.write("drafts.json", drafts)
        try harness.write("discussions.json", duoDiscussion)
        try harness.verifyFollowUpDrafts()
        try harness.assessFollowUpClaims()

        try await harness.poll()
        try await harness.poll()

        #expect(harness.log("selected.log").contains("/draft_notes/12/publish"))
        #expect(!harness.log("selected.log").contains("/draft_notes/11/publish"))
        #expect(harness.monitor.currentOpenItems.first?.drafts.map(\.id) == [11])
        #expect(harness.log("drafts.json").contains("Pipeline repair completed."))
    }

    @Test(arguments: [false, true], [false, true])
    func selfOnlyDraftsNeverEnterAutomaticProofRecoveryOrShowPublicationProofWarnings(_ prepares: Bool, _ sealed: Bool) async throws {
        var checks = 0
        let harness = try makeHarness(assistantWorked: true, authored: true, verifyDraftRecovery: { input, _, _ in
            checks += 1
            return .init(drafts: input.requestedDraftIDs.map {
                .init(draftID: $0, state: .invalid, reason: "Old report is stale")
            })
        })
        defer { harness.monitor.draftProofRecoveryCoordinator?.cancel(); harness.cleanUp() }
        harness.settings.automation.publishDraftsWithoutConfirmation = true
        harness.settings.automation.authorFeedback.isEnabled = prepares
        harness.settings.automation.workflowRules[.newDiscussion].mode = prepares ? .assistant : .off
        try harness.write("drafts.json", #"[{"id":12,"author_id":3,"note":"Repair report","discussion_id":"abc"}]"#)
        try harness.write("discussions.json", #"[{"id":"abc","notes":[{"id":40,"author":{"id":3,"username":"me"},"body":"Repair completed","system":false}]}]"#)
        if sealed { try harness.verifyFollowUpDrafts() }

        try await harness.poll()
        try await harness.poll()
        await harness.monitor.refreshPendingDrafts()

        #expect(checks == 0)
        #expect(harness.monitor.currentItems.first?.awaitingRemoteVerification == false)
        #expect(harness.monitor.currentItems.first?.draftCount == 1)
        #expect(harness.log("selected.log").isEmpty)
    }

    @Test func quickDraftReadRetiresTheProofWarningWhenTheIncomingCommentIsRemoved() async throws {
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publishDraftsWithoutConfirmation = true
        harness.settings.automation.allowFollowUpPush = false
        try harness.write("drafts.json", #"[{"id":12,"author_id":3,"note":"Repair report","discussion_id":"abc"}]"#)
        try harness.write("discussions.json", duoDiscussion)
        try await harness.poll()
        #expect(harness.monitor.currentItems.first?.awaitingRemoteVerification == true)
        try harness.write("discussions.json", #"[{"id":"abc","notes":[{"id":41,"author":{"id":3,"username":"me"},"body":"Repair completed","system":false}]}]"#)

        await harness.monitor.refreshPendingDrafts()

        #expect(harness.monitor.currentItems.first?.awaitingRemoteVerification == false)
        #expect(harness.monitor.currentItems.first?.incomingReplyDiscussionIDs == [])
        #expect(harness.monitor.currentItems.first?.draftCount == 1)
    }

    @Test func publicationProofWarningsUseSourceIDsWithoutRequiringADisplayUsername() async throws {
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publishDraftsWithoutConfirmation = true
        harness.settings.automation.allowFollowUpPush = false
        try harness.write("drafts.json", #"[{"id":12,"author_id":3,"note":"Fixed","discussion_id":"abc"}]"#)
        try harness.write("discussions.json", #"[{"id":"abc","notes":[{"id":40,"author":{"id":8},"body":"Fix the fallback","system":false}]}]"#)
        try await harness.poll()
        #expect(harness.monitor.currentItems.first?.awaitingRemoteVerification == true)

        await harness.monitor.refreshPendingDrafts()

        #expect(harness.monitor.currentItems.first?.awaitingRemoteVerification == true)
    }

    private func prepareSupersededFollowUpProofs(_ harness: Harness) throws -> UUID {
        harness.settings.automation.publicationMode = .aiReplies
        let pending = #"[{"id":11,"author_id":3,"note":"Earlier human reply","discussion_id":"human"},{"id":12,"author_id":3,"note":"Earlier AI reply","discussion_id":"abc"}]"#
        let newer = #"[{"id":21,"author_id":3,"note":"Latest AI reply","discussion_id":"new-ai"},{"id":22,"author_id":3,"note":"Latest human reply","discussion_id":"new-human"}]"#
        let discussions = #"[{"id":"abc","notes":[{"id":40,"author":{"id":8,"username":"GitLabDuo"},"body":"AI finding","system":false,"resolvable":true,"resolved":false}]},{"id":"human","notes":[{"id":41,"author":{"id":9,"username":"alice"},"body":"Human finding","system":false,"resolvable":true,"resolved":false}]},{"id":"new-ai","notes":[{"id":50,"author":{"id":8,"username":"GitLabDuo"},"body":"New source finding","system":false,"resolvable":true,"resolved":false}]},{"id":"new-human","notes":[{"id":51,"author":{"id":9,"username":"alice"},"body":"New reviewer finding","system":false,"resolvable":true,"resolved":false}]}]"#
        try harness.write("discussions.json", discussions)
        try harness.write("drafts.json", pending)
        try harness.verifyFollowUpDrafts()
        try harness.assessFollowUpClaims()
        let originalRun = try #require(harness.settings.assistantHandoffs.last?.id)
        let proofURL = harness.folder.appending(path: "follow-up-verifications/gitlab.example.org/1-2-me.json")
        let proof = try JSONDecoder().decode(FollowUpVerification.self, from: Data(contentsOf: proofURL))
        let archive = harness.folder.appending(path: "follow-up-verifications-archive/gitlab.example.org/1-2-me/\(proof.verificationID.uuidString).json")
        try FileManager.default.createDirectory(at: archive.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contentsOf: proofURL).write(to: archive)
        try harness.write("drafts.json", newer)
        try harness.verifyFollowUpDrafts()
        try harness.assessFollowUpClaims()
        let sent = try JSONDecoder().decode([GitLabDraftNote].self, from: Data(newer.utf8))
        ReviewVerdictStore.rememberDrafts(sent, host: host, projectID: 1, iid: 2, in: harness.folder.appending(path: "verdicts"))
        var published = try #require(JSONSerialization.jsonObject(with: Data(discussions.utf8)) as? [[String: Any]])
        for index in [2, 3] {
            var notes = try #require(published[index]["notes"] as? [[String: Any]])
            notes.append(["id": 50 + index, "author": ["id": 3, "username": "me"], "system": false,
                          "body": index == 2 ? "Latest AI reply" : "Latest human reply"])
            published[index]["notes"] = notes
        }
        try JSONSerialization.data(withJSONObject: published).store(in: harness.gitlab, as: "discussions.json")
        try harness.write("drafts.json", pending)
        return originalRun
    }

    @Test func laterSealedRepliesDoNotHideCurrentEarlierProofOrPublishHumanRepliesUnderAIOnly() async throws {
        var freshAssessments = 0
        let harness = try makeHarness(assistantWorked: true, authored: true, verifyDraftRecovery: { input, _, _ in
            freshAssessments += 1
            return .init(drafts: input.requestedDraftIDs.map {
                .init(draftID: $0, state: .valid, reason: "The earlier reply remains supported by current source and discussion evidence")
            })
        })
        defer { harness.monitor.draftProofRecoveryCoordinator?.cancel(); harness.cleanUp() }
        _ = try prepareSupersededFollowUpProofs(harness)
        harness.gitlab.beforeCommand = { call in
            if call.endpoint.hasSuffix("/draft_notes/12/publish") { #expect(freshAssessments == 1) }
        }
        try await harness.poll()
        let work = AssistantAutomationRunner.MergeRequestWork(host: host, projectID: 1, iid: 2)
        let settled = ContinuousClock.now + .seconds(3)
        while freshAssessments == 0 || harness.monitor.draftProofRecoveryCoordinator?.isChecking(work: work) == true,
              ContinuousClock.now < settled { try await Task.sleep(for: .milliseconds(10)) }
        try #require(freshAssessments == 1)
        try await harness.poll()
        #expect(harness.monitor.currentOpenItems.first?.requiresDiscussionRecheck == false)
        #expect(harness.monitor.currentOpenItems.first?.awaitingRemoteVerification == false)
        try await harness.poll()
        #expect(harness.log("selected.log").contains("/draft_notes/12/publish"))
        #expect(!harness.log("selected.log").contains("/draft_notes/11/publish"))
        #expect(harness.monitor.currentOpenItems.first?.drafts.compactMap(\.id) == [11])
        #expect(harness.monitor.currentOpenItems.first?.requiresDiscussionRecheck == false)
    }

    @Test(arguments: ["aiAssisted", "trustedAuthor", "uncertain", "proofPending", "noWorker"])
    func humanPostedSourcesAreAssessedWithoutAWorkerAndStayNeutralUntilClassificationFinishes(outcome: String) async throws {
        let probe = OriginProbe()
        defer { probe.finish(ai: false) }
        let harness = try makeHarness(assistantWorked: outcome != "noWorker", authored: true,
            assessAIOrigin: { _, notes, _, _, _, _, _ in await probe.assess(notes) })
        defer { harness.cleanUp() }
        harness.settings.automation.publicationMode = .aiReplies
        if outcome == "trustedAuthor" { harness.allowAuthor(9) }
        try harness.write("drafts.json", #"[{"id":12,"author_id":3,"note":"Verified fix","discussion_id":"human"}]"#)
        try harness.write("discussions.json", #"[{"id":"human","notes":[{"id":49,"author":{"id":9,"username":"alice"},"body":"A source comment posted by a human account.","system":false,"resolvable":true,"resolved":false}]}]"#)
        if outcome != "proofPending" && outcome != "noWorker" {
            try harness.verifyFollowUpDrafts()
            try harness.assessFollowUpClaims()
        }
        try await harness.poll(waitForAIOrigin: false)
        let deadline = ContinuousClock.now + .seconds(2)
        while probe.notes.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(probe.notes.compactMap(\.id) == [49])
        let pending = try #require(harness.monitor.currentOpenItems.first)
        #expect(pending.aiOriginChecking)
        let row = MergeRequestBoardSnapshot.Row(item: pending, latestJob: harness.settings.assistantHandoffs.last, intents: [])
        #expect(!row.needsAttention)
        #expect(MRHumanAction(row: row, assistantReady: true) == nil)
        #expect(harness.log("selected.log").isEmpty)
        probe.finish(ai: outcome != "uncertain")
        try await harness.poll()
        try await harness.poll()
        #expect(harness.monitor.currentOpenItems.first?.aiOriginChecking == false)
        if outcome == "trustedAuthor" {
            #expect(harness.log("selected.log").contains("/draft_notes/12/publish"))
        } else {
            #expect(harness.log("selected.log").isEmpty)
            #expect(harness.monitor.currentOpenItems.first?.draftCount == 1)
            if outcome == "aiAssisted" {
                let checked = try #require(harness.monitor.currentOpenItems.first)
                #expect(checked.aiReplyDecisions[12]?.map(\.id) == [49])
                #expect(checked.needsAttention)
            }
        }
    }

    @Test(arguments: ["unknownOrigin", "editedBody", "editedFeedback", "remoteContent"])
    func earlierProofStillNeedsItsOwnOriginExactDraftAndLiveEvidence(change: String) async throws {
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        let originalRun = try prepareSupersededFollowUpProofs(harness)
        if change == "unknownOrigin" { harness.settings.assistantHandoffs.removeAll { $0.id == originalRun } }
        if change == "editedBody" { try harness.write("drafts.json", harness.log("drafts.json").replacingOccurrences(of: "Earlier AI reply", with: "Changed claim")) }
        if change == "editedFeedback" { try harness.write("discussions.json", harness.log("discussions.json").replacingOccurrences(of: "AI finding", with: "A new expectation")) }
        if change == "remoteContent" { try harness.write("remote-file-content.txt", "Different remote source") }
        try await harness.poll()
        try await harness.poll()
        #expect(harness.log("selected.log").isEmpty)
        #expect(harness.monitor.currentOpenItems.first?.draftCount == 2)
    }

    @Test(arguments: ["content", "body", "head", "run", "duringProof"])
    func authorPublicationRejectsStaleOrMismatchedRemoteEvidence(change: String) async throws {
        let harness = try makeHarness(assistantWorked: true, authored: true)
        defer { harness.cleanUp() }
        harness.settings.automation.publishDraftsWithoutConfirmation = true
        try harness.write("discussions.json", duoDiscussion)
        try harness.write("drafts.json", authorReplyDraftJSON)
        try harness.verifyFollowUpDrafts()
        try harness.assessFollowUpClaims()
        if change == "content" { try harness.write("remote-file-content.txt", "old code") }
        if change == "duringProof" { try harness.write("edit-during-proof", "yes") }
        if change == "body" { try harness.write("drafts.json", authorReplyDraftJSON.replacingOccurrences(of: "Thanks, looks fixed.", with: "A different unsupported fix claim")) }
        if change == "head" { try harness.write("remote-head.txt", String(repeating: "b", count: 40)) }
        if change == "run" {
            var later = try #require(harness.settings.assistantHandoffs.last)
            later = .init(id: UUID(), key: later.key, title: "New unfinished run", prompt: "", createdAt: Date(), allowsPush: false, followUpPushAllowed: true)
            harness.settings.assistantHandoffs.append(later)
        }
        try await harness.poll()
        try await harness.poll()
        let sent = harness.log("selected.log")
        if change == "body" || change == "duringProof" {
            #expect(!sent.contains("/draft_notes/12/publish"))
        } else { #expect(sent.isEmpty) }
        #expect(harness.monitor.currentItems.first?.awaitingRemoteVerification == true)
    }

    @Test(arguments: [false, true], [false, true])
    func enablingAutomaticPublicationResumesUsingTheEffectiveMRPolicy(overrideGlobal: Bool, otherThreadPermission: Bool) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        let target = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: 2)
        harness.settings.autoPublishOptOuts.insert(target)
        harness.settings.automation.publicationMode = overrideGlobal ? .manual : .aiReplies
        harness.settings.automation.publishOtherReviewThreadReplies = otherThreadPermission
        try harness.write("drafts.json", draftJSON)
        try harness.write("discussions.json", duoDiscussion)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        try await harness.poll()
        #expect(harness.log("selected.log").isEmpty && harness.log("publish.log").isEmpty)
        #expect(harness.monitor.currentItems.first?.drafts.count == 2)

        harness.settings.setActionPreference(overrideGlobal ? .on : .default, for: .commentPublication, target: target)
        harness.settings.save()
        await harness.monitor.resumeAutomaticAction(.commentPublication, for: target)
        let sent = harness.log("selected.log")
        #expect(sent.contains("/draft_notes/11/publish") == overrideGlobal)
        #expect(sent.contains("/draft_notes/12/publish") == otherThreadPermission)
        #expect(harness.log("publish.log").isEmpty)
        let expectedRemaining = [11, 12].filter { !sent.contains("/draft_notes/\($0)/publish") }
        #expect((harness.monitor.currentItems.first?.drafts.compactMap(\.id) ?? []) == expectedRemaining)
    }

    @Test(arguments: [false, true])
    func enablingAutomaticApprovalRechecksAndApprovesWithoutAnotherPoll(overrideGlobal: Bool) async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        let target = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: 2)
        harness.settings.autoApproveOptOuts.insert(target)
        if overrideGlobal { harness.settings.automation.autoApproveEnabled = false }
        try harness.recordVerdict("no_objections", head: head)
        try await harness.poll()
        #expect(harness.monitor.currentItems.first?.canApprove == true)
        harness.settings.setActionPreference(overrideGlobal ? .on : .default, for: .approval, target: target)
        harness.settings.save()
        await harness.monitor.resumeAutomaticAction(.approval, for: target)
        #expect(harness.log("approve.log").contains("sha=\(head)"))
        #expect(harness.monitor.currentItems.first?.canApprove != true)
    }

    @Test func automaticPublicationOptOutDuringFinalAsyncChecksStopsOnlyTheWrite() async throws {
        var settings: SettingsManager?
        let target = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: 2)
        let harness = try makeHarness(assistantWorked: true, duringAutomationCheck: { _ in
            settings?.autoPublishOptOuts.insert(target)
        })
        defer { harness.cleanUp() }
        settings = harness.settings
        harness.settings.automation.publishDraftsWithoutConfirmation = true
        try harness.write("drafts.json", draftJSON)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        try await harness.poll()
        #expect(harness.settings.autoPublishOptOuts.contains(target))
        #expect(harness.log("selected.log").isEmpty && harness.log("publish.log").isEmpty)
        #expect(harness.monitor.currentItems.first?.drafts.count == 2)
        #expect(harness.settings.automation.publishDraftsWithoutConfirmation)
    }

    @Test func restoringAutoDuringARefreshWaitsForFreshSelectiveCompletionAndDoesNotDuplicateWrites() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        let target = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: 2)
        try harness.write("drafts.json", draftJSON)
        try harness.write("discussions.json", duoDiscussion)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        try harness.write("pause-user-check", "yes")
        defer { try? harness.write("release-user-check", "") }
        let polling = Task { try await harness.poll() }
        let deadline = ContinuousClock.now + .seconds(5)
        while harness.log("user-check.log").isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(!harness.log("user-check.log").isEmpty)
        harness.settings.autoPublishOptOuts.insert(target)
        harness.settings.autoPublishOptOuts.remove(target)
        var startedResumes = 0
        let first = Task { @MainActor in startedResumes += 1; await harness.monitor.resumeAutomaticAction(.commentPublication, for: target) }
        let second = Task { @MainActor in startedResumes += 1; await harness.monitor.resumeAutomaticAction(.commentPublication, for: target) }
        let resumeDeadline = ContinuousClock.now + .seconds(5)
        while startedResumes < 2, ContinuousClock.now < resumeDeadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(startedResumes == 2)
        #expect(harness.monitor.isLoading && harness.log("selected.log").isEmpty)
        try harness.write("release-user-check", "")
        _ = await (first.value, second.value)
        #expect(harness.log("selected.log").split(separator: "\n").count == 1)
        #expect(harness.log("selected.log").contains("/draft_notes/12/publish"))
        #expect(harness.log("publish.log").isEmpty)
        try await polling.value
    }

    @Test func optedOutApprovalWaitsForAutomaticReadinessButKeepsDeliberateManualApproval() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.autoApproveOptOuts.insert(.init(host: host, username: "me", projectID: 1, iid: 2))
        try harness.write("discussions.json", othersThread)
        try harness.recordVerdict("no_objections", head: head)
        try await harness.poll()
        #expect(!harness.monitor.currentItems.contains { $0.id == .init(projectID: 1, iid: 2) && $0.needsAttention })
        #expect(harness.monitor.currentOpenItems.first?.canApprove == true)
        await harness.monitor.approve(.init(projectID: 1, iid: 2))
        #expect(harness.log("approve.log").contains("sha=\(head)"))
    }

    @Test func publicationOptOutDoesNotRestrictExplicitManualPublication() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.autoPublishOptOuts.insert(.init(host: host, username: "me", projectID: 1, iid: 2))
        try harness.write("drafts.json", draftJSON)
        try harness.recordVerdict("objections", head: head)
        try await harness.poll()
        await harness.monitor.publishDrafts(of: .init(projectID: 1, iid: 2))
        #expect(harness.log("publish.log").isEmpty && !harness.log("selected.log").isEmpty)
        #expect(harness.monitor.currentItems.first?.drafts.isEmpty != false)
    }

    @Test func restoringPublicationRechecksItsOwnStaleProofAndAutomaticallyPublishesOnlyTheEligibleAIReply() async throws {
        var verifiedHeads: [String] = []
        let harness = try makeHarness(assistantWorked: true, authored: true, verifyDraftRecovery: { input, _, _ in
            verifiedHeads.append(input.snapshot.request.sha ?? "")
            return .init(drafts: input.requestedDraftIDs.map {
                .init(draftID: $0, state: .valid, reason: "Verified this reply against the current source")
            })
        })
        defer { harness.monitor.draftProofRecoveryCoordinator?.cancel(); harness.cleanUp() }
        let target = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: 2)
        harness.settings.automation.publicationMode = .aiReplies
        harness.settings.automation.allowFollowUpPush = true
        harness.settings.autoPublishOptOuts.insert(target)
        try harness.write("drafts.json", draftJSON)
        try harness.write("discussions.json", duoDiscussion)
        try harness.verifyFollowUpDrafts()
        try harness.assessFollowUpClaims(draftIDs: [12])
        try await harness.poll()
        try await harness.poll()
        #expect(verifiedHeads.isEmpty && harness.log("selected.log").isEmpty)

        let currentHead = String(repeating: "b", count: 40)
        for file in ["request.json", "authored.json"] {
            try harness.write(file, harness.log(file).replacingOccurrences(of: head, with: currentHead))
        }
        try harness.write("remote-head.txt", currentHead)
        try harness.write("remote-file-content.txt", "verified updated source\n")
        harness.settings.autoPublishOptOuts.remove(target)
        harness.settings.save()

        await harness.monitor.resumeAutomaticAction(.commentPublication, for: target)
        let deadline = ContinuousClock.now + .seconds(5)
        while (!harness.log("selected.log").contains("/draft_notes/12/publish")
                || harness.monitor.currentOpenItems.first?.drafts.map(\.id) != [11]
                || harness.monitor.isLoading), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(verifiedHeads == [currentHead])
        #expect(harness.log("selected.log").contains("/draft_notes/12/publish"))
        #expect(!harness.log("selected.log").contains("/draft_notes/11/publish"))
        #expect(harness.log("publish.log").isEmpty)
        #expect(harness.monitor.currentOpenItems.first?.drafts.map(\.id) == [11])
    }

    @Test func restoringApprovalForOneMRDoesNotStartAnotherMRsDraftRecoveryOrRepair() async throws {
        var assessedMRs: [Int] = []
        var repairedMRs: [Int] = []
        let harness = try makeHarness(assistantWorked: true, authored: true, verifyDraftRecovery: { input, _, _ in
            assessedMRs.append(input.snapshot.request.iid)
            return .init(drafts: input.requestedDraftIDs.map {
                .init(draftID: $0, state: .uncertain, reason: "This reply needs a separate correction")
            })
        })
        defer { harness.monitor.draftProofRecoveryCoordinator?.cancel(); harness.cleanUp() }
        let approvalTarget = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: 3)
        harness.settings.autoApproveOptOuts.insert(approvalTarget)
        var reviewerMR = try #require(JSONSerialization.jsonObject(with: Data(harness.log("request.json").utf8)) as? [String: Any])
        reviewerMR["iid"] = 3
        reviewerMR["author"] = ["id": 9, "username": "alice", "name": "Alice"]
        reviewerMR["web_url"] = "https://gitlab.example.org/g/p/-/merge_requests/3"
        let reviewerJSON = String(decoding: try JSONSerialization.data(withJSONObject: reviewerMR), as: UTF8.self)
        try harness.write("reviewing.json", "[" + reviewerJSON + "]")
        try harness.write("request-3.json", reviewerJSON)
        let originalHandler = try #require(harness.gitlab.handler)
        harness.gitlab.handler = { request in
            switch request.endpoint {
            case "/projects/1/merge_requests/3": return try harness.gitlab.response("request-3.json")
            case let path where path.hasPrefix("/projects/1/merge_requests/3/draft_notes") || path.hasPrefix("/projects/1/merge_requests/3/discussions"):
                return InMemoryGitLab.output("[]")
            default: return try await originalHandler(request)
            }
        }
        let review = AssistantAutomationRunner.Handoff(id: UUID(),
            key: .init(assistant: .codex, work: .init(host: host, projectID: 1, iid: 3), username: "me", workspace: "", access: .gitLabRead),
            title: "Completed review", prompt: "", createdAt: Date(), allowsPush: false,
            execution: .init(state: .succeeded), workflow: .review, expectedHeadSHA: head)
        harness.settings.assistantHandoffs.append(review)
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(reviewerJSON.utf8))
        let verdict = ReviewVerdict(version: 1, host: host, projectID: 1, iid: 3, headSHA: head,
            verdict: try #require(ReviewVerdict.Kind(rawValue: "no_objections")),
            discussionFingerprint: ReviewVerdict.fingerprint([]), username: "me", userID: 3, runID: review.id,
            semanticContextFingerprint: request.semanticContextFingerprint)
        try AssistantJobJournal.saveWithLoadedKey(.init(result: .init(status: .succeeded, summary: "Reviewed"), output: ""),
            for: review, reviewVerdict: verdict, reviewDrafts: [], reviewTarget: ReviewTargetBinding(request))
        let verdictURL = harness.folder.appending(path: "verdicts/gitlab.example.org/1-3.json")
        try FileManager.default.createDirectory(at: verdictURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(verdict).write(to: verdictURL)
        try await harness.poll()
        #expect(harness.monitor.currentOpenItems.first { $0.id.iid == 3 }?.canApprove == true)

        // MR !2 becomes independently eligible for a recovery after the last normal poll.
        harness.settings.automation.allowFollowUpPush = true
        harness.settings.automation.authorFeedback.isEnabled = true
        try harness.write("drafts.json", #"[{"id":12,"author_id":3,"note":"Unsupported prepared reply","discussion_id":"abc"}]"#)
        try harness.write("discussions.json", duoDiscussion)
        try harness.verifyFollowUpDrafts()
        let newHead = String(repeating: "b", count: 40)
        for file in ["request.json", "authored.json"] {
            try harness.write(file, harness.log(file).replacingOccurrences(of: head, with: newHead))
        }
        try harness.write("remote-head.txt", newHead)
        harness.monitor.draftProofRecoveryCoordinator?.onChange = nil
        harness.monitor.draftProofRecoveryCoordinator?.onNeedsRepair = { snapshot, _, _ in
            repairedMRs.append(snapshot.request.iid)
            // Hold the first repair attempt so a capacity-style nil result cannot
            // be retried by another refresh before this assertion observes it.
            try await harness.gitlab.waitFor("release-repair")
            return nil
        }
        defer { harness.gitlab.write("release-repair") }
        harness.settings.autoApproveOptOuts.remove(approvalTarget)
        harness.settings.save()

        await harness.monitor.resumeAutomaticAction(.approval, for: approvalTarget)
        let unrelatedWork = AssistantAutomationRunner.MergeRequestWork(host: host, projectID: 1, iid: 2)
        let deadline = ContinuousClock.now + .seconds(5)
        while harness.monitor.draftProofRecoveryCoordinator?.isChecking(work: unrelatedWork) == true,
              ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }

        #expect(harness.log("approve.log").contains("/merge_requests/3/approve"))
        #expect(assessedMRs.isEmpty && repairedMRs.isEmpty)
        #expect(harness.log("selected.log").isEmpty && harness.log("publish.log").isEmpty)

        // Normal monitoring still owns and can start the independent recovery.
        try await harness.poll()
        let normalDeadline = ContinuousClock.now + .seconds(5)
        while repairedMRs.isEmpty,
              ContinuousClock.now < normalDeadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(assessedMRs == [2])
        #expect(repairedMRs == [2])
        #expect(harness.monitor.draftProofRecoveryCoordinator?.isChecking(work: unrelatedWork) == true)
    }

    @Test func approvalRechecksTheLiveGitLabAccountBeforePosting() async throws {
        let harness = try makeHarness(assistantWorked: true)
        defer { harness.cleanUp() }
        harness.settings.automation.autoApproveEnabled = false
        try harness.recordVerdict("no_objections", head: head)
        try await harness.poll()
        let item = try #require(harness.monitor.currentItems.first)
        #expect(item.canApprove)
        try harness.write("live-user.json", #"{"id":9,"username":"other"}"#)
        await harness.monitor.approve(item.id)
        #expect(harness.log("approve.log").isEmpty)
        #expect(harness.monitor.confirmationStates[item.id] == .failed)
    }

}

private final class PendingDraftObservationChanges: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func record() { lock.withLock { value += 1 } }
}
