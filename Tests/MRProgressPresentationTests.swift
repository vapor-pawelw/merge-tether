import AppKit
import Foundation
import MergeTetherRemote
import SwiftUI
import Testing
@testable import MergeTether

@MainActor
struct MRProgressPresentationTests {
    @Test(arguments: ["drafts", "manualPublishing", "approval", "unverified", "held", "authored"])
    func theReviewDecisionAndItsControlShareOneBoardHeadline(_ scenario: String) throws {
        let request = try MRDependencyPresentationTests().request(2, project: 1)
        let authored = scenario == "authored"
        var item = MergeRequestAttentionMonitor.Item(id: request.mergeRequestID, title: request.title,
            url: request.webURL, mergeRequest: request, isAuthored: authored)
        if scenario == "approval" {
            item.approvalObservation = .checked(manualVerdictPermitsApproval: true, automaticGatePassed: false,
                awaitsDiscussionReadiness: false)
        } else {
            item.drafts = attentionFixtureDrafts(2)
            item.requiresDiscussionRecheck = scenario == "unverified"
        }
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [],
            attentionPresentation: .init(evidence: item, humanActionRequired: true))
        let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: !authored, assistantReady: true,
            timelinePolicy: .init(enabled: true, approval: scenario != "manualPublishing"))
        let phone = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "me@host"),
            model: model, decisionHoldsWork: scenario == "held")
        #expect(phone.needsAttention == true)
        if scenario == "held" || authored {
            #expect(phone.presentation?.reviewSummary == nil)
            #expect((phone.presentation?.steps != nil) == authored)
            return
        }
        let summary = try #require(phone.presentation?.reviewSummary)
        #expect(summary == model.boardFocus().summary)
        #expect(summary.kind == .action)
        #expect(phone.presentation?.steps == nil)
        #expect(phone.presentation?.pendingDrafts == nil)
        #expect(phone.boardStatus == nil && phone.boardNextStep == nil)
        #expect(phone.detail == model.message)
        switch scenario {
        case "approval":
            #expect(summary.title == "Ready for your approval")
            #expect(phone.primaryCTA?.title == "Approve…")
            #expect(phone.primaryCTA?.destination == .actions)
            #expect(phone.primaryCTA?.actionID == nil)
        case "unverified":
            #expect(summary.title == "2 comments need verification")
            #expect(phone.primaryCTA?.destination == .drafts)
            #expect(!phone.actions.contains { $0.kind == .publish })
        default:
            #expect(summary.title == "2 drafts need your decision")
            #expect(summary.context == (scenario == "drafts" ? "Publish or discard them before auto-approval." : nil))
            #expect(phone.primaryCTA?.title == "Review drafts")
            #expect(phone.primaryCTA?.destination == .drafts)
            #expect(phone.primaryCTA?.actionID == nil)
            #expect(phone.actions.contains { $0.kind == .publish })
        }
    }

    @Test(arguments: ["review", "conflict", "priorFailure", "oldCommit", "assigned"])
    func theTimelineDescribesOnlyTheActionAvailableForThisRevision(_ scenario: String) throws {
        let request = try MRDependencyPresentationTests().request(2, project: 1)
        let conflict = scenario == "conflict" || scenario == "oldCommit"
        var item = MergeRequestAttentionMonitor.Item(id: request.mergeRequestID, title: request.title,
            url: request.webURL, mergeRequest: request, isAuthored: conflict)
        if conflict { item.catalogIssues = [.conflict] }
        let intent = MRTodoIntent(id: UUID(), target: .init(host: "gitlab.example.test", username: "me", projectID: 1, iid: 2),
            kind: conflict ? .conflict : .review, state: scenario == "priorFailure" ? .failed : .pending,
            todoIDs: [], noteIDs: [], sourceEvents: [], request: request,
            headSHA: scenario == "oldCommit" ? "older" : try #require(request.sha), updatedAt: .now)
        let assigned = scenario == "assigned"
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: assigned ? [] : [intent],
            attentionPresentation: .init(evidence: item, humanActionRequired: !assigned),
            newReviewAssignedAt: assigned ? .now : nil, waitsForReviewStart: assigned)
        let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: !conflict, assistantReady: true)
        switch scenario {
        case "review": #expect(model.stepChain?.labels == ["Code review", "Check result"])
        case "assigned": #expect(model.stepChain?.labels == ["Review requested", "Code review", "Check result"])
        case "conflict": #expect(model.stepChain?.labels == ["Merge conflict", "Resolve conflicts", "Verify changes"])
        default: #expect(model.stepChain == nil)
        }
        #expect(!model.working)
        #expect(model.humanAction?.retryIntent?.id == (assigned ? nil : intent.id))
    }

    @Test(arguments: ["manual", "multiple", "unavailable", "setup", "deferred"])
    func manualReviewExplainsTheTriggerWithoutClaimingWork(_ scenario: String) throws {
        let request = try MRDependencyPresentationTests().request(2, project: 1, draft: scenario == "deferred")
        var item = MergeRequestAttentionMonitor.Item(id: request.mergeRequestID, title: request.title,
            url: request.webURL, mergeRequest: request)
        item.reviewingAssessment = .init(progress: .needsReview, reasons: scenario == "multiple"
            ? [.headChanged, .authorReplied] : scenario == "unavailable" ? [.noVerifiedReview] : [.headChanged])
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [],
            attentionPresentation: .init(evidence: item, humanActionRequired: false))
        let context = ReviewingContext(row: row, assistantReady: scenario != "setup")
        let model = MRCardPresentation(row: row, reviewingContext: context, allowsRemoval: true,
            assistantReady: scenario != "setup")
        let phone = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "me@host"), model: model)
        #expect(!model.working)
        if scenario == "setup" || scenario == "deferred" {
            #expect(model.stepChain == nil)
            return
        }
        #expect(model.boardPrimary == .workflow)
        #expect(model.stepChain?.labels == (scenario == "unavailable"
            ? ["Code review", "Check result"] : ["New commit", "Code review", "Check result"]))
        #expect(phone.presentation?.steps == nil)
        #expect(phone.presentation?.reviewSummary?.title == "Review required")
        #expect(phone.presentation?.reviewSummary?.context == model.reviewActionReason)
        #expect(phone.primaryCTA?.destination == .actions)
        #expect(phone.boardStatus == nil && phone.boardNextStep == nil)
        #expect(phone.visibleNextStep == model.reviewActionReason)
    }

    @Test(arguments: ["handoff", "conflict", "both", "manual", "unavailable", "failed", "uncertain"])
    func onlyUnambiguousMineDecisionsReplaceAttention(_ scenario: String) throws {
        let request = try MRDependencyPresentationTests().request(2, project: 1)
        var item = MergeRequestAttentionMonitor.Item(id: request.mergeRequestID, title: request.title,
            url: request.webURL, mergeRequest: request, isAuthored: true)
        let expected: [String]?
        switch scenario {
        case "handoff":
            item.catalogIssues = [.failedPipeline]
            item.pipelineHandoffPending = true
            expected = ["CI failed", "Confirm handoff", "Investigate CI"]
        case "conflict", "both":
            item.catalogIssues = scenario == "both" ? [.conflict, .failedPipeline] : [.conflict]
            expected = scenario == "both" ? nil : ["Merge conflict", "Review issue"]
        default:
            item.reReviewFeedbackChecked = true
            item.reReviewReadiness = scenario == "manual" ? .manual : scenario == "unavailable"
                ? .unavailable : scenario == "failed" ? .failed : .uncertain([])
            expected = scenario == "manual" ? ["Feedback checked", "Confirm readiness", "Request re-review"] : nil
        }
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [],
            attentionPresentation: .init(evidence: item, humanActionRequired: true))
        let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: false, assistantReady: true)
        let card = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "me@host"), model: model)
        #expect(model.stepChain?.labels == expected)
        #expect(card.presentation?.steps == expected)
        #expect(!card.detail.isEmpty && card.detail == model.message)
        #expect(model.boardPrimary == .workflow)
        if expected != nil {
            #expect(model.stepChain?.style.replaces.contains(.attention) == true)
            #expect(card.presentation?.boardChips.isEmpty == true)
            let chips = model.chips(for: model.stepChain?.style)
            #expect(chips.isEmpty)
        }
        if scenario == "both" { #expect(card.presentation?.boardChips.count == 2) }
    }

    @Test(arguments: ["drafts", "unchecked", "manual", "unsafe", "checking", "failed"])
    func aLiveCardRespectsTheMRScopeEvenWhenItsBoardGroupIsUnchanged(_ stage: String) throws {
        let suite = "TimelineScope.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        settings.automation.applyPreset(.full, for: .codex)
        settings.boardGrouping = .drafts
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        let host = "gitlab.example.test"
        let glab = gitlab.service(host: host, username: "me")
        glab.authStatus = .authenticated
        settings.gitLabEnabled = true
        settings.glabPath = glab.glabPath
        settings.resolvedHost = host
        let monitor = TodoMonitorService(settings: settings, glab: glab, managed: true)
        defer { monitor.stopTimer() }
        try #require(glab.confirmAuthenticatedAccount(.init(host: host, username: "me", userID: 3),
            revision: glab.accountRevision))
        let account = try #require(glab.boardAccount)
        settings.boardSourcesByAccount[account.id] = .all
        let request = try MRDependencyPresentationTests().request(2, project: 1)
        var item = MergeRequestAttentionMonitor.Item(id: request.mergeRequestID, title: request.title,
            url: request.webURL, drafts: attentionFixtureDrafts(2), mergeRequest: request)
        item.requiresDiscussionRecheck = stage != "drafts"
        item.draftProofRecoveryChecking = stage == "checking"
        if stage == "failed" { item.draftProofRecoveryFailure = "Unable to confirm draft ownership" }
        if stage == "unsafe" { item.drafts = [item.drafts[0].replacingBody("/resolve")] }
        let job = AssistantAutomationRunner.Handoff(id: UUID(), key: .init(assistant: .codex,
            work: .init(host: host, projectID: 1, iid: 2), username: "me", workspace: "",
            access: .gitLabRead), title: "Review", prompt: "", createdAt: .now, allowsPush: false,
            execution: .init(state: .succeeded), mergeRequestURL: request.webURL, workflow: .review,
            expectedHeadSHA: request.sha)
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: stage == "drafts" ? nil : job, intents: [],
            attentionPresentation: .init(evidence: item, humanActionRequired: true))
        let target = try #require(monitor.scopeTarget(projectID: 1, iid: 2, url: request.webURL))
        settings.automation.scope[target] = .active
        settings.setActionPreference(stage == "manual" ? .off : .on, for: .commentPublication, target: target)
        let active = MRCardPresentation(row: row, monitor: monitor, allowsRemoval: true)
        if stage != "drafts" {
            #expect(active.confirmationOffers.publishableDraftIDs.isEmpty)
            #expect(active.stepChain?.style.titleIncludesStatus == true)
            let pending = active.pendingDrafts(for: active.stepChain?.style)
            #expect(pending == nil)
        }
        switch stage {
        case "drafts": #expect(active.stepChain?.labels == ["Review 2 drafts", "Check discussions"])
        case "unchecked":
            #expect(active.stepChain?.labels == ["Code review", "2 comments need verification", "Auto-publish if eligible"])
            #expect(active.stepChain?.style.badge == "Needs verification")
            #expect(active.humanAction?.action == .reviewDrafts)
        case "manual": #expect(active.stepChain?.labels == ["Code review", "2 comments need verification"])
        case "unsafe": #expect(active.stepChain?.labels == ["Code review", "1 comment needs verification"])
        case "checking":
            #expect(active.stepChain?.labels == ["Code review", "Verifying 2 comments", "Auto-publish if eligible"])
            #expect(active.stepChain?.style.phase == .active)
            #expect(active.stepChain?.style.badge == "Verifying")
            #expect(active.stepChain?.style.info(at: 1, count: 3)?.explanation == String(localized: .AutomationTimeline.verificationScope))
            #expect(active.stepChain?.style.info(at: 2, count: 3)?.explanation == String(localized: .AutomationTimeline.publicationChecks))
        case "failed":
            #expect(active.stepChain?.labels == ["Code review", "Verification failed for 2 comments", "Retry verification"])
            #expect(active.stepChain?.style.phase == .failed)
            #expect(active.stepChain?.style.badge == "Check failed")
            #expect(active.humanAction?.action == .retryDraftVerification)
            let covered = active.explainedBlockers(active.stepChain?.style)
            #expect(covered.contains(.prerequisite(.commentReview)))
        default: Issue.record("Unknown stage")
        }
        settings.automation.scope[target] = .paused
        let paused = MRCardPresentation(row: row, monitor: monitor, allowsRemoval: true)
        #expect(paused.stepChain == nil)
        #expect(paused.humanAction?.kind == active.humanAction?.kind)
        #expect(gitlab.requests.isEmpty)
    }

    @Test(arguments: ["changed", "failed", "rejected", "unavailable"])
    func specificVerificationWarningsStayVisible(_ reason: String) throws {
        let request = try MRDependencyPresentationTests().request(2, project: 1)
        var item = MergeRequestAttentionMonitor.Item(id: request.mergeRequestID, title: request.title,
            url: request.webURL, drafts: attentionFixtureDrafts(1), requiresDiscussionRecheck: true, mergeRequest: request)
        if reason == "rejected" {
            item.draftProofRecoveryFailure = "Unexpected file"
            item.draftProofRecoverySummary = "A reply references the wrong revision."
        }
        if reason == "unavailable" {
            item.draftProofRecoveryFailure = "Service unavailable"
            item.draftProofRecoveryReadFailure = true
        }
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [],
            attentionPresentation: .init(evidence: item, humanActionRequired: true))
        let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: true, assistantReady: true,
            confirmationState: reason == "changed" ? .changed : reason == "failed" ? .failed : nil)
        #expect(model.stepChain == nil)
        #expect(!model.message.isEmpty)
        #expect(model.confirmationOffers.publishableDraftIDs.isEmpty)
    }

    @Test(arguments: [0, 1])
    func currentStepStaysCenteredWithOrWithoutAPreviousEvent(_ current: Int) {
        let layout = MRCardTimeline.Columns(current: current, minimumWidth: 276)
        let focus = layout.column(current, in: 300)
        #expect(focus.x + focus.width / 2 == 150)
        #expect(focus.width == 156)
        let next = layout.column(current + 1, in: 300)
        #expect(next.x == focus.x + focus.width)
        #expect(next.x + next.width == 300)
        if current == 1 {
            let previous = layout.column(0, in: 300)
            #expect(previous.x == 0)
            #expect(previous.width == focus.x)
        }
    }

    @Test(arguments: [
        (["Code review", "4 comments need verification", "Auto-publish if eligible"],
         RemoteCardStepStyle(phase: .action, badge: "Needs verification", replaces: [.attention],
                             needsVerification: true, titleIncludesStatus: true)),
        (["Twoje zatwierdzenie", "Czekam na pozostałe zatwierdzenia"],
         RemoteCardStepStyle(phase: .waiting, badge: "Oczekiwanie", replaces: [.status], titleIncludesStatus: true))
    ])
    func longSideLabelsFitAtTheMinimumRowWidth(_ steps: [String], _ style: RemoteCardStepStyle) {
        let view = MRCardTimeline(steps: steps, current: 1, style: style, startedAt: nil)
        func height(_ width: CGFloat) -> CGFloat {
            NSHostingView(rootView: view.frame(width: width)).fittingSize.height
        }
        #expect(height(276) == height(340))
        #expect(height(306) == height(340))
    }

    @Test func findingExcerptsKeepFreeFormCommentsAndBoundLongProblemDescriptions() throws {
        typealias Block = MergeRequestAttentionMonitor.ApprovalFindingBlock
        let freeForm = "Check **both** conditions.\n**Problem:** The retry may fail."
        #expect(Block.excerpt(from: "\n\(freeForm)\n\n\(SafeMarkdown.publishAllOnlyMarker)") == freeForm)
        #expect(Block.excerpt(from: " \n \(SafeMarkdown.publishAllOnlyMarker)") == nil)
        #expect(Block.excerpt(from: "**Problem**: First line\nSecond line\n\n**Evidence:** Logs") == "First line\nSecond line")
        let long = String(repeating: "Another attempt. ", count: 48)
        let excerpt = try #require(Block.excerpt(from: "**Impact:** \(long)\n**Problem:**\nA retry failed. \(long)"))
        #expect(excerpt.hasPrefix("A retry failed."))
        #expect(excerpt.count == 512 && excerpt.hasSuffix("…"))
    }

    @Test func quotedFindingsShowInlineFormattingWithoutAddingTapTargets() throws {
        let markdown = "**Retry** `submit()`. [See details](https://example.test) ![test](https://example.test/image)"
        let finding = RemoteReviewSummary(kind: .blocker, title: "Finding", detail: markdown, detailIsQuote: true, noteID: 42)
        let text = try #require(finding.renderedQuote)
        #expect(String(text.characters).hasPrefix("Retry submit(). See details"))
        #expect(text.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        #expect(text.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true })
        #expect(text.runs.allSatisfy { $0.link == nil && $0.imageURL == nil })
        let count = RemoteReviewSummary(kind: .blocker, title: "Discussions", detail: "1 open thread", noteID: 42)
        #expect(count.renderedQuote == nil)
    }

    @Test(arguments: [
        ("https://gitlab.example.test/p/repo/-/merge_requests/2", "note_42", CGFloat(440)),
        ("https://github.example.test/p/repo/pull/2", "discussion_r42", CGFloat(266))
    ])
    func theFindingQuoteOpensItsCommentSeparatelyFromTheBrowserLink(source: String, fragment: String, width: CGFloat) throws {
        let url = try #require(URL(string: source))
        let id = url.requestProvider == .gitHub ? try #require(GitHubCommentKind.inline.noteID(42)) : 42
        let summary = RemoteReviewSummary(kind: .blocker, title: "Alexandra Kowalska’s finding blocks auto-approval",
                                          detail: "Check **both** requests.", detailIsQuote: true, noteID: id)
        var opened: [URL] = []
        var comments: [Int] = []
        let view = MRReviewSummaryView(summary: summary, requestURL: url, onOpenQuote: { comments.append($0) }) { EmptyView() }
            .frame(width: width)
            .boardCardInteraction(title: "Card", repositoryPath: "p/repo", gitLabURL: url) {
                Issue.record("The card opened the overview instead of the quoted comment")
            }
            .environment(\.accessibilityEnabled, true)
            .environment(\.openURL, OpenURLAction { opened.append($0); return .handled })
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: .init(origin: .zero, size: host.fittingSize),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        func element(_ x: CGFloat, _ y: CGFloat) throws -> AnyObject {
            let point = window.convertPoint(toScreen: host.convert(.init(x: x, y: y), to: nil))
            return try #require(host.accessibilityHitTest(point) as AnyObject?)
        }
        let quote = try element(45, host.bounds.height - 12)
        try #require(quote.accessibilityRole?() == .button)
        #expect(quote.accessibilityLabel?() == "Check both requests.")
        try #require(quote.accessibilityPerformPress?() == true)
        #expect(comments == [id])
        #expect(opened.isEmpty)
        let icon = NSHostingView(rootView: BoardCardActionIcon(systemName: "arrow.up.right.square")).fittingSize
        let link = try element(host.bounds.width - icon.width / 2, icon.height / 2)
        #expect(link.accessibilityRole?() == .link)
        #expect(link.accessibilityFrame?().size == icon)
        #expect(link.accessibilityLabel?() == String(localized: .AutomationTimeline.viewThread))
        #expect(link.accessibilityHelp?() == String(localized: .AutomationTimeline.viewThread))
        try #require(link.accessibilityPerformPress?() == true)
        #expect(comments == [id])
        #expect(opened.map(\.absoluteString) == [source + "#" + fragment])
    }

    @Test func theQuickFindingPreviewGrowsToFourLinesAndStopsThere() {
        func height(lines: Int) -> CGFloat {
            let body = Array(repeating: "A short line", count: lines).joined(separator: "\n")
            let summary = RemoteReviewSummary(kind: .blocker, title: "Finding", detail: body, detailIsQuote: true, noteID: 42)
            let view = MRReviewSummaryView(summary: summary, requestURL: nil) { EmptyView() }
            return NSHostingView(rootView: view.frame(width: 350)).fittingSize.height
        }
        let short = height(lines: 1)
        let three = height(lines: 3)
        let four = height(lines: 4)
        #expect(short > 0 && three > short && four > three)
        // SwiftUI can round the last line differently when it draws the ellipsis.
        #expect(abs(height(lines: 12) - four) <= 1)
    }

    @Test func reviewSummaryMovesTheTextButtonBelowLongTitlesOnNarrowCards() {
        let summary = RemoteReviewSummary(kind: .action,
            title: "Changes since your last approval still need verification", showsChangesLink: true)
        let content = MRReviewSummaryView(summary: summary,
            requestURL: URL(string: "https://gitlab.example.test/p/repo/-/merge_requests/2")) { EmptyView() }
        func height(_ width: CGFloat) -> CGFloat {
            NSHostingView(rootView: content.frame(width: width)).fittingSize.height
        }
        let wide = height(650)
        #expect(wide > 0)
        #expect(height(266) > wide + 20)
    }

    @Test func timelineAdaptsToNarrowCardsAndAccessibilitySizes() {
        let view = MRCardTimeline(steps: ["New commit", "Code review in progress", "Check result"], current: 1,
            style: .init(phase: .active, badge: "OpenCode", replaces: [.status]), startedAt: .now)
        func height(_ width: CGFloat, _ typeSize: DynamicTypeSize = .large) -> CGFloat {
            NSHostingView(rootView: view.frame(width: width).dynamicTypeSize(typeSize)).fittingSize.height
        }
        let wide = height(408)
        #expect(wide > 0)
        #expect(height(220) > wide)
        #expect(height(408, .accessibility2) > wide)
    }

    @Test(arguments: [CommandCenterMRDetailSection.overview, .drafts])
    func runningReviewWithoutADecisionHidesNextStep(_ section: CommandCenterMRDetailSection) throws {
        let running = presentation("review", state: .running)
        let failed = presentation("review", state: .failed)
        func activeReview(with item: MergeRequestAttentionMonitor.Item) -> MRCardPresentation {
            let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: running.row.latestJob, intents: [],
                attentionPresentation: .init(evidence: item, humanActionRequired: true))
            return .init(row: row, reviewingContext: ReviewingContext(row: row), allowsRemoval: true, assistantReady: true)
        }

        var item = running.row.item
        let model = activeReview(with: item)

        try #require(model.working && model.humanAction == nil)
        #expect(model.boardPrimary == .stop)
        var card = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "me@host"), model: model)
        card.actions.append(.init(id: "stop", kind: .stopJob, token: "run", label: "Stop"))
        RemoteBoardAdapter.projectBoardActions(&card, model: model)
        #expect(card.primaryCTA?.actionID == "stop")
        #expect(card.presentation?.secondaryCTA == nil)
        #expect(!section.showsNextStep(for: model, isRecheckingFeedback: false))
        #expect(section.showsNextStep(for: failed, isRecheckingFeedback: false))
        #expect(section.showsNextStep(for: model, isRecheckingFeedback: true))

        var pendingConfirmation = item
        pendingConfirmation.requiresCommentReview = true
        let withConfirmation = activeReview(with: pendingConfirmation)
        #expect(section.showsNextStep(for: withConfirmation, isRecheckingFeedback: false))

        item.drafts = attentionFixtureDrafts(1)
        let withDrafts = activeReview(with: item)
        #expect(section.showsNextStep(for: withDrafts, isRecheckingFeedback: false))
    }

    @Test(arguments: [false, true])
    func claimLeavesCommentReviewAvailableAsASecondaryAction(_ awaitsClaim: Bool) throws {
        let request = try mergeRequestWithAutoMerge(head: String(repeating: "a", count: 40))
        let item = MergeRequestAttentionMonitor.Item(id: request.mergeRequestID, title: request.title,
            url: request.webURL, requiresCommentReview: true,
            commentReviewSnapshot: .init(request: request, discussions: []), mergeRequest: request, isAuthored: true)
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [],
            attentionPresentation: .init(evidence: item, humanActionRequired: true),
            assignmentClaimState: awaitsClaim ? .awaitingConfirmation : nil)
        let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: false, assistantReady: true)

        #expect(model.humanAction?.kind == .commentReview)
        #expect(model.confirmationOffers.finishCommentReview)
        #expect(model.showsAdditionalCommentReview == awaitsClaim)
        #expect(model.boardPrimary == (awaitsClaim ? .claim : .workflow))
        var card = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "me@host"), model: model)
        let threads = RemoteAction(id: "checkThreads", kind: .checkThreads, token: "scope", label: "Resolve…")
        card.actions.append(threads)
        if awaitsClaim {
            card.actions.append(.init(id: "claim", kind: .claimAssignment, token: "claim", label: "Claim"))
        }
        let commands = card.actions
        RemoteBoardAdapter.projectBoardActions(&card, model: model)
        #expect(card.primaryCTA?.actionID == (awaitsClaim ? "claim" : "finishCommentReview"))
        #expect(card.presentation?.secondaryCTA?.actionID == (awaitsClaim ? "finishCommentReview" : nil))
        #expect(card.presentation?.additionalCTAs == nil)
        #expect(card.actions == commands)
    }

    @Test(arguments: ["finished", "confirmation", "cli", "quietRead", "visibleRead", "idle"])
    func cardActivityChoosesOneState(_ scenario: String) throws {
        let original = presentation(scenario == "cli" ? "followUp" : "idle", state: scenario == "cli" ? .queued : nil)
        var item = original.row.item
        if scenario == "finished" {
            let request = try mergeRequestWithAutoMerge()
            var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
            json["state"] = "merged"
            item.mergeRequest = try JSONDecoder().decode(GitLabMergeRequest.self, from: JSONSerialization.data(withJSONObject: json))
        }
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: original.row.latestJob, intents: original.row.intents)
        let model = MRCardPresentation(row: row, reviewingContext: original.reviewingContext, allowsRemoval: false,
            assistantReady: true, confirmationState: ["finished", "confirmation"].contains(scenario) ? .publishing : nil,
            isRefreshingAttention: scenario != "idle", showsReadProgress: scenario != "quietRead", cliHoldKind: .rateLimited)
        switch (scenario, model.cardActivity) {
        case ("finished", .finished), ("confirmation", .working), ("cli", .waitingOnCLI),
             ("quietRead", .readCheck), ("visibleRead", .readCheck), ("idle", .idle): break
        default: Issue.record("Unexpected activity for \(scenario): \(model.cardActivity)")
        }
        #expect(model.working == ["confirmation", "visibleRead"].contains(scenario))
        #expect(model.activityStartedAt == nil)
        #expect(model.actionsBlocked == (scenario != "idle"))
    }

    @Test func aHeldQueueHasAFactualPausedStatusWithoutASpinner() {
        let queued = presentation("followUp", state: .queued)
        let model = MRCardPresentation(row: queued.row, reviewingContext: queued.reviewingContext,
            allowsRemoval: false, assistantReady: true, cliHoldKind: .rateLimited)
        #expect(!model.working && model.actionsBlocked)
        #expect(model.status == "Paused: CLI usage limit")
        #expect(model.stepChain?.style.phase == .paused)
        #expect(model.stepChain?.labels == ["Wait for limit reset", "Address feedback"])
    }

    @Test(arguments: ["queued", "newWork", "switched", "deselected", "checking"])
    func cardsAndDetailsUseTheSignInStateOfTheAgentThatWillDoTheWork(_ scenario: String) async throws {
        let suite = "MRProgressPresentationTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        settings.automation.applyPreset(.full, for: .claude)
        if scenario == "deselected" { settings.automation.selectedAssistant = nil }
        let blocked: AutomationAssistant = scenario == "newWork" ? .claude : .codex
        let dependencies = AssistantDependencyMonitor(probe: { provider in
            let executable = URL(fileURLWithPath: "/in-memory/\(provider.rawValue)")
            return provider == blocked ? .loginRequired(executable) : .ready(executable)
        })
        dependencies.refresh()
        if scenario != "checking" {
            for _ in 0..<1000 where dependencies.isChecking { await Task.yield() }
        }
        try #require(dependencies.isChecking == (scenario == "checking"))
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        let host = "gitlab.example.test"
        let glab = gitlab.service(host: host, username: "me")
        settings.glabPath = glab.glabPath
        settings.resolvedHost = glab.resolvedHost
        let monitor = TodoMonitorService(settings: settings, glab: glab, assistantDependencies: dependencies)
        defer { monitor.stopTimer() }

        let request = try MRDependencyPresentationTests().request(2, project: 1)
        let item = MergeRequestAttentionMonitor.Item(id: request.mergeRequestID, title: request.title,
            url: request.webURL, mergeRequest: request)
        let job = presentation("review", state: scenario == "queued" ? .queued : .succeeded).row.latestJob
        let intent = MRTodoIntent(id: UUID(), target: .init(host: host, username: "me", projectID: 1, iid: 2),
            kind: .review, state: .pending, todoIDs: [], noteIDs: [], sourceEvents: [], request: request,
            headSHA: try #require(request.sha), updatedAt: .now)
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: job, intents: [intent],
            attentionPresentation: .init(evidence: item, humanActionRequired: false))
        try #require(monitor.scopeTarget(projectID: row.id.projectID, iid: row.id.iid, url: item.url) == intent.target)
        let card = MRCardPresentation(row: row, monitor: monitor, allowsRemoval: true)
        let phone = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "me@\(host)"), model: card)
        let policy = MREffectivePolicySummary.presentation(for: card, monitor: monitor).rules
        var details = RemoteMRDetails(checkedAt: .now)
        RemoteMRDetailSupplement.append(to: &details, row: row, monitor: monitor, usage: nil, gitLabHistory: .init())

        let needsSignIn = scenario == "queued" || scenario == "newWork"
        let paused = String(localized: .AutomationProgress.progressPausedLogin)
        #expect((card.status == paused) == needsSignIn)
        #expect((phone.presentation?.status == paused) == needsSignIn)
        #expect(policy.cardClauses.contains(.loginRequired) == needsSignIn)
        #expect(details.policy == policy.clauses.map { String(localized: $0.message) })
        #expect(card.working == (scenario == "switched" || scenario == "checking"))
        if scenario == "checking" { #expect(policy.cardClauses == [.requiresVerification]) }
        if scenario == "newWork" {
            #expect(phone.primaryCTA?.destination == .setup)
            #expect(policy.settingsAction == .chooseCodingAgent)
        }
        #expect(gitlab.requests.isEmpty)
    }

    @Test func quietGlobalPollingKeepsTheIdleStatusStable() {
        let idle = presentation("idle")
        let model = MRCardPresentation(row: idle.row, reviewingContext: idle.reviewingContext,
            allowsRemoval: false, assistantReady: true, isRefreshingAttention: true, showsReadProgress: false)
        #expect(!model.working && model.status == "Monitoring MR")
        #expect(model.activityStartedAt == nil)
    }

    @Test func exhaustedReviewerCheckIsVisibleEvenWithOtherFailuresOnBothPlatforms() throws {
        let request = try MRDependencyPresentationTests().request(2, project: 1)
        var item = MergeRequestAttentionMonitor.Item(id: request.mergeRequestID, title: request.title,
            url: request.webURL, mergeRequest: request, isAuthored: true)
        item.observedDiscussionFingerprint = "current"
        item.authorFeedbackStatus = .init(head: try #require(request.sha), fingerprint: "current",
            semanticContextFingerprint: request.semanticContextFingerprint, phase: .failed,
            isReadOnlyFailure: true, readRetryAt: Date(timeIntervalSince1970: 12_345))
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [])
        let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row), allowsRemoval: false,
            assistantReady: true, refreshFailures: [.init(check: .reviewerFeedback), .init(check: .mergeRequests)])
        let notice = try #require(model.retryNotices.first)
        #expect(notice.contains("3/3") && notice.contains("next refresh"))
        let phone = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "me@host"), model: model)
        #expect(phone.presentation?.statusContext?.notices?.map(\.title) == [notice])
    }

    @Test func repeatedBackgroundRefreshesKeepReviewingCardsIdle() {
        var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: "Example",
            url: URL(string: "https://gitlab.example.test/group/repo/-/merge_requests/2")!)
        item.reviewingProgress = .current
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [])
        let idle = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: true, assistantReady: true, showsReadProgress: false)
        for refreshing in [true, false, true, false] {
            let polled = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
                allowsRemoval: true, assistantReady: true, isRefreshingAttention: refreshing, showsReadProgress: false)
            #expect(!polled.working && polled.activityStartedAt == nil)
            #expect(polled.status == idle.status)
        }
    }

    @Test(arguments: [true, false])
    func privateDraftsWithNoHistoryShowOnlyTheDecisionAndImmediateCheck(_ authored: Bool) {
        var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: "Example",
            url: URL(string: "https://gitlab.example.test/group/repo/-/merge_requests/2")!, isAuthored: authored)
        let idle = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [])
        #expect(MRCardPresentation(row: idle, reviewingContext: ReviewingContext(row: idle), allowsRemoval: !authored,
            assistantReady: true).stepChain == nil)
        item.drafts = attentionFixtureDrafts(1)
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [])
        let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row), allowsRemoval: !authored,
            assistantReady: true)
        let chain = model.stepChain
        #expect(chain?.current == 0)
        #expect(chain?.steps.map { String(localized: $0) } == (authored
            ? ["Review 1 draft", "Check review readiness"]
            : ["Review 1 draft", "Check discussions"]))
        let phone = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "me@host"), model: model)
        if authored {
            #expect(phone.presentation?.steps == chain?.labels)
            #expect(phone.presentation?.currentStep == 0)
        } else {
            #expect(phone.presentation?.steps == nil)
            #expect(phone.presentation?.reviewSummary?.title == "1 draft needs your decision")
        }
        #expect(phone.presentation?.nextStep == model.nextStep)
    }

    @Test(arguments: [true, false])
    func reviewStepsExposeOnlyThePinnedScopeChangedCommentsAndApplicableChecks(_ automatic: Bool) throws {
        let request = try MRDependencyPresentationTests().request(2, project: 1)
        let head = try #require(request.sha)
        let item = MergeRequestAttentionMonitor.Item(id: request.mergeRequestID, title: request.title,
            url: request.webURL, mergeRequest: request)
        let notes = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: Data("""
            [{"notes":[{"id":10,"author":{"id":1},"body":"Question"},
                       {"id":11,"author":{"id":2,"name":"Max"},"body":"**Reply**"}]},
             {"notes":[{"id":12,"author":{"id":3,"name":"Pat"},"body":"Updated"}]}]
            """.utf8))
        let baseline = try #require(MergeRequestDiffDigest.noteRevision(notes[0].notes[0]))
        let timeline = ReviewTimelineContext(head: head, comparisonHead: String(repeating: "c", count: 40),
            comments: .init(discussions: notes, reviewerID: 1, active: [12: "old"], additional: [10: baseline]))
        var job = try #require(presentation("review", state: .running).row.latestJob)
        job.mergeRequestURL = request.webURL
        job.expectedHeadSHA = head
        job.reviewLaunchReasons = [.discussionsChanged]
        job.reviewTimeline = timeline
        let scope = try #require(ActiveReviewScope(request: request, approval: .init(head: String(repeating: "b", count: 40), date: nil),
            timeline: timeline, discussions: notes))
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: job, intents: [])
        let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: true, assistantReady: true, timelinePolicy: .init(enabled: true, approval: automatic, allowsDrafts: automatic),
            activeReviewScope: scope)
        let chain = try #require(model.stepChain)
        let text = try #require(RemoteBoardAdapter.presentation(
            RemoteBoardAdapter.card(item, account: "me@host"), model: model).presentation)
        #expect(text.timelineStyle == chain.style)
        let previous = try #require(chain.style.info(at: 0, count: 3))
        #expect(previous.title == "1 new comment · 1 edited comment")
        #expect(previous.comments.map(\.author) == ["Max", "Pat"])
        #expect(previous.comments.map(\.label) == ["Reply to you", "Edited"])
        #expect(previous.comments.first?.excerpt == "**Reply**")
        let current = try #require(chain.style.info(at: 1, count: 3))
        #expect(current.facts.map(\.value) == ["aaaaaaaa", "cccccccc", "bbbbbbbb", "feature", "main"])
        #expect(current.explanation == String(localized: .AutomationTimeline.afterApprovalScope))
        let next = try #require(chain.style.info(at: 2, count: 3))
        #expect(next.facts.contains { $0.label == "Auto-approval" } == automatic)
        #expect(next.facts.contains { $0.label == "New drafts" } == automatic)
        #expect(model.boardPrimary == .stop)
    }

    @Test func approvalDateExplainsTheReviewBoundaryWhenTheProviderHasNoCommitForIt() throws {
        let request = try MRDependencyPresentationTests().request(2, project: 1)
        let item = MergeRequestAttentionMonitor.Item(id: request.mergeRequestID, title: request.title,
            url: request.webURL, mergeRequest: request)
        var job = try #require(presentation("review", state: .running).row.latestJob)
        job.mergeRequestURL = request.webURL
        job.expectedHeadSHA = request.sha
        job.reviewLaunchReasons = [.headChanged]
        let date = Date(timeIntervalSince1970: 1234567890)
        let scope = ActiveReviewScope(request: request, approval: .init(head: nil, date: date), timeline: nil, discussions: nil)
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: job, intents: [])
        let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: true, assistantReady: true, activeReviewScope: scope)
        let current = try #require(model.stepChain?.style.info(at: 1, count: 3))
        #expect(current.explanation == String(localized: .AutomationTimeline.afterApprovalScope))
        #expect(current.facts.map(\.value) == ["aaaaaaaa", date.formatted(date: .abbreviated, time: .shortened), "feature", "main"])
        let notice = try #require(model.boardFocus().approvalNotice)
        #expect(notice.kind == .context)
        #expect(notice.title == "Checking changes since your approval")
        #expect(notice.detail == nil)
        #expect(notice.context == current.explanation)
        #expect(model.boardPrimary == .stop)
        let unscoped = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: true, assistantReady: true)
        #expect(unscoped.boardFocus().approvalNotice == nil)
    }

    @Test func aMissingOrMismatchedReviewContextOffersDiscussionsWithoutQuotingANewerComment() throws {
        let request = try MRDependencyPresentationTests().request(2, project: 1)
        let item = MergeRequestAttentionMonitor.Item(id: request.mergeRequestID, title: request.title,
            url: request.webURL, mergeRequest: request)
        var job = try #require(presentation("review", state: .running).row.latestJob)
        job.mergeRequestURL = request.webURL
        job.expectedHeadSHA = request.sha
        job.reviewLaunchReasons = [.discussionsChanged]
        job.reviewTimeline = .init(head: "different-head", comparisonHead: "old-head")
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: job, intents: [])
        let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: true, assistantReady: true)
        let chain = try #require(model.stepChain)
        let previous = try #require(chain.style.info(at: 0, count: 3))
        #expect(previous.title == "Discussion changed")
        #expect(previous.showsDiscussions == true && previous.comments.isEmpty)
        let current = try #require(chain.style.info(at: 1, count: 3))
        #expect(current.facts.map(\.value) == ["aaaaaaaa", "feature", "main"])
    }

    @Test(arguments: [AssistantJobExecution.State.queued, .running, .succeeded])
    func reviewTimelineMovesFromQueueThroughReviewToPrivateDrafts(_ state: AssistantJobExecution.State) throws {
        let request = try MRDependencyPresentationTests().request(2, project: 1)
        var item = MergeRequestAttentionMonitor.Item(id: request.mergeRequestID, title: request.title,
            url: request.webURL, mergeRequest: request)
        if state == .succeeded { item.drafts = attentionFixtureDrafts(2) }
        var job = AssistantAutomationRunner.Handoff(id: UUID(), key: .init(assistant: .codex,
            work: .init(host: "gitlab.example.test", projectID: 1, iid: 2), username: "me", workspace: "",
            access: .gitLabRead), title: "Review", prompt: "", createdAt: .now, allowsPush: false,
            execution: .init(state: state), mergeRequestURL: request.webURL, workflow: .review,
            expectedHeadSHA: request.sha)
        if state == .running { job.reviewLaunchReasons = [.headChanged] }
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: job, intents: [])
        let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: true, assistantReady: true)
        let text = try #require(RemoteBoardAdapter.presentation(
            RemoteBoardAdapter.card(item, account: "me@host"), model: model).presentation)
        switch state {
        case .queued:
            #expect(text.steps == ["Waiting for an agent", "Code review"])
            #expect(text.currentStep == 0)
            #expect(text.stepStyle?.phase == .queued)
            #expect(text.stepStyle?.info(at: 1, count: 2)?.title == "Review scope")
            #expect(text.stepStyle?.info(at: 0, count: 2)?.facts.first?.value == "Codex")
            #expect(text.stepStyle?.replaces.contains(.launchReason) == true)
        case .running:
            #expect(text.steps == ["New commit", "Code review in progress", "Check result"])
            #expect(text.currentStep == 1)
            #expect(text.stepStyle?.badge == "Codex")
            #expect(text.stepStyle?.titleIncludesStatus != true)
            #expect(text.stepStyle?.replaces.contains(.launchReason) == true)
        default:
            #expect(text.steps == nil && text.currentStep == nil)
            #expect(text.reviewSummary?.title == "2 drafts need your decision")
        }
        #expect(model.boardPrimary == (state.isActive ? .stop : .workflow))
    }

    @Test(arguments: ["oldHead", "wrongURL", "otherTask", "noHead", "failedRead", "changedContext", "draft", "paused",
                      "runningOldHead", "queuedWrongURL"])
    func timelineRequiresCurrentEvidenceAndAnActiveScope(_ scenario: String) throws {
        let request = try MRDependencyPresentationTests().request(2, project: 1, draft: scenario == "draft")
        let item = MergeRequestAttentionMonitor.Item(id: request.mergeRequestID, title: request.title,
            url: request.webURL, drafts: attentionFixtureDrafts(2), mergeRequest: request)
        let state: AssistantJobExecution.State = scenario == "runningOldHead" ? .running : scenario == "queuedWrongURL" ? .queued : .succeeded
        var job = try #require(presentation(scenario == "otherTask" ? "followUp" : "review", state: state).row.latestJob)
        job.expectedHeadSHA = scenario == "noHead" ? nil : request.sha
        if scenario == "oldHead" || scenario == "runningOldHead" { job.expectedHeadSHA = String(repeating: "b", count: 40) }
        job.mergeRequestURL = request.webURL
        if scenario == "wrongURL" || scenario == "queuedWrongURL" {
            job.mergeRequestURL = try MRDependencyPresentationTests().request(3, project: 1).webURL
        }
        var row = MergeRequestBoardSnapshot.Row(item: item, latestJob: job, intents: [])
        row.evidenceMatchesCatalogContext = scenario != "changedContext"
        let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: true, assistantReady: true,
            refreshFailures: scenario == "failedRead" ? [.init(check: .mergeRequests)] : [],
            timelinePolicy: scenario == "paused" ? .init(enabled: false) : nil)
        if state.isActive {
            #expect(model.working)
            #expect(model.status != nil && model.stepChain == nil)
        } else if ["failedRead", "changedContext", "draft", "paused"].contains(scenario) {
            #expect(model.stepChain == nil)
            #expect(model.nextStep == nil)
        } else {
            #expect(model.stepChain?.current == 0)
            #expect(model.stepChain?.labels == ["Review 2 drafts", "Check discussions"])
        }
    }

    @Test(arguments: ["manual", "fallback", "allowed", "disabled", "newReview"])
    func timelineDoesNotPromiseApprovalOnTheBasisOfAReviewAlone(_ scenario: String) throws {
        let request = try MRDependencyPresentationTests().request(2, project: 1)
        var item = MergeRequestAttentionMonitor.Item(id: request.mergeRequestID, title: request.title,
            url: request.webURL, mergeRequest: request)
        let manual = scenario == "manual" || scenario == "fallback"
        if scenario != "newReview" {
            item.approvalObservation = scenario == "fallback" ? .manualFallback
                : .checked(manualVerdictPermitsApproval: true, automaticGatePassed: false, awaitsDiscussionReadiness: !manual)
        }
        if !manual { item.reviewingProgress = .checking }
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [],
            attentionPresentation: .init(evidence: item, humanActionRequired: manual))
        let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row), allowsRemoval: true,
            assistantReady: true, timelinePolicy: .init(enabled: true, approval: scenario != "disabled"))
        switch scenario {
        case "manual":
            #expect(model.stepChain?.labels == ["No objections", "Manual approval"])
            #expect(model.stepChain?.current == 1)
            #expect(model.stepChain?.style.phase == .action)
        case "allowed":
            #expect(model.stepChain?.labels == ["Check discussions", "Approve if checks pass"])
        case "newReview":
            #expect(model.stepChain?.labels == ["Check review", "Review if needed"])
        default:
            #expect(model.stepChain == nil)
        }
    }

    @Test func anIdleAuthoredMRAlwaysHasAStatusWithoutInventingWork() {
        let model = presentation("idle")
        #expect(model.stepChain == nil)
        #expect(model.status == "Monitoring MR")
        #expect(!model.working && !model.busy && model.humanAction == nil)
    }

    @Test func waitingForOtherDiscussionsKeepsApprovalConditionalOnPolicy() throws {
        let request = try MRDependencyPresentationTests().request(2, project: 1)
        var item = MergeRequestAttentionMonitor.Item(id: request.mergeRequestID, title: request.title,
            url: request.webURL, mergeRequest: request)
        item.reviewingProgress = .waitingForOtherDiscussions
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [])
        func model(approval: Bool) -> MRCardPresentation {
            .init(row: row, reviewingContext: ReviewingContext(row: row), allowsRemoval: true, assistantReady: true,
                  timelinePolicy: .init(enabled: true, approval: approval))
        }
        let active = model(approval: true)
        #expect(active.stepChain?.style.phase == .waiting)
        #expect(active.stepChain?.labels.last == "Approve if checks pass")
        #expect(active.stepChain?.current == 1)
        #expect(model(approval: false).stepChain?.labels.count == 2)
        #expect(active.boardPrimary == .none && !active.confirmationOffers.approve)
    }

    @Test(arguments: [false, true])
    func independentStoppedWorkDoesNotAcquireFakeReviewPreparationWhileProofIsChecked(_ aiChecking: Bool) {
        var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: "Example",
            url: URL(string: "https://gitlab.example.test/group/repo/-/merge_requests/2")!)
        item.drafts = attentionFixtureDrafts(1)
        item.draftProofRecoveryChecking = true
        item.aiOriginChecking = aiChecking
        let job = AssistantAutomationRunner.Handoff(id: UUID(), key: .init(assistant: .codex,
            work: .init(host: "gitlab.example.test", projectID: 1, iid: 2), username: "me", workspace: "", access: .gitLabRead),
            title: "Stopped work", prompt: "Fix", createdAt: Date(), allowsPush: false,
            execution: .init(state: .blocked, blocker: "The assigned tests could not run"),
            taskPrompt: "Fix", mergeRequestURL: item.url)
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: job, intents: [])
        let context = ReviewingContext(row: row, workflowState: .queued)
        #expect(context.nextStep == .automaticReview && row.hasIndependentStoppedWork && row.needsAttention)
        let model = MRCardPresentation(row: row, reviewingContext: context, allowsRemoval: true,
            assistantReady: true, showsReadProgress: false)
        #expect(model.busy == aiChecking)
        #expect(model.working)
        #expect(model.status == (aiChecking ? "Assessing AI assistance · Codex" : "Checking replies · Codex"))
        if !aiChecking { #expect(model.humanAction?.kind == .blockedRun) }
    }

    @Test func actualMergeProgressRemainsVisibleAndBlocksActionsDuringQuietReads() throws {
        let request = try mergeRequestWithAutoMerge()
        let item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: request.title,
            url: request.webURL, mergeRequest: request)
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [])
        let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row), allowsRemoval: false,
            assistantReady: true, showsReadProgress: false, automaticMergeProgress: true)
        #expect(model.busy && model.working && model.actionsBlocked)
        #expect(model.status == "Merging MR" && model.actionLabel == nil)
        #expect(model.mergeStage == .merging && model.showsMergeProgress && model.activityStartedAt == nil)
    }

    @Test func aGitLabAutoMergeScheduleShowsAQueuedStatusWithoutASpinner() throws {
        let request = try mergeRequestWithAutoMerge()
        let item = MergeRequestAttentionMonitor.Item(id: .init(projectID: request.projectID, iid: request.iid),
            title: request.title, url: request.webURL, mergeRequest: request, isAuthored: true)
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [])
        let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: false, assistantReady: true, showsReadProgress: false)
        #expect(model.status == "Queued for auto-merge")
        #expect(model.mergeStage == .queued)
        #expect(model.stepChain?.labels == ["Merge requested", "Queued for auto-merge"])
        #expect(model.stepChain?.current == 1)
        #expect(!model.working && model.activityStartedAt == nil && model.humanAction == nil)
    }

    @Test(arguments: ["unknown", "changedRevision", "required", "ready"])
    func queuedMergeKeepsTheReviewStatusVisibleDuringRefresh(_ scenario: String) throws {
        let request = try mergeRequestWithAutoMerge(head: String(repeating: "a", count: 40))
        var item = MergeRequestAttentionMonitor.Item(id: request.mergeRequestID, title: request.title,
            url: request.webURL, mergeRequest: request)
        if scenario == "changedRevision" { item.reviewingProgress = .current }
        if scenario == "required" || scenario == "ready" { item.reviewingProgress = .needsReview }
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [],
            evidenceMatchesCatalogContext: scenario != "changedRevision")
        let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: true, assistantReady: true, isRefreshingAttention: scenario != "ready", showsReadProgress: false)
        let phone = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "me@host"), model: model)

        #expect(model.mergeStage == .queued)
        #expect(phone.presentation?.statusContext?.mergeStage?.title == "Queued for auto-merge")
        #expect(model.boardFocus().chain == nil)
        #expect(phone.presentation?.reviewSummary == model.boardFocus().summary)
        #expect(model.showsDisabledReviewStart == (scenario == "required"))
        if scenario == "required" || scenario == "ready" {
            #expect(model.boardFocus().summary?.title == "Review required")
            #expect((phone.primaryCTA?.title == "Run review") == (scenario == "ready"))
        } else {
            #expect(model.status == "Checking your review and approval")
            #expect(phone.boardStatus == model.status)
            #expect(model.working && model.activityEffect == nil)
        }
        #expect(model.actionsBlocked == (scenario != "ready"))
        #expect(!model.confirmationOffers.approve)
    }

    @Test(arguments: ["notLoaded", "outdated", "waitingForMe", "approved", "checking", "agentQueued"])
    func mergeQueueDoesNotImplyThatTheReviewerHasApproved(_ scenario: String) throws {
        let request = try mergeRequestWithAutoMerge(head: String(repeating: "a", count: 40))
        var item = MergeRequestAttentionMonitor.Item(id: request.mergeRequestID, title: request.title,
            url: request.webURL, mergeRequest: request)
        let me = Todo.Author(id: 3, username: "me", name: "Me", avatarURL: nil)
        let other = Todo.Author(id: 4, username: "other", name: "Other", avatarURL: nil)
        item.approvalProgress = .init(completed: 1, required: 2, approvedBy: [scenario == "approved" ? me : other])
        switch scenario {
        case "approved", "waitingForMe", "outdated": item.reviewingProgress = .current
        case "checking": item.reviewingProgress = .checking
        case "agentQueued": item.reviewingProgress = .queued
        default: break
        }
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [],
            evidenceMatchesCatalogContext: scenario != "outdated")
        let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row, viewerUsername: me.username),
            allowsRemoval: true, assistantReady: true, showsReadProgress: false)
        let phone = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "me@host"), model: model)

        #expect(model.mergeStage == .queued)
        #expect(phone.presentation?.statusContext?.mergeStage?.title == "Queued for auto-merge")
        #expect((model.boardFocus().chain?.style.replaces.contains(.mergeStage) == true) == (scenario == "approved"))
        #expect((phone.presentation?.timelineStyle?.replaces.contains(.mergeStage) == true) == (scenario == "approved"))
        switch scenario {
        case "notLoaded", "outdated":
            #expect(!model.working)
            #expect(model.cardNeutralStatus.map { String(localized: $0) } == "Review activity not loaded")
            #expect(phone.boardStatus == "Review activity not loaded")
            if scenario == "outdated" { #expect(model.cardNextStep == nil && phone.boardNextStep == nil) }
        case "waitingForMe":
            #expect(model.cardNextStep == "You haven’t approved this revision.")
            #expect(phone.boardNextStep == model.cardNextStep)
        case "checking": #expect(model.working && model.status == "Checking review")
        case "agentQueued": #expect(model.working && model.activityEffect == .agent)
        default: #expect(model.showsReviewApprovalOutline && !model.working)
        }
    }

    @Test(arguments: [true, false])
    func confirmedTrainMembershipAppliesOnlyToTheMatchingRequest(_ sameContext: Bool) throws {
        let request = try mergeRequestWithAutoMerge()
        let observed = try mergeRequestWithAutoMerge(sourceBranch: sameContext ? "feature" : "previous")
        let status = AuthoredMergeRequestStatus(request: observed, approvals: nil, discussionsResolved: nil,
            projectRequiresResolvedDiscussions: nil, autoMergeEnabled: false, submissionState: .inTrain)
        let item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: request.title,
            url: request.webURL, mergeRequest: request, isAuthored: true)
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [])
        let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: false, assistantReady: true, mergeStatus: status)
        #expect(model.mergeStage == (sameContext ? .inTrain : .queued))
        #expect(model.status == (sameContext ? "In merge train" : "Queued for auto-merge"))
        #expect(!model.working && model.humanAction == nil)
    }

    @Test(arguments: [MergeSubmissionState.uncertain, .changed])
    func anUnconfirmedSubmissionDoesNotShowAQueueBanner(_ state: MergeSubmissionState) throws {
        let request = try mergeRequestWithAutoMerge()
        let status = AuthoredMergeRequestStatus(request: request, approvals: nil, discussionsResolved: nil,
            projectRequiresResolvedDiscussions: nil, autoMergeEnabled: false, submissionState: state)
        let item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: request.title,
            url: request.webURL, mergeRequest: request, isAuthored: true)
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [])
        let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: false, assistantReady: true, mergeStatus: status)
        #expect(model.mergeStage == nil)
        #expect(model.confirmedSubmission == state)
    }

    private func mergeRequestWithAutoMerge(sourceBranch: String = "feature", head: String? = nil) throws -> GitLabMergeRequest {
        try JSONDecoder().decode(GitLabMergeRequest.self, from: Data("""
            {"project_id":1,"iid":2,"author":{"id":7,"username":"author","name":"Author"},
            "title":"Example","web_url":"https://gitlab.example.test/group/repo/-/merge_requests/2",
            "state":"opened","draft":false,"source_branch":"\(sourceBranch)","target_branch":"main","labels":[],
            "merge_when_pipeline_succeeds":true,"sha":\(head.map { "\"\($0)\"" } ?? "null")}
            """.utf8))
    }

    @Test(arguments: ["merged", "closed"], [AssistantJobExecution.State.running, .blocked])
    func finishedMRPresentationIgnoresStaleAttentionAndWorkerProgress(_ state: String, _ jobState: AssistantJobExecution.State) throws {
        let url = try #require(URL(string: "https://gitlab.example.test/group/repo/-/merge_requests/2"))
        let object: [String: Any] = ["project_id": 1, "iid": 2,
            "author": ["id": 7, "username": "author", "name": "Author"],
            "title": "Example", "web_url": url.absoluteString, "state": state, "draft": false,
            "source_branch": "feature", "target_branch": "main", "labels": []]
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: JSONSerialization.data(withJSONObject: object))
        var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: "Example", url: url)
        item.mergeRequest = request
        item.isAuthored = state == "merged"
        item.catalogIssues.insert(.conflict)
        item.catalogIssues.insert(.failedPipeline)
        item.manualMergeAvailable = true
        item.drafts = attentionFixtureDrafts(1)
        let job = AssistantAutomationRunner.Handoff(id: UUID(), key: .init(assistant: .codex,
            work: .init(host: "gitlab.example.test", projectID: 1, iid: 2), username: "me", workspace: "", access: .gitLabRead),
            title: "Earlier work", prompt: "Check", createdAt: Date(), allowsPush: false,
            execution: .init(state: jobState), workflow: .review)
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: job, intents: [])
        let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: !item.isAuthored, assistantReady: true,
            confirmationState: jobState == .running ? .publishing : nil,
            automaticPipelineProgress: jobState == .running, automaticMergeProgress: true)
        #expect(!model.busy && !model.working)
        #expect(model.stepChain == nil)
        #expect(model.mergeStage == nil)
        #expect(model.actionsBlocked)
        #expect(model.humanAction == nil && model.actionLabel == nil && model.nextStep == nil)
        #expect(model.chips.isEmpty)
        #expect(model.status == (state == "merged" ? "Merged. Automation is off." : "Closed. Automation is off."))
    }

    @Test func waitingForReviewerDoesNotShowWork() throws {
        let request = try MRDependencyPresentationTests().request(2, project: 1)
        var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: "Example",
            url: request.webURL, mergeRequest: request, isAuthored: true)
        item.observedDiscussionFingerprint = "text"
        item.authorFeedbackStatus = .init(head: request.sha!, fingerprint: "text",
            semanticContextFingerprint: request.semanticContextFingerprint, phase: .complete,
            findings: [.init(id: 3, discussionID: "thread", reviewerID: 4, reviewerUsername: "reviewer",
                state: .waitingAcceptance, reason: nil, waitingForReviewers: ["reviewer"])])
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [])
        let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: false, assistantReady: true, showsReadProgress: false)
        #expect(!model.working && !model.busy && model.activityStartedAt == nil)
        #expect(model.status == "Awaiting confirmation from @reviewer")
        #expect(model.boardPrimary == .none)
        var card = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "me@host"), model: model)
        RemoteBoardAdapter.projectBoardActions(&card, model: model)
        #expect(card.primaryCTA == nil && card.presentation?.secondaryCTA == nil)
    }

    @Test(arguments: [AssistantJobExecution.State.queued, .running, .succeeded], [false, true])
    func agentActivityUsesOnlyTheLiveProcessStart(_ state: AssistantJobExecution.State, hasProcess: Bool) throws {
        let model = presentation("followUp", state: state, showsReadProgress: false)
        let job = try #require(model.row.latestJob)
        let startedAt = Date(timeIntervalSince1970: 12_345)
        var processes = [UUID(): startedAt]
        if hasProcess { processes[job.id] = startedAt }
        let card = MRCardPresentation(row: model.row, reviewingContext: model.reviewingContext, allowsRemoval: false,
            assistantReady: true, workerStartedAt: job.progressStartedAt(processStarts: processes))
        let expected = state == .running && hasProcess ? startedAt : nil
        #expect(card.activityStartedAt == expected)
        let phone = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(model.row.item, account: "me@host"), model: card)
        #expect(phone.presentation?.statusContext?.activityStartedAt == expected)
    }

    @Test(arguments: [AssistantJobExecution.State.queued, .running, .succeeded])
    func cardShowsTheReviewReasonForAnActiveRun(_ state: AssistantJobExecution.State) throws {
        let request = try mergeRequestWithAutoMerge(head: String(repeating: "a", count: 40))
        let item = MergeRequestAttentionMonitor.Item(id: .init(projectID: request.projectID, iid: request.iid),
            title: request.title, url: request.webURL, mergeRequest: request)
        let host = "gitlab.example.test"
        let job = AssistantAutomationRunner.Handoff(id: UUID(), key: .init(assistant: .codex,
            work: .init(host: host, projectID: request.projectID, iid: request.iid), username: "me", workspace: "",
            access: .gitLabRead), title: "Review", prompt: "", createdAt: .now, allowsPush: false,
            execution: .init(state: state), mergeRequestURL: request.webURL, workflow: .review,
            manual: false, expectedHeadSHA: request.sha)
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: job, intents: [])
        let card = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: true, assistantReady: true)
        let update = MergeWorkflowActivityEntry(id: "review-update", event: .init(kind: .reviewUpdate,
            mergeRequest: request, identity: "review-update", context: "Source changed",
            reviewUpdateReasons: [.headChanged]), createdAt: job.createdAt, host: host,
            user: .init(id: 3, username: "me"), state: .running, assistantJobID: job.id)

        #expect(card.reviewLaunchReason(workflows: [update], intents: [])
            == (state.isActive ? "Source commit (HEAD) changed" : nil))
        #expect(card.reviewLaunchReason(workflows: [], intents: [])
            == (state.isActive ? "The reason for this review was not recorded" : nil))
    }

    @Test(arguments: [
        ([ReviewLaunchReason.automaticRetry, .headChanged, .metadataChanged], "New commit"),
        ([.retryReview, .authorReplied], "Author replied"),
        ([.automaticRetry, .discussionsChanged], "Discussion changed"),
        ([.headChangedSameDiff], "New commit"),
        ([.pushedDuringReview], "Push during review"),
        ([.metadataChanged], "Title or description changed"),
        ([.approvalRequested], "Approval requested"),
        ([.fullReview], "Full review requested")
    ])
    func reviewExplainsTheChangeEvenAfterARestart(_ reasons: [ReviewLaunchReason], _ expected: String) throws {
        let model = presentation("review", state: .running)
        var job = try #require(model.row.latestJob)
        job.reviewLaunchReasons = reasons
        let row = MergeRequestBoardSnapshot.Row(item: model.row.item, latestJob: job, intents: [])
        let card = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: true, assistantReady: true)
        let phone = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(row.item, account: "me@host"), model: card)
        #expect(card.stepChain?.labels == [expected, "Code review in progress", "Check result"])
        #expect(card.stepChain?.current == 1)
        #expect(card.stepChain?.style.replaces.contains(.launchReason) == true)
        let detail = reasons.contains(.metadataChanged) && expected == "New commit" ? "MR title or description changed" : nil
        #expect(card.stepChain?.style.detail == detail)
        #expect(phone.presentation?.timelineStyle?.detail == detail)
        #expect(phone.presentation?.steps == card.stepChain?.labels)
        #expect(card.reviewLaunchReason(workflows: [], intents: []) == ReviewLaunchReason.message(for: reasons))
    }

    @Test(arguments: [true, false])
    func queuedRetryOnlyShowsARecordedChange(_ hasChange: Bool) throws {
        let model = presentation("review", state: .queued)
        var job = try #require(model.row.latestJob)
        job.reviewLaunchReasons = hasChange ? [.automaticRetry, .headChanged] : [.automaticRetry]
        let row = MergeRequestBoardSnapshot.Row(item: model.row.item, latestJob: job, intents: [])
        let card = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: true, assistantReady: true)
        let chain = try #require(card.stepChain)
        #expect(chain.labels == (hasChange
            ? ["New commit", "Waiting for an agent", "Code review"] : ["Waiting for an agent", "Code review"]))
        #expect(chain.style.replaces.contains(.launchReason) == hasChange)
        #expect(chain.style.detail == nil)
    }

    @Test func manualReviewKeepsItsReasonWhenTheCardAndHistoryChange() throws {
        let model = presentation("review", state: .running)
        var job = try #require(model.row.latestJob)
        job.manual = true
        job.reviewLaunchReasons = [.headChanged, .discussionsChanged]
        let saved = try JSONDecoder().decode(AssistantAutomationRunner.Handoff.self, from: JSONEncoder().encode(job))
        let row = MergeRequestBoardSnapshot.Row(item: model.row.item, latestJob: saved, intents: [])
        let card = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: true, assistantReady: true)
        #expect(card.reviewLaunchReason(workflows: [], intents: [])
            == "Source commit (HEAD) changed · Discussion content changed")
        #expect(card.stepChain?.labels == ["New commit", "Code review in progress", "Check result"])
        #expect(card.stepChain?.style.replaces.contains(.launchReason) == true)
        #expect(card.stepChain?.style.detail == "Discussion content changed")
    }

    private func presentation(_ stage: String, state: AssistantJobExecution.State? = nil,
                              showsReadProgress: Bool = true, assistant: AutomationAssistant = .codex) -> MRCardPresentation {
        var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: "Example",
            url: URL(string: "https://gitlab.example.test/group/repo/-/merge_requests/2")!)
        var confirmation: MergeRequestAttentionMonitor.ConfirmationState?
        switch stage {
        case "publishing": confirmation = .publishing
        case "approving": confirmation = .approving
        case "replies": item.draftProofRecoveryChecking = true
        case "feedback": item.authorFeedbackStatus = .init(head: "head", fingerprint: "text", phase: .checking)
        case "ai": item.aiOriginChecking = true
        case "readiness": item.reReviewReadiness = .checking
        default: break
        }
        let job = state.map { state in
            AssistantAutomationRunner.Handoff(id: UUID(), key: .init(assistant: .codex,
                work: .init(host: "gitlab.example.test", projectID: 1, iid: 2), username: "me",
                workspace: "", access: .gitLabRead), title: "Example", prompt: "", createdAt: Date(),
                allowsPush: stage == "conflict",
                pipelineReservation: stage == "pipeline" ? .init(host: "gitlab.example.test", projectID: 1, mergeRequestIID: 2, pipelineID: 3) : nil,
                execution: .init(state: state, startedAt: state == .running ? Date(timeIntervalSince1970: 1_000) : nil), workflow: stage == "review" ? .review : (stage == "followUp" ? .followUp : nil))
        }
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: job, intents: [])
        return .init(row: row, reviewingContext: ReviewingContext(row: row), allowsRemoval: false,
            assistantReady: true, confirmationState: confirmation,
            automaticConflictProgress: state == nil && stage == "conflict",
            automaticPipelineProgress: state == nil && stage == "pipeline",
            conflictReceipts: stage == "conflictReceipt" ? [.init(host: "gitlab.example.test", userID: 3,
                projectID: 1, iid: 2, sourceSHA: "head", targetSHA: "target", allowsPush: false, jobID: job?.id)] : [],
            showsReadProgress: showsReadProgress, assistant: assistant)
    }

    @Test(arguments: ["replies", "feedback", "ai", "readiness"])
    func backgroundReadOnlyChecksShowWorkEvenDuringQuietPolling(_ stage: String) {
        let model = presentation(stage, showsReadProgress: false)
        #expect(model.working && model.status != nil)
        #expect(model.busy && model.actionsBlocked)
    }

    @Test(arguments: ["replies", "feedback", "ai", "readiness"], [AutomationAssistant.codex, .claude])
    func semanticChecksNameTheAgentOnMacAndPhone(_ stage: String, _ assistant: AutomationAssistant) {
        let model = presentation(stage, showsReadProgress: false, assistant: assistant)
        #expect(model.status?.hasSuffix(" · " + String(localized: assistant.displayName)) == true)
        #expect(model.activityEffect == .aiCheck)
        let phone = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(model.row.item, account: "me@host"), model: model)
        #expect(phone.presentation?.status == model.status)
        #expect(phone.presentation?.statusSymbol == MRActionCTA.verifyFeedback.symbol)
    }

    @Test(arguments: ["publishing", "approving", "idle", "pipeline"])
    func deterministicWorkDoesNotClaimToUseAnAgent(_ stage: String) {
        let model = presentation(stage, assistant: .claude)
        #expect(model.activityEffect == nil)
        #expect(model.status?.contains("CLI") == false)
    }

    @Test func activeJobsKeepTheirRecordedProviderWhenSettingsChange() {
        let original = presentation("review", state: .running)
        let model = MRCardPresentation(row: original.row, reviewingContext: original.reviewingContext,
            allowsRemoval: false, assistantReady: true, assistant: .claude)
        #expect(model.status == "Running review · Codex")
        #expect(model.activityEffect == MRActionCTA.runReview.effect)
    }

    @Test func quietReviewingChecksExplainTheReadWithoutInventingAHumanAction() {
        var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: "Example",
            url: URL(string: "https://gitlab.example.test/group/repo/-/merge_requests/2")!)
        item.reviewingProgress = .checking
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [])
        let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row),
            allowsRemoval: true, assistantReady: true, isRefreshingAttention: true, showsReadProgress: false)
        #expect(model.working && model.status == "Checking review" && model.nextStep == nil)
        #expect(model.activityEffect == nil)
        #expect(model.actionsBlocked && model.actionLabel == nil)
    }

    @Test(arguments: ["publishing", "approving", "conflict", "pipeline"])
    func realActionsKeepTheirProgressDuringQuietBackgroundReads(_ stage: String) {
        let model = presentation(stage, showsReadProgress: false)
        #expect(model.working && model.status != nil)
        #expect(model.actionsBlocked)
    }

    @Test(arguments: [
        ("publishing", "Publishing comments"), ("approving", "Approving MR"),
        ("replies", "Checking replies"), ("feedback", "Checking whether reviewer comments are addressed"),
        ("ai", "Assessing AI assistance"), ("readiness", "Checking review readiness"),
        ("conflict", "Preparing conflict fix"), ("pipeline", "Handling pipeline")
    ])
    func showsTheCurrentCheckWithoutInventingAHumanTask(stage: String, expected: String) {
        let model = presentation(stage)
        #expect(model.working)
        let usesAgent = !["publishing", "approving", "pipeline"].contains(stage)
        #expect(model.status == expected + (usesAgent ? " · Codex" : ""))
        #expect(model.humanAction == nil && model.actionLabel == nil)
    }

    @Test(arguments: [
        ("review", "Running review"), ("followUp", "Handling feedback"),
        ("conflict", "Resolving conflicts"), ("conflictReceipt", "Resolving conflicts"), ("pipeline", "Handling pipeline"), ("unknown", "Running agent")
    ])
    func runningJobsIdentifyTheirTaskWithoutParsingAgentText(stage: String, expected: String) {
        let model = presentation(stage, state: .running)
        #expect(model.status == expected + " · Codex")
        #expect(model.activityEffect == .agent)
    }

    @Test(arguments: ["review", "followUp", "pipeline", "conflict", "unknown"])
    func queuedJobsDoNotClaimThatTheAgentHasStarted(stage: String) {
        let model = presentation(stage, state: .queued)
        #expect(model.status == "Queued for agent · Codex")
        #expect(model.activityEffect == .agent)
    }
}
