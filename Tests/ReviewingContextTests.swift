import Foundation
import MergeTetherRemote
import Testing
@testable import MergeTether

@MainActor
struct ReviewingContextTests {
    private func request(draft: Bool = false, discussionsResolved: Bool? = nil) throws -> GitLabMergeRequest {
        try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(#"{"project_id":1,"iid":2,"author":{"id":7,"username":"alice","name":"Alice Author"},"title":"Example","web_url":"https://gitlab.example.test/group/repo/-/merge_requests/2","state":"opened","draft":\#(draft),"sha":"abc","source_branch":"feature","target_branch":"main","labels":[],"blocking_discussions_resolved":\#(discussionsResolved.map(String.init) ?? "null")}"#.utf8))
    }
    private func item() throws -> MergeRequestAttentionMonitor.Item {
        let request = try request()
        return .init(id: .init(projectID: 1, iid: 2), title: request.title, url: request.webURL, mergeRequest: request)
    }
    private func note(_ id: Int?, user: Int?, resolved: Bool = false, system: Bool = false) -> GitLabMergeRequestDiscussion.Note {
        .init(id: id, author: user.map { .init(id: $0, username: "user\($0)", name: nil) },
              system: system, resolvable: true, resolved: resolved, resolvedBy: nil, body: "Comment")
    }
    private func row(_ item: MergeRequestAttentionMonitor.Item, job: AssistantAutomationRunner.Handoff? = nil,
                     intents: [MRTodoIntent] = [], humanAttention: Bool? = nil) -> MergeRequestBoardSnapshot.Row {
        .init(item: item, latestJob: job, intents: intents,
            attentionPresentation: .init(evidence: item, humanActionRequired: humanAttention, verifiesFeedback: false))
    }
    private func reviewJob(_ state: AssistantJobExecution.State) -> AssistantAutomationRunner.Handoff {
        .init(id: UUID(), key: .init(assistant: .codex,
            work: .init(host: "gitlab.example.test", projectID: 1, iid: 2), username: "me", workspace: "", access: .gitLabRead),
              title: "Review", prompt: "", createdAt: Date(), allowsPush: false,
              execution: .init(state: state), workflow: .review, expectedHeadSHA: "abc")
    }

    private func card(_ row: MergeRequestBoardSnapshot.Row, viewer: String = "me",
                      checking: Bool = false) -> MRCardPresentation {
        .init(row: row, reviewingContext: .init(row: row, workflowState: checking ? .running : nil,
            checkingReviewChange: checking, viewerUsername: viewer), allowsRemoval: true, assistantReady: true)
    }

    @Test(arguments: [true, false])
    func legacyApprovalRequiresEvidenceItFollowsTheCurrentDiff(_ current: Bool) async throws {
        let fixture = try ApprovalFixture()
        defer { fixture.close() }
        let legacy = SettingsManager(defaults: fixture.defaults)
        legacy.autoPublishOptOuts.insert(fixture.target)
        #expect(legacy.save())
        fixture.approvalTime = current ? "2026-01-01T12:00:00Z" : "2026-01-01T10:00:00Z"

        let monitor = fixture.monitor()
        await fixture.refresh(monitor)

        #expect(monitor.currentOpenItems.first?.reviewingProgress == (current ? .current : .needsReview))
        #expect(fixture.gitlab.requests.allSatisfy { $0.method == "GET" })
    }

    @Test(arguments: [false, true])
    func identicalPatchAfterApprovalKeepsTheApprovalAcrossRestartsWithoutRunningAnAgent(existingReview: Bool) async throws {
        let fixture = try ApprovalFixture()
        defer { fixture.close() }
        fixture.head = String(repeating: "a", count: 40)
        fixture.base = String(repeating: "c", count: 40)
        let user = GitLabAuthenticatedUser(id: fixture.userID, username: fixture.target.username)
        if existingReview {
            // The previous release saved the reviewed diff before the approval.
            try await fixture.recordCoveringReview(user: user)
            #expect(fixture.gitlab.requests.contains { $0.endpoint.hasSuffix("/raw_diffs") })
        }
        let settings = SettingsManager(defaults: fixture.defaults)
        settings.automation.applyPreset(.full, for: .codex)
        let attention = fixture.monitor(settings: settings)
        let automation = MergeWorkflowAutomation(settings: settings, glab: fixture.glab, jobCoordinator: fixture.coordinator)
        automation.canStartAssistant = { false }
        await fixture.refresh(attention)
        let approved = try #require(settings.approvalBaseline(for: fixture.target, user: user))
        if !existingReview {
            automation.observe([], host: fixture.target.host, user: user)
            try await automation.waitForAdmissions()
        }

        fixture.head = String(repeating: "b", count: 40)
        fixture.diffTime = "2026-01-02T11:00:00Z"
        fixture.hasNewComment = true
        automation.observe([], host: fixture.target.host, user: user)
        try await automation.waitForAdmissions()

        let restored = SettingsManager(defaults: fixture.defaults)
        let restarted = fixture.monitor(settings: restored)
        await fixture.refresh(restarted)
        let item = try #require(restarted.currentOpenItems.first)
        #expect(item.reviewingProgress == .current)
        let snapshot = row(item)
        let model = MRCardPresentation(row: snapshot,
            reviewingContext: ReviewingContext(row: snapshot, viewerUsername: user.username),
            allowsRemoval: true, assistantReady: true)
        #expect(model.showsReviewApprovalOutline)
        #expect(model.boardPrimary == .none)
        #expect(restored.approvalBaseline(for: fixture.target, user: user)?.reviewedTarget == approved.reviewedTarget)
        #expect(restored.workflowActivity.map(\.state) == [.skipped])
        #expect(restored.workflowActivity.first?.event.reviewUpdateReasons == [.noRelevantChanges])
        #expect(restored.workflowActivity.first?.summary?.contains("since your approval") == true)
        #expect(restored.assistantHandoffs.isEmpty)
        #expect(fixture.gitlab.requests.allSatisfy { $0.method == "GET" })
    }

    @Test func aNewBlockerPausesMergeAndOffersRemovalUntilTheAuthorFixesIt() async throws {
        let fixture = try ApprovalFixture()
        defer { fixture.close() }
        let accepted = String(repeating: "a", count: 40)
        fixture.head = accepted
        fixture.base = String(repeating: "c", count: 40)
        let settings = SettingsManager(defaults: fixture.defaults)
        settings.automation.applyPreset(.full, for: .codex)
        let attention = fixture.monitor(settings: settings)
        await fixture.refresh(attention)
        var compared: [String] = []
        let automation = MergeWorkflowAutomation(settings: settings, glab: fixture.glab, jobCoordinator: fixture.coordinator,
            verifyReviewChange: { _, _ in
                Issue.record("Material edits already require a focused review")
                throw StructuredVerifierCLI.Failure.invalidEvidence
            }, reviewAfterApproval: { input, _ in
                compared.append(input.change.reviewedHead)
                #expect(input.change.currentHead == fixture.head)
                #expect(input.change.paths == ["Client.swift"])
                let broken = fixture.patch.contains("deleteAll()")
                return .init(reviewedHead: input.change.reviewedHead, currentHead: input.change.currentHead,
                    decision: broken ? .blocker : .clear, path: broken ? "Client.swift" : nil,
                    introducedChange: broken ? "The new call deletes all records." : nil,
                    impact: broken ? "Reading one record erases the entire database." : nil)
            })
        automation.canStartAssistant = { true }
        let user = GitLabAuthenticatedUser(id: fixture.userID, username: fixture.target.username)
        func observe() async throws {
            automation.observe([], host: fixture.target.host, user: user)
            try await automation.waitForAdmissions()
            await fixture.refresh(attention)
        }
        try await observe()
        fixture.head = String(repeating: "b", count: 40)
        fixture.diffTime = "2026-01-02T11:00:00Z"
        fixture.patch = fixture.patch.replacingOccurrences(of: "call()", with: "deleteAll()")
        try await observe()
        try await observe()
        #expect(compared == [accepted])
        let snapshot = row(try #require(attention.currentOpenItems.first))
        let model = MRCardPresentation(row: snapshot,
            reviewingContext: ReviewingContext(row: snapshot, viewerUsername: user.username),
            allowsRemoval: true, assistantReady: true)
        #expect(!model.showsReviewApprovalOutline)
        #expect(model.boardPrimary == .workflow)
        #expect(model.suggestsApprovalRemoval)
        #expect(model.boardFocus().approvalNotice == nil)
        let summary = try #require(model.boardFocus().summary)
        #expect(summary.kind == .blocker)
        #expect(summary.title == "Regression detected since your approval")
        #expect(summary.context?.contains("Your approval still counts") == true)
        #expect(summary.detail?.contains("erases the entire database") == true)
        #expect(summary.detail?.contains("Client.swift") == true)
        #expect(attention.personalApprovalAction(for: snapshot) == .remove)
        var job = reviewJob(.running)
        job.expectedHeadSHA = fixture.head
        let working = card(row(snapshot.item, job: job))
        #expect(working.boardFocus().approvalNotice == summary)
        #expect(working.boardFocus().summary == nil)
        #expect(working.boardPrimary == .stop)
        var remote = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(snapshot.item, account: "me@host"), model: model)
        remote.actions = [.init(id: "remove", kind: .removeApproval, token: "1"), .init(id: "approve", kind: .personalApprove, token: "2")]
        RemoteBoardAdapter.projectBoardActions(&remote, model: model)
        #expect(remote.presentation?.reviewSummary == summary)
        #expect(remote.detail.contains("erases the entire database"))
        #expect(remote.primaryCTA?.actionID == "remove")
        #expect(remote.needsAttention == true)
        var stale = snapshot
        stale.evidenceMatchesCatalogContext = false
        let outdated = MRCardPresentation(row: stale,
            reviewingContext: ReviewingContext(row: stale, viewerUsername: user.username),
            allowsRemoval: true, assistantReady: true)
        #expect(!outdated.suggestsApprovalRemoval && outdated.boardFocus().summary == nil)
        func alerts(_ row: MergeRequestBoardSnapshot.Row) -> Bool {
            let projected = BoardAttentionPresenter.project(.init(
                account: .init(host: fixture.target.host, username: user.username, revision: 1),
                host: fixture.target.host, username: user.username, rows: [
                    .init(row: row, item: row.presented, confirmationState: nil, busy: false,
                          automaticDraftIDs: [], checking: false, automaticIntentIDs: [])
                ], proposals: [], otherTodos: [], inboxLoading: false, assessingMentionNoteIDs: [],
                assistantReady: true, assistantPreparing: true))
            return UserAttentionSnapshot(candidates: projected.candidates).hasAttention
        }
        #expect(alerts(snapshot))
        #expect(!alerts(stale))
        let restored = SettingsManager(defaults: fixture.defaults)
        #expect(restored.approvalBaseline(for: fixture.target, user: user)?.blocksAutomaticMerge == true)
        #expect(!settings.assistantHandoffs.contains { $0.workflow == .review })

        fixture.head = String(repeating: "d", count: 40)
        fixture.patch = fixture.patch.replacingOccurrences(of: "deleteAll()", with: "readOne()")
        try await observe()
        #expect(compared == [accepted, accepted])
        let fixed = try #require(settings.approvalBaseline(for: fixture.target, user: user))
        #expect(fixed.reviewedTarget.headSHA == accepted)
        #expect(!fixed.blocksAutomaticMerge)
        #expect(attention.currentOpenItems.first?.reviewingProgress == .current)
        // A force-push can revisit the same pair of heads more than once.
        for _ in 0..<2 {
            fixture.head = String(repeating: "b", count: 40)
            fixture.patch = fixture.patch.replacingOccurrences(of: "readOne()", with: "deleteAll()")
            try await observe()
            #expect(settings.approvalBaseline(for: fixture.target, user: user)?.blocksAutomaticMerge == true)
            fixture.head = String(repeating: "d", count: 40)
            fixture.patch = fixture.patch.replacingOccurrences(of: "deleteAll()", with: "readOne()")
            try await observe()
            #expect(settings.approvalBaseline(for: fixture.target, user: user)?.blocksAutomaticMerge == false)
        }
        #expect(settings.assistantHandoffs.isEmpty)
        #expect(fixture.gitlab.requests.allSatisfy { $0.method == "GET" })
    }

    @Test(arguments: [true, false])
    func losingTheVoteDoesNotResolveAConfirmedProblemOrPermitReapprovalOfTheSameHead(manual: Bool) async throws {
        let fixture = try ApprovalFixture()
        defer { fixture.close() }
        fixture.head = String(repeating: "a", count: 40)
        fixture.base = String(repeating: "c", count: 40)
        let settings = SettingsManager(defaults: fixture.defaults)
        settings.automation.applyPreset(.full, for: .codex)
        let attention = fixture.monitor(settings: settings)
        await fixture.refresh(attention)
        let user = GitLabAuthenticatedUser(id: fixture.userID, username: fixture.target.username)
        var saved = try #require(settings.approvalBaseline(for: fixture.target, user: user))
        fixture.head = String(repeating: "b", count: 40)
        fixture.diffTime = "2026-01-02T11:00:00Z"
        let request = try await fixture.glab.fetchMergeRequest(projectID: 1, iid: 2, host: fixture.target.host)
        #expect(attention.autoApproveApplies(to: request, host: fixture.target.host, username: user.username))
        saved.postApprovalReview = try #require(PostApprovalReview(request: request,
            outcome: .blocker(.init(path: "Client.swift", introducedChange: "Removed a check.", impact: "An empty list crashes the app."))))
        #expect(settings.setApprovalBaseline(saved, for: fixture.target, user: user))
        #expect(settings.save())
        if manual {
            await fixture.refresh(attention)
            let result = await attention.changePersonalApproval(.remove, for: request, accountRevision: fixture.glab.accountRevision)
            try #require(result == .completed)
        } else {
            fixture.approvalTime = nil
            await fixture.refresh(attention)
        }
        #expect(settings.approvalBaseline(for: fixture.target, user: user)?.blocksAutomaticMerge == true)
        #expect(!attention.autoApproveApplies(to: request, host: fixture.target.host, username: user.username))
        let item = try #require(attention.currentOpenItems.first)
        #expect(attention.personalApprovalAction(for: row(item)) != .remove)

        func checkLoss(_ item: MergeRequestAttentionMonitor.Item) throws {
            let model = card(row(item))
            let notice = try #require(model.boardFocus().approvalNotice)
            var preview = BoardLaunchSnapshot.Card(requestID: item.id, url: item.url, title: item.title)
            preview.approvalNotice = model.boardFocus().approvalChange
            let encoded = try PropertyListEncoder().encode(preview)
            let restored = try PropertyListDecoder().decode(BoardLaunchSnapshot.Card.self, from: encoded)
            #expect(restored.approvalNotice?.remote == notice)
            #expect(notice.kind == .blocker)
            #expect(notice.title == (manual ? "Approval withdrawn after a regression"
                : "Regression detected since your approval"))
            #expect(notice.detail == "An empty list crashes the app.\nClient.swift — Removed a check.")
            #expect(notice.context?.contains("needs a fix") == true)
            #expect(notice.context?.contains("auto-merge") == true)
            #expect(notice.context?.contains("private") == true)
            if !manual { #expect(notice.context?.contains("no longer counts") == true) }
            #expect(!model.suggestsApprovalRemoval && !model.showsReviewApprovalOutline)
            let remote = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "me@host"), model: model)
            #expect(remote.presentation?.approvalNotice == notice)
            #expect(card(row(item), viewer: "other").boardFocus().approvalNotice == nil)
            var stale = row(item)
            stale.evidenceMatchesCatalogContext = false
            #expect(card(stale).boardFocus().approvalNotice == nil)
        }
        try checkLoss(item)
        let restored = SettingsManager(defaults: fixture.defaults)
        let restarted = fixture.monitor(settings: restored)
        await fixture.refresh(restarted)
        try checkLoss(try #require(restarted.currentOpenItems.first))

        // A tracked review can leave the assigned-reviewer list without leaving the board.
        restored.mrLifecycleLedger.record(request, for: fixture.target)
        fixture.listed = false
        await fixture.refresh(restarted)
        try checkLoss(try #require(restarted.currentOpenItems.first))
        fixture.listed = true

        fixture.base = String(repeating: "e", count: 40)
        await fixture.refresh(restarted)
        let changedBase = try #require(restarted.currentOpenItems.first)
        #expect(card(row(changedBase)).boardFocus().approvalNotice?.kind != .blocker)

        fixture.head = String(repeating: "d", count: 40)
        fixture.diffTime = "2026-01-03T11:00:00Z"
        await fixture.refresh(attention)
        let changedHead = try #require(attention.currentOpenItems.first)
        #expect(card(row(changedHead)).boardFocus().approvalNotice?.kind != .blocker)
        fixture.approvalTime = "2026-01-03T12:00:00Z"
        await fixture.refresh(attention)
        #expect(settings.approvalBaseline(for: fixture.target, user: user)?.blocksAutomaticMerge == false)
        #expect(attention.currentOpenItems.first?.reviewingProgress == .current)
        let approved = try #require(attention.currentOpenItems.first)
        #expect(card(row(approved)).boardFocus().approvalNotice == nil)
        let writes = fixture.gitlab.requests.filter { $0.method != "GET" }
        #expect(writes.map(\.endpoint) == (manual ? ["/projects/1/merge_requests/2/unapprove"] : []))
    }

    @Test func resetExplainsARepeatReviewWithoutClaimingARegression() async throws {
        let fixture = try ApprovalFixture()
        defer { fixture.close() }
        let monitor = fixture.monitor()
        await fixture.refresh(monitor)
        fixture.approvalTime = nil
        fixture.metadataChange = "reset approvals from @me"
        fixture.head = "def"
        await fixture.refresh(monitor)
        let item = try #require(monitor.currentOpenItems.first)
        let model = card(row(item))
        let notice = try #require(model.boardFocus().approvalNotice)
        #expect(notice.kind == .context)
        #expect(notice.title == "GitLab reset your approval")
        #expect(notice.detail == nil)
        #expect(!model.suggestsApprovalRemoval)
        #expect(model.boardFocus().summary?.kind == .action)

        var job = reviewJob(.running)
        job.expectedHeadSHA = fixture.head
        let checking = card(row(item, job: job))
        #expect(checking.reviewingContext.status == .running)
        #expect(checking.boardFocus().approvalNotice == notice)
        #expect(checking.boardFocus().summary == nil)
        #expect(RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "me@host"),
            model: checking).presentation?.approvalNotice == notice)
        #expect(card(row(item), checking: true).boardFocus().approvalNotice == notice)
        fixture.metadataChange = "reset approvals from @me-too"
        await fixture.refresh(monitor)
        let unknown = card(row(try #require(monitor.currentOpenItems.first)))
        #expect(unknown.boardFocus().approvalNotice?.title == "Your approval no longer counts")

        fixture.metadataChange = "reset approvals from @me"
        fixture.approvalTime = "2026-01-03T12:00:00Z"
        await fixture.refresh(monitor)
        let newer = try #require(monitor.currentOpenItems.first)
        #expect(card(row(newer)).boardFocus().approvalNotice == nil)
        fixture.approvalTime = nil
        await fixture.refresh(monitor)
        let lostAgain = try #require(monitor.currentOpenItems.first)
        #expect(card(row(lostAgain)).boardFocus().approvalNotice?.title == "Your approval no longer counts")
        fixture.approvalReadFails = true
        await fixture.refresh(monitor)
        let unreadable = try #require(monitor.currentOpenItems.first)
        #expect(card(row(unreadable)).boardFocus().approvalNotice == nil)
        #expect(fixture.gitlab.requests.allSatisfy { $0.method == "GET" })
    }

    @Test(arguments: ["rebase", "escalate", "changedBase", "uncertain", "push", "withdraw", "newApproval", "disabled", "preview"])
    func postApprovalChecksPreserveEvidenceAndDoNotLaunchOrdinaryReview(_ scenario: String) async throws {
        let fixture = try ApprovalFixture()
        defer { fixture.close() }
        fixture.head = String(repeating: "a", count: 40)
        fixture.base = String(repeating: "c", count: 40)
        let settings = SettingsManager(defaults: fixture.defaults)
        settings.automation.applyPreset(.full, for: .codex)
        if scenario == "preview" { settings.automation.workflowRules[.reviewUpdate].mode = .preview }
        let attention = fixture.monitor(settings: settings)
        await fixture.refresh(attention)
        let user = GitLabAuthenticatedUser(id: fixture.userID, username: fixture.target.username)
        var replayChecks = 0, privateReviews = 0
        let automation = MergeWorkflowAutomation(settings: settings, glab: fixture.glab, jobCoordinator: fixture.coordinator,
            verifyReviewChange: { input, _ in
                replayChecks += 1
                return .init(reviewedHead: input.change.reviewedHead, currentHead: input.change.currentHead,
                    decision: scenario == "escalate" ? .review : .skip, locations: [])
            }, reviewAfterApproval: { input, _ in
                privateReviews += 1
                if scenario == "push" { fixture.head = String(repeating: "d", count: 40) }
                if scenario == "withdraw" { fixture.approvalTime = nil }
                if scenario == "newApproval" { fixture.approvalTime = "2026-01-03T12:00:00Z" }
                if scenario == "disabled" { settings.automation.workflowRules[.reviewUpdate].mode = .off }
                return .init(reviewedHead: input.change.reviewedHead, currentHead: input.change.currentHead,
                    decision: scenario == "uncertain" ? .uncertain : .clear, path: nil, introducedChange: nil, impact: nil)
            })
        automation.canStartAssistant = { true }
        automation.observe([], host: fixture.target.host, user: user)
        try await automation.waitForAdmissions()
        fixture.head = String(repeating: "b", count: 40)
        fixture.diffTime = "2026-01-02T11:00:00Z"
        let replay = ["rebase", "escalate", "changedBase"].contains(scenario)
        if scenario == "changedBase" {
            fixture.base = String(repeating: "e", count: 40)
        } else if replay {
            fixture.patch = fixture.patch.replacingOccurrences(of: "@@ -1 +1 @@", with: "@@ -3 +3 @@")
        } else {
            fixture.patch = fixture.patch.replacingOccurrences(of: "call()", with: "changed()")
        }
        automation.observe([], host: fixture.target.host, user: user)
        try await automation.waitForAdmissions()
        let baseline = try #require(settings.approvalBaseline(for: fixture.target, user: user))
        #expect(replayChecks == (replay ? 1 : 0))
        #expect(privateReviews == (["preview", "rebase", "changedBase"].contains(scenario) ? 0 : 1))
        if scenario == "uncertain" {
            #expect(baseline.postApprovalReview?.outcome == .unverified)
        } else if replay {
            #expect(baseline.postApprovalReview?.outcome == (scenario == "escalate" ? .clear : .unchanged))
        } else {
            #expect(baseline.postApprovalReview == nil)
        }
        if scenario == "uncertain" || scenario == "preview" {
            await fixture.refresh(attention)
            let snapshot = row(try #require(attention.currentOpenItems.first))
            let model = MRCardPresentation(row: snapshot,
                reviewingContext: ReviewingContext(row: snapshot, viewerUsername: user.username),
                allowsRemoval: true, assistantReady: true)
            #expect(!model.showsReviewApprovalOutline && !model.suggestsApprovalRemoval)
            #expect(model.boardFocus().summary?.showsChangesLink == true)
            let checking = card(snapshot, checking: true)
            #expect(checking.boardFocus().approvalNotice?.title == "Checking changes since your approval")
            #expect(checking.boardFocus().approvalNotice?.context == "Your approval still counts.")
            #expect(checking.boardFocus().summary == nil)
            #expect(model.reviewingContext.nextStep != .runReview)
        }
        #expect(settings.assistantHandoffs.isEmpty)
        #expect(fixture.gitlab.requests.allSatisfy { $0.method == "GET" })
    }

    @Test(arguments: ["head", "target", "base", "title", "markdownTitle"])
    func persistedApprovalBecomesStaleAfterDiffChanges(_ change: String) async throws {
        let fixture = try ApprovalFixture()
        defer { fixture.close() }
        let initial = fixture.monitor()
        await fixture.refresh(initial)
        #expect(initial.currentOpenItems.first?.reviewingProgress == .current)

        let restarted = fixture.monitor()
        fixture.diffReadFails = true
        await fixture.refresh(restarted)
        #expect(restarted.currentOpenItems.first?.reviewingProgress == .current)

        switch change {
        case "head": fixture.head = "def"
        case "target":
            fixture.branch = "release"
            fixture.metadataChange = "changed target branch from `main` to `release`"
        case "title":
            fixture.title = "Edited title"
            fixture.metadataChange = "<p>changed title from Example to Edited title</p>"
        case "markdownTitle":
            fixture.title = "Edited title"
            fixture.metadataChange = "changed title from **{-Example-}** to **{+Edited title+}**"
        default: fixture.base = "new-base"
        }
        fixture.diffReadFails = false
        if fixture.metadataChange == nil { fixture.diffTime = "2026-01-02T11:00:00Z" }
        let changedWhileClosed = fixture.monitor()
        await fixture.refresh(changedWhileClosed)
        #expect(changedWhileClosed.currentOpenItems.first?.reviewingProgress == .needsReview)
        let updated = try #require(changedWhileClosed.currentOpenItems.first)
        let expectedReason = switch change {
        case "head": "Source commit (HEAD) changed"
        case "title", "markdownTitle": "MR title or description changed"
        default: "MR target or diff base changed"
        }
        let snapshot = row(updated)
        let card = MRCardPresentation(row: snapshot,
            reviewingContext: ReviewingContext(row: snapshot, viewerUsername: fixture.target.username),
            allowsRemoval: true, assistantReady: true)
        #expect(card.nextStep == expectedReason)
        #expect(!card.showsReviewApprovalOutline)

        fixture.approvalTime = "2026-01-02T10:00:00Z"
        await fixture.refresh(changedWhileClosed)
        #expect(changedWhileClosed.currentOpenItems.first?.reviewingProgress == .needsReview)

        fixture.approvalTime = "2026-01-02T12:00:00Z"
        await fixture.refresh(changedWhileClosed)
        #expect(changedWhileClosed.currentOpenItems.first?.reviewingProgress == .current)
        #expect(fixture.gitlab.requests.allSatisfy { $0.method == "GET" })
    }

    @Test func switchingAccountsDoesNotReuseTheOtherReviewersBaseline() async throws {
        let fixture = try ApprovalFixture()
        defer { fixture.close() }
        let monitor = fixture.monitor()
        await fixture.refresh(monitor)
        #expect(monitor.currentOpenItems.first?.reviewingProgress == .current)

        // A rename keeps the same GitLab user, so the approval still counts.
        fixture.diffReadFails = true
        fixture.glab.currentUsername = "renamed"
        await fixture.refresh(monitor)
        #expect(monitor.currentOpenItems.first?.reviewingProgress == .current)

        // The inbox pass notices a different GitLab user behind the original username.
        fixture.glab.currentUsername = fixture.target.username
        fixture.userID = 6
        _ = try await fixture.glab.refreshAuthenticatedAccount()
        await fixture.refresh(monitor)
        #expect(monitor.currentOpenItems.first?.reviewingProgress == .needsReview)

        fixture.userID = 5
        _ = try await fixture.glab.refreshAuthenticatedAccount()
        await fixture.refresh(monitor)
        #expect(monitor.currentOpenItems.first?.reviewingProgress == .current)
    }

    @Test func changedCommentsAtTheSameHeadExplainTheReviewActionOnMacAndPhone() async throws {
        let fixture = try ApprovalFixture()
        defer { fixture.close() }
        fixture.approvalTime = nil
        let request = try await fixture.glab.fetchMergeRequest(projectID: 1, iid: 2, host: fixture.target.host)
        try fixture.recordReview(of: request)
        let monitor = fixture.monitor()
        await fixture.refresh(monitor)
        #expect(monitor.currentOpenItems.first?.reviewingProgress == .current)

        fixture.hasNewComment = true
        await fixture.refresh(monitor)
        let item = try #require(monitor.currentOpenItems.first)
        let snapshot = row(item)
        let card = MRCardPresentation(row: snapshot, reviewingContext: ReviewingContext(row: snapshot),
            allowsRemoval: true, assistantReady: true)
        let phone = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "me@host"), model: card)
        #expect(item.mergeRequest?.sha == request.sha)
        #expect(card.reviewingContext.nextStep == .runReview)
        #expect(card.nextStep == "Discussion content changed")
        #expect(phone.presentation?.steps == nil)
        #expect(phone.presentation?.reviewSummary?.title == "Review required")
        #expect(phone.presentation?.reviewSummary?.context == "Discussion content changed")
        #expect(phone.boardNextStep == nil)
        #expect(phone.visibleNextStep == card.nextStep)
    }

    @Test(arguments: ["merged", "closed", "failed"])
    func onlyConfirmedTerminalReadRemovesApprovalBaseline(_ outcome: String) async throws {
        let fixture = try ApprovalFixture()
        defer { fixture.close() }
        await fixture.refresh(fixture.monitor())

        fixture.listed = false
        fixture.state = outcome == "merged" ? "merged" : "closed"
        fixture.requestReadFails = outcome == "failed"
        let cleanup = fixture.monitor()
        await fixture.refresh(cleanup)
        #expect(!cleanup.hasError)
        #expect(fixture.gitlab.requests.filter { $0.endpoint == "/projects/1/merge_requests/2" }.count >= 2)

        fixture.listed = true
        fixture.state = "opened"
        fixture.requestReadFails = false
        fixture.diffReadFails = true
        let reopened = fixture.monitor()
        await fixture.refresh(reopened)
        #expect(reopened.currentOpenItems.first?.reviewingProgress == (outcome == "failed" ? .current : .needsReview))
    }

    @Test func aFailedApprovalReadKeepsTheBaselineUntilWithdrawalIsObserved() async throws {
        let fixture = try ApprovalFixture()
        defer { fixture.close() }
        let monitor = fixture.monitor()
        await fixture.refresh(monitor)
        #expect(monitor.currentOpenItems.first?.reviewingProgress == .current)

        fixture.approvalReadFails = true
        await fixture.refresh(monitor)
        fixture.approvalReadFails = false
        fixture.diffReadFails = true
        await fixture.refresh(monitor)
        #expect(monitor.currentOpenItems.first?.reviewingProgress == .current)

        let approvedAt = fixture.approvalTime
        fixture.approvalTime = nil
        await fixture.refresh(monitor)
        fixture.approvalTime = approvedAt
        let restarted = fixture.monitor()
        await fixture.refresh(restarted)
        #expect(restarted.currentOpenItems.first?.reviewingProgress == .needsReview)
    }

    @MainActor
    private final class ApprovalFixture {
        let target = MRAutomationScope.Target.mergeRequest(host: "gitlab.example.test", username: "me", projectID: 1, iid: 2)
        let defaults: UserDefaults
        let gitlab = InMemoryGitLab()
        let glab: GlabService
        let coordinator: AssistantJobCoordinator
        private let suite = "ReviewingContextTests.\(UUID())"
        private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        var head = "abc"
        var branch = "main"
        var base = "base"
        var title = "Example"
        var state = "opened"
        var userID = 5
        var listed = true
        var diffTime = "2026-01-01T11:00:00Z"
        var metadataChange: String?
        var approvalTime: String? = "2026-01-01T12:00:00Z"
        var diffReadFails = false
        var requestReadFails = false
        var approvalReadFails = false
        var hasNewComment = false
        var patch = "diff --git a/Client.swift b/Client.swift\n--- a/Client.swift\n+++ b/Client.swift\n@@ -1 +1 @@\n-old()\n+call()\n"

        init() throws {
            defaults = try #require(UserDefaults(suiteName: suite))
            coordinator = AssistantJobCoordinator(healthStore: AssistantCLIHealthStore(defaults: defaults))
            glab = gitlab.service(host: target.host, username: target.username)
            gitlab.handler = { [unowned self] command in
                let refs = #", "diff_refs":{"base_sha":"\#(base)","head_sha":"\#(head)","start_sha":"start"}"#
                let mr = #"{"project_id":1,"iid":2,"author":{"id":7,"username":"alice","name":"Alice"},"title":"\#(title)","web_url":"https://gitlab.example.test/group/repo/-/merge_requests/2","state":"\#(state)","draft":false,"sha":"\#(head)","source_branch":"feature","target_project_id":1,"target_branch":"\#(branch)","labels":[]"#
                let username = glab.currentUsername ?? target.username
                switch command.endpoint {
                case "/user": return InMemoryGitLab.output(#"{"id":\#(userID),"username":"\#(username)"}"#)
                case let path where path.hasPrefix("/merge_requests?"):
                    return InMemoryGitLab.output(!listed || path.contains("created_by_me") ? "[]" : "[\(mr)}]")
                case "/projects/1/merge_requests/2":
                    if requestReadFails { throw GlabError.unknown("MR read failed") }
                    return InMemoryGitLab.output(mr + refs + "}")
                case "/projects/1/merge_requests/2/raw_diffs":
                    return InMemoryGitLab.output(patch)
                case let path where path.hasPrefix("/projects/1/merge_requests/2/reviewers?"):
                    return InMemoryGitLab.output(#"[{"user":{"id":\#(userID),"username":"\#(username)"},"state":"approved"}]"#)
                case "/projects/1/merge_requests/2/approvals":
                    if approvalReadFails { throw GlabError.unknown("approval read failed") }
                    let approval = approvalTime.map { #"{"user":{"id":\#(userID),"username":"\#(username)"},"approved_at":"\#($0)"}"# } ?? ""
                    return InMemoryGitLab.output(#"{"project_id":1,"iid":2,"approvals_required":1,"approvals_left":0,"approved_by":[\#(approval)]}"#)
                case "/projects/1/merge_requests/2/unapprove":
                    approvalTime = nil
                    return InMemoryGitLab.output(#"{"project_id":1,"iid":2,"approvals_required":1,"approvals_left":1,"approved_by":[]}"#)
                case "/projects/1/merge_requests/2/versions?per_page=1":
                    if diffReadFails { throw GlabError.unknown("diff read failed") }
                    return InMemoryGitLab.output(#"[{"head_commit_sha":"\#(head)","base_commit_sha":"\#(base)","start_commit_sha":"start","created_at":"\#(diffTime)"}]"#)
                case let path where path.hasPrefix("/projects/1/merge_requests/2/discussions"):
                    if let metadataChange {
                        return InMemoryGitLab.output(#"[{"id":"metadata","notes":[{"id":4,"system":true,"body":"\#(metadataChange)","created_at":"2026-01-02T11:00:00Z"}]}]"#)
                    }
                    if hasNewComment {
                        return InMemoryGitLab.output(#"[{"id":"discussion","notes":[{"id":4,"system":false,"author":{"id":7},"body":"Additional context"}]}]"#)
                    }
                    return InMemoryGitLab.output("[]")
                default: return InMemoryGitLab.output("[]")
                }
            }
        }

        func monitor(settings: SettingsManager? = nil) -> MergeRequestAttentionMonitor {
            .init(glab: glab, settings: settings ?? SettingsManager(defaults: defaults), verdictDirectory: directory,
                  provenanceDirectory: directory, canAutomate: { _ in false })
        }

        func recordCoveringReview(user: GitLabAuthenticatedUser) async throws {
            let original = approvalTime
            approvalTime = nil
            defer { approvalTime = original }
            let request = try await glab.fetchMergeRequest(projectID: 1, iid: 2, host: target.host)
            try recordReview(of: request)
            let monitor = MergeWorkflowMonitor(defaults: defaults, verdictDirectory: directory)
            await monitor.poll(glab: glab, host: target.host, user: user, authored: [], enabled: [.reviewUpdate],
                               reviewSLA: 3600) { events in
                #expect(events.isEmpty)
                return true
            }
        }

        func recordReview(of request: GitLabMergeRequest) throws {
            try ReviewVerdictStore.saveAuthenticatedVerdict(.init(version: 1, host: target.host, projectID: 1, iid: 2,
                headSHA: head, verdict: .noObjections, discussionFingerprint: ReviewVerdict.fingerprint([]),
                username: target.username, userID: userID, semanticContextFingerprint: request.semanticContextFingerprint),
                in: directory)
        }

        func refresh(_ monitor: MergeRequestAttentionMonitor) async {
            await withCheckedContinuation { continuation in
                monitor.onRefreshed = {
                    monitor.onRefreshed = nil
                    continuation.resume()
                }
                monitor.refresh(host: target.host, username: glab.currentUsername ?? target.username, todos: [])
            }
        }

        func close() {
            gitlab.close()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    @Test func detailsShowOneTaskRowPerKindPreferringRunningThenFailedWork() throws {
        let request = try request()
        func intent(_ kind: MRTodoIntent.Kind, _ state: MRTodoIntent.State) -> MRTodoIntent {
            .init(id: UUID(), target: .init(host: "gitlab.example.test", username: "me", projectID: 1, iid: 2),
                kind: kind, state: state, todoIDs: [], noteIDs: [], sourceEvents: [], request: request,
                headSHA: "abc", updatedAt: Date())
        }
        let pending = intent(.followUp, .pending), running = intent(.followUp, .running)
        let secondRunning = intent(.followUp, .running), failed = intent(.pipeline, .failed)
        let pipelinePending = intent(.pipeline, .pending), done = intent(.conflict, .completed)
        let visible = BoardMRIntentActions.visibleIntents([pending, running, secondRunning, pipelinePending, failed, done])
        #expect(visible.map(\.id) == [running.id, failed.id])
    }

    @Test func aFeaturedFollowUpLeavesOnlyIndependentTaskRows() throws {
        let request = try request()
        func intent(_ kind: MRTodoIntent.Kind, _ state: MRTodoIntent.State) -> MRTodoIntent {
            .init(id: UUID(), target: .init(host: "gitlab.example.test", username: "me", projectID: 1, iid: 2),
                kind: kind, state: state, todoIDs: [], noteIDs: [], sourceEvents: [], request: request,
                headSHA: "abc", updatedAt: .now)
        }
        let failedFollowUp = intent(.followUp, .failed)
        let pendingFollowUp = intent(.followUp, .pending)
        let pendingPipeline = intent(.pipeline, .pending)
        let intents = [pendingFollowUp, failedFollowUp, pendingPipeline]

        #expect(BoardMRIntentActions.visibleIntents(intents).map(\.id) == [failedFollowUp.id, pendingPipeline.id])
        #expect(BoardMRIntentActions.visibleIntents(intents, excluding: failedFollowUp.id).map(\.id) == [pendingPipeline.id])
    }

    @Test(arguments: [false, true])
    func adoptedDraftKeepsOrdinaryManualActionsWithoutStartingAutomaticWork(_ ready: Bool) throws {
        let request = try request(draft: true)
        var item = try item(); item.mergeRequest = request
        item.reviewingActivity = ReviewingActivity(discussions: [], reviewerID: 3, authorID: 7)
        let intent = MRTodoIntent(id: UUID(), target: .init(host: "gitlab.example.test", username: "me", projectID: 1, iid: 2),
            kind: .review, state: .pending, todoIDs: [5], noteIDs: [], sourceEvents: [], request: request,
            headSHA: "abc", updatedAt: Date())
        let snapshot = row(item, intents: [intent])
        let context = ReviewingContext(row: snapshot, assistantReady: ready)
        #expect(!snapshot.needsAttention)
        #expect(MRHumanAction(row: snapshot, assistantReady: false) == nil)
        #expect(context.nextStep == (ready ? .runReview : .setupAgent))
        #expect(context.actionLabel != nil)
        #expect(!context.isAutomaticProcessing)
        #expect(context.status == .waitingForReady)
        let automated = ReviewingContext(row: snapshot, workflowState: .queued,
            assistantReady: true, draftAutomationAllowed: true)
        #expect(automated.nextStep == .automaticReview && automated.isAutomaticProcessing)
    }

    @Test func unknownActivityDoesNotInventAFirstReviewOrARecentlyAddedReceipt() throws {
        let item = try item()
        let context = ReviewingContext(row: row(item))
        #expect(context.author?.username == "alice")
        #expect(context.presence == .tracked)
        #expect(context.status == .activityUnknown)
    }

    @Test func sourceRequestExplainsPresenceWithoutConfusingItsActorWithTheMRAuthor() throws {
        let item = try item()
        let todo = try GlabService.decodeTodos(Data(#"[{"id":5,"action_name":"review_requested","target_type":"MergeRequest","target_url":"https://gitlab.example.test/group/repo/-/merge_requests/2","body":"Review","state":"pending","created_at":"2026-01-01T00:00:00Z","project":{"id":1,"name_with_namespace":"Group / Repo","path_with_namespace":"group/repo"},"author":{"id":9,"username":"request-bot","name":"Request Bot"},"target":{"id":10,"iid":2,"title":"Example","state":"opened","draft":false}}]"#.utf8))[0]
        let intent = MRTodoIntent(id: UUID(), target: .init(host: "gitlab.example.test", username: "me", projectID: 1, iid: 2),
            kind: .review, state: .completed, todoIDs: [5], noteIDs: [], sourceEvents: [], request: try request(),
            headSHA: "abc", updatedAt: Date(), sourceTodo: todo)
        let context = ReviewingContext(row: row(item, intents: [intent]))
        #expect(context.author?.username == "alice")
        #expect(context.presence == .reviewRequested("request-bot"))
    }

    @Test func authorRepliesCountOnlyAfterOurLastCommentInTheSameThread() throws {
        let discussions: [GitLabMergeRequestDiscussion] = [
            .init(id: "our-thread", notes: [note(10, user: 3), note(11, user: 7)]),
            .init(id: "we-answered", notes: [note(20, user: 3), note(21, user: 7), note(22, user: 3)]),
            .init(id: "others-thread", notes: [note(30, user: 9), note(31, user: 7)]),
            .init(id: "system", notes: [note(40, user: 3), note(41, user: 7, system: true)])
        ]
        let activity = ReviewingActivity(discussions: discussions, reviewerID: 3, authorID: 7)
        #expect(activity.publishedCommentCount == 4)
        #expect(activity.openThreadCount == 3)
        #expect(activity.authorReplyCount == 1)
        #expect(activity.otherReplyCount == 0)
        #expect(activity.isComplete)
        var item = try item(); item.reviewingActivity = activity
        #expect(ReviewingContext(row: row(item)).status == .authorReplied(1))
    }

    @Test func anotherReviewersReplyDoesNotBecomeAnAuthorReply() throws {
        let activity = ReviewingActivity(discussions: [.init(id: "thread", notes: [note(10, user: 3), note(11, user: 9)])], reviewerID: 3, authorID: 7)
        #expect(activity.authorReplyCount == 0 && activity.otherReplyCount == 1)
        var item = try item(); item.reviewingActivity = activity
        #expect(ReviewingContext(row: row(item)).status == .otherReplied(1))
    }

    @Test func resolvedOwnCommentsAreStillRecordedWithoutAnOpenThread() throws {
        let activity = ReviewingActivity(discussions: [.init(id: "thread", notes: [note(10, user: 3, resolved: true)])], reviewerID: 3, authorID: 7)
        #expect(activity.publishedCommentCount == 1 && activity.openThreadCount == 0)
        var item = try item(); item.reviewingActivity = activity
        let original = row(item, humanAttention: false)
        #expect(ReviewingContext(row: original).status == .commented(1))
        #expect(!original.needsAttention)
    }

    @Test func malformedEvidenceDoesNotClaimWeHaveNeverCommented() throws {
        let activity = ReviewingActivity(discussions: [.init(id: "incomplete", notes: [note(nil, user: nil)])], reviewerID: 3, authorID: 7)
        #expect(!activity.isComplete)
        var item = try item(); item.reviewingActivity = activity
        #expect(ReviewingContext(row: row(item)).status == .activityUnknown)
        item.reviewingActivity = ReviewingActivity(discussions: [], reviewerID: 3, authorID: 7)
        #expect(ReviewingContext(row: row(item)).status == .noPublishedComments)
    }

    @Test func pendingDraftsAndActiveRunsExplainCurrentProgress() throws {
        var item = try item(); item.drafts = attentionFixtureDrafts(2)
        #expect(ReviewingContext(row: row(item)).status == .drafts(2))
        #expect(ReviewingContext(row: row(item, job: reviewJob(.running))).status == .running)
        item.drafts = []
        #expect(ReviewingContext(row: row(item, job: reviewJob(.succeeded))).status == .reviewCompleted)
    }

    @Test(arguments: [AssistantJobExecution.State.running, .succeeded, .failed], [false, true])
    func pipelineDiagnosisKeepsPipelineProgressWithoutClaimingReviewActivity(
        _ state: AssistantJobExecution.State, legacy: Bool
    ) throws {
        var job = reviewJob(state)
        if legacy {
            job.taskPrompt = "Diagnose this MR's failed pipeline and prepare an in-scope verified fix.\nFocus on these GitLab note IDs: "
        } else {
            job.taskIntent = .pipelineDiagnosis
        }
        let snapshot = row(try item(), job: job)
        let context = ReviewingContext(row: snapshot)

        #expect(context.status == .activityUnknown)
        #expect(context.nextStep == .viewDiscussions)
        if state == .running {
            let startedAt = Date(timeIntervalSince1970: 1_000)
            let card = MRCardPresentation(row: snapshot, reviewingContext: context, allowsRemoval: true, assistantReady: true,
                workerStartedAt: job.progressStartedAt(processStarts: [job.id: startedAt]))
            #expect(card.working)
            #expect(card.activityStartedAt == startedAt)
            #expect(card.status == MRActivity.agentStatus(.AutomationProgress.progressPipeline, assistant: job.key.assistant))
        }
    }

    @Test func incompleteThreadCannotInventAnUnansweredReply() throws {
        let activity = ReviewingActivity(discussions: [.init(id: "thread", notes: [
            note(10, user: 3), note(11, user: 7), note(nil, user: 3)
        ])], reviewerID: 3, authorID: 7)
        #expect(!activity.isComplete)
        #expect(activity.authorReplyCount == 0 && activity.otherReplyCount == 0)
        #expect(activity.publishedCommentCount == 1)
    }

    @Test func requestIdentityMustMatchBeforeShowingItsAuthor() throws {
        let request = try request()
        let wrongItem = MergeRequestAttentionMonitor.Item(id: .init(projectID: 9, iid: 2),
            title: request.title, url: request.webURL, mergeRequest: request)
        #expect(ReviewingContext(row: row(wrongItem)).author == nil)
    }

    @Test func nonReviewJobDoesNotClaimAReviewWasCompleted() throws {
        var job = reviewJob(.succeeded)
        job.workflow = nil
        #expect(ReviewingContext(row: row(try item(), job: job)).status == .activityUnknown)
    }

    @Test func replyOrderUsesNoteIdentityRatherThanResponseArrayOrder() throws {
        let activity = ReviewingActivity(discussions: [.init(id: "thread", notes: [
            note(30, user: 3, resolved: true), note(20, user: 7), note(10, user: 3, resolved: true)
        ])], reviewerID: 3, authorID: 7)
        #expect(activity.authorReplyCount == 0)
        #expect(activity.publishedCommentCount == 2)
    }

    @Test func resolvedHistoricalAuthorRepliesDoNotLookLikePendingReviewWork() throws {
        let activity = ReviewingActivity(discussions: [.init(id: "closed", notes: [
            note(10, user: 3, resolved: true), note(11, user: 7, resolved: true)
        ])], reviewerID: 3, authorID: 7)
        #expect(activity.authorReplyCount == 0)
        var item = try item(); item.reviewingActivity = activity
        let snapshot = row(item, humanAttention: false)
        let context = ReviewingContext(row: snapshot)
        #expect(context.status == .commented(1))
        #expect(context.nextStep == .monitoring)
        #expect(String(localized: try #require(context.actionLabel)) == "View discussions")
        #expect(!snapshot.needsAttention)
    }

    @Test func untouchedOtherReviewersThreadsAreNotOurPendingAuthorReplies() throws {
        let activity = ReviewingActivity(discussions: [
            .init(id: "ours", notes: [note(10, user: 3, resolved: true), note(11, user: 7, resolved: true)]),
            .init(id: "other", notes: [note(20, user: 9)])
        ], reviewerID: 3, authorID: 7)
        #expect(activity.authorReplyCount == 0 && activity.openThreadCount == 0)
        #expect(activity.otherOpenThreadCount == 1)
    }

    @Test func openThreadStatusNamesUniqueRootAuthorsAndExcludesRepliesAndClosedThreads() throws {
        var item = try item()
        item.reviewingProgress = .waitingForOtherDiscussions
        let ownReply = GitLabMergeRequestDiscussion.Note(id: 31,
            author: .init(id: 3, username: "sam", name: "Sam", avatarURL: nil),
            system: false, resolvable: false, resolved: nil, resolvedBy: nil)
        item.reviewingActivity = ReviewingActivity(discussions: [
            .init(notes: [note(9, user: 8, system: true), note(10, user: 9), note(11, user: 7)]),
            .init(notes: [note(20, user: 9)]),
            .init(notes: [note(30, user: 10), ownReply]),
            .init(notes: [note(40, user: 11)]),
            .init(notes: [note(50, user: 12, resolved: true)]),
            .init(notes: [note(60, user: 3)])
        ], reviewerID: 3, authorID: 7)
        let context = ReviewingContext(row: row(item))
        #expect(context.status == .waitingForOtherDiscussions)
        #expect(context.statusPeopleMessage?.people.map(\.username) == ["user9", "user10"])
        #expect(context.statusPeopleMessage?.text == "Open review threads from @user9, @user10 and 1 other")
    }

    @Test(arguments: [1, 2])
    func openThreadAuthorsReachThePhoneWithTheirProfile(_ threads: Int) throws {
        var item = try item()
        let avatar = try #require(URL(string: "https://gitlab.example.test/avatar/sam.png"))
        let root = GitLabMergeRequestDiscussion.Note(id: 10,
            author: .init(id: 3, username: "sam", name: "Sam Reviewer", avatarURL: avatar),
            system: false, resolvable: true, resolved: false, resolvedBy: nil)
        item.reviewingProgress = .current
        item.reviewingActivity = ReviewingActivity(discussions: Array(repeating: .init(notes: [root]), count: threads),
            reviewerID: 3, authorID: 7)
        let snapshot = row(item)
        let model = MRCardPresentation(row: snapshot, reviewingContext: ReviewingContext(row: snapshot),
            allowsRemoval: true, assistantReady: true)
        let phone = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "sam@host"), model: model)
        let expected = threads == 1 ? "Open review thread from Sam Reviewer" : "Open review threads from Sam Reviewer"
        #expect(model.status == expected)
        #expect(phone.presentation?.status == expected)
        #expect(phone.presentation?.statusPeopleMessage?.people == [.init(name: "Sam Reviewer", username: "sam", avatarURL: avatar)])
    }

    @Test func openThreadStatusKeepsItsCountWhenAThreadAuthorIsMissing() throws {
        var item = try item()
        item.reviewingProgress = .current
        item.reviewingActivity = ReviewingActivity(discussions: [
            .init(notes: [note(10, user: nil), note(11, user: 3)])
        ], reviewerID: 3, authorID: 7)
        let context = ReviewingContext(row: row(item))
        #expect(context.statusPeopleMessage == nil)
        #expect(String(localized: context.statusMessage) == "1 open review thread")
    }

    @Test func runningReviewIntentOfAFinishedRunDoesNotKeepTheCardPreparing() throws {
        let request = try request()
        func intent(_ jobID: UUID?) -> MRTodoIntent {
            var value = MRTodoIntent(id: UUID(), target: .init(host: "gitlab.example.test", username: "me", projectID: 1, iid: 2),
                kind: .review, state: .running, todoIDs: [], noteIDs: [], sourceEvents: [], request: request,
                headSHA: "abc", updatedAt: Date())
            value.jobID = jobID
            return value
        }
        let stale = intent(UUID())
        #expect(ReviewingContext(row: row(try item(), job: reviewJob(.succeeded), intents: [stale])).nextStep != .automaticReview)
        #expect(ReviewingContext(row: row(try item(), job: reviewJob(.running), intents: [stale])).nextStep == .automaticReview)
        #expect(ReviewingContext(row: row(try item(), intents: [stale])).nextStep == .automaticReview)
    }

    @Test func aKnownEmptyReviewHasAnExplicitManualAction() throws {
        var item = try item()
        item.reviewingActivity = ReviewingActivity(discussions: [], reviewerID: 3, authorID: 7)
        let context = ReviewingContext(row: row(item))
        #expect(context.nextStep == .runReview)
        #expect(String(localized: try #require(context.actionLabel)) == "Run review")
    }

    @Test(arguments: [MergeWorkflowActivityState.queued, .running, .waitingForAssistant])
    func queuedAutomaticReviewDoesNotAskForASecondManualRun(_ state: MergeWorkflowActivityState) throws {
        var item = try item()
        item.reviewingActivity = ReviewingActivity(discussions: [], reviewerID: 3, authorID: 7)
        let context = ReviewingContext(row: row(item, humanAttention: false), workflowState: state)
        #expect(context.nextStep == .automaticReview)
        #expect(context.actionLabel == nil)
    }

    @Test func automaticallyHandledDraftsDoNotAskForManualReviewComments() throws {
        var item = try item(); item.drafts = attentionFixtureDrafts(2)
        let context = ReviewingContext(row: row(item, humanAttention: false))
        #expect(context.nextStep == .automaticReview)
        #expect(context.actionLabel == nil)
    }

    @Test func staleSucceededJobIsNotProofOfAReviewOfTheCurrentHead() throws {
        var job = reviewJob(.succeeded); job.expectedHeadSHA = "old-head"
        let context = ReviewingContext(row: row(try item(), job: job))
        #expect(context.status != .reviewCompleted)
    }

    @Test func actualVerificationShowsProgressWithoutAskingForManualReview() throws {
        var item = try item(); item.reReviewReadiness = .checking
        let context = ReviewingContext(row: row(item))
        #expect(context.nextStep == .verifying)
        #expect(context.actionLabel == nil)
    }

    @Test func workflowProgressIgnoresOtherWorkflowsAndOlderHeads() throws {
        func entry(_ state: MergeWorkflowActivityState, head: String, kind: MergeWorkflowTrigger,
                   createdAt: Double) throws -> MergeWorkflowActivityEntry {
            var snapshot = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(request())) as? [String: Any])
            snapshot["sha"] = head
            let value: [String: Any] = [
                "id": "event-\(createdAt)", "createdAt": createdAt, "host": "gitlab.example.test",
                "user": ["id": 3, "username": "me"], "state": state.rawValue,
                "event": ["kind": kind.rawValue, "mergeRequest": snapshot, "identity": "event-\(createdAt)", "context": "Review update", "isInfrastructureFailure": false, "noteIDs": []]
            ]
            return try JSONDecoder().decode(MergeWorkflowActivityEntry.self, from: JSONSerialization.data(withJSONObject: value))
        }
        let current = try entry(.queued, head: "abc", kind: .reviewUpdate, createdAt: 1)
        let obsolete = try entry(.failed, head: "old", kind: .reviewUpdate, createdAt: 9)
        let unrelated = try entry(.running, head: "abc", kind: .newDiscussion, createdAt: 10)
        let snapshot = row(try item())
        #expect(ReviewingContext.reviewWorkflow(for: snapshot, entries: [obsolete, unrelated, current])?.state == .queued)
        #expect(ReviewingContext.reviewWorkflow(for: snapshot, entries: [obsolete, unrelated]) == nil)
    }

    @Test func missingCurrentReviewEvidenceExposesAReviewActionUnlessAlreadyQueued() throws {
        var item = try item(); item.reviewingProgress = .needsReview
        let snapshot = row(item)
        #expect(ReviewingContext(row: snapshot).nextStep == .runReview)
        #expect(ReviewingContext(row: snapshot, workflowState: .queued).nextStep == .automaticReview)
    }

    @Test func missingCurrentReviewEvidenceExplainsTheReviewRequiredStatus() throws {
        var item = try item(); item.reviewingProgress = .needsReview
        let snapshot = row(item, humanAttention: false)
        let model = MRCardPresentation(row: snapshot, reviewingContext: ReviewingContext(row: snapshot),
            allowsRemoval: true, assistantReady: true)

        #expect(model.cardNeutralStatus.map { String(localized: $0) } == "Review required")
        #expect(model.cardNextStep == "No verified review for the current merge request")
        #expect(model.nextStepExplainsReviewStatus)

        let projected = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "me@host"), model: model)
        let phone = try JSONDecoder().decode(RemoteCard.self, from: JSONEncoder().encode(projected))
        #expect(phone.visibleStatus == "Review required")
        #expect(phone.boardStatus == nil)
        #expect(phone.presentation?.steps == nil)
        #expect(phone.presentation?.reviewSummary?.context == model.cardNextStep)
        #expect(phone.boardNextStep == nil)
        #expect(phone.presentation?.nextStepExplainsStatus == true)
    }

    @Test func waitingForOtherReviewThreadsIsReadOnlyAndDoesNotInventApproval() throws {
        var item = try item(); item.reviewingProgress = .waitingForOtherDiscussions
        let snapshot = row(item, humanAttention: false)
        let context = ReviewingContext(row: snapshot)
        #expect(context.nextStep == .monitoring)
        #expect(String(localized: context.nextStepMessage) == "Waiting for other review threads to be resolved.")
        #expect(String(localized: try #require(context.actionLabel)) == "View discussions")
        #expect(!snapshot.needsAttention && !item.canApprove && !item.autoApproveReady)
    }

    @Test func checkingThePatchShowsVerificationBeforeTheReviewStarts() throws {
        var item = try item()
        item.reviewingAssessment = .init(progress: .needsReview, reasons: [.headChanged])
        let event = MergeWorkflowEvent(kind: .reviewUpdate, mergeRequest: try request(), identity: "check",
            context: "Check changes", reviewUpdateReasons: [.headChangedSameDiff],
            reviewCheck: .init(reviewedHead: "before", currentHead: "abc", reviewedBase: nil, currentBase: nil,
                paths: [], discussionFingerprint: "fixture"))
        var entry = MergeWorkflowActivityEntry(id: event.identity, event: event, createdAt: .now,
            host: "gitlab.example.test", user: .init(id: 3, username: "me"), state: .running)
        func context() -> ReviewingContext {
            MRBoardProjector.reviewingContext(for: row(item), input: .init(account: nil, automation: .init(),
                workflowEntries: [entry], assistantReady: true))
        }
        #expect(context().status == .verifying)
        #expect(context().nextStep == .verifying)
        entry.event.reviewCheck = nil
        #expect(context().status == .running)
        #expect(context().nextStep == .automaticReview)
    }

    @Test func skippedReplayExplainsMonitoringWithoutPretendingThereIsAFreshVerdict() throws {
        var item = try item()
        item.reviewingAssessment = .init(progress: .needsReview, reasons: [.headChanged])
        let monitoring = ReviewingContext(row: row(item), workflowState: .skipped, workflowReasons: [.noRelevantChanges])
        #expect(monitoring.nextStep == .monitoring)
        #expect(!monitoring.isMonitoringCompletedReview)
        #expect(!monitoring.isAutomaticProcessing)
        #expect(monitoring.status == .reviewSkipped)
        #expect(ReviewingContext(row: row(item), workflowState: .skipped, workflowReasons: [.headChanged]).nextStep == .runReview)

        item.reviewingAssessment = .init(progress: .needsReview, reasons: [.headChanged, .discussionsChanged])
        let changed = ReviewingContext(row: row(item), workflowState: .skipped, workflowReasons: [.noRelevantChanges])
        #expect(changed.nextStep == .runReview)
    }

    @Test func freshReviewEvidenceSupersedesAnOlderFailedWorkflow() throws {
        var item = try item(); item.reviewingProgress = .current
        let context = ReviewingContext(row: row(item, humanAttention: false), workflowState: .failed, assistantReady: false)
        #expect(context.status == .reviewCompleted)
        #expect(context.nextStep == .monitoring)
        #expect(!context.isAutomaticProcessing)
        #expect(String(localized: context.nextStepMessage) == "Watching for updates.")
        #expect(context.actionLabel == nil)
    }

    @Test func openReviewThreadsWithoutADecisionStayInTheStatus() throws {
        var item = try item()
        item.reviewingProgress = .current
        item.reviewingActivity = .init(discussions: [.init(id: "open", notes: [note(1, user: 3)])],
            reviewerID: 3, authorID: 7)
        let snapshot = row(item, humanAttention: true)
        let context = ReviewingContext(row: snapshot, viewerUsername: "user3")
        let model = MRCardPresentation(row: snapshot, reviewingContext: context, allowsRemoval: true, assistantReady: true)

        #expect(context.status == .openThreads(1))
        #expect(model.actionLabel.map { String(localized: $0) } == "View discussions")
        try #require(!model.working && model.humanAction == nil && !item.needsConfirmation)
        #expect(!CommandCenterMRDetailSection.overview.showsNextStep(for: model, isRecheckingFeedback: false))
        #expect(CommandCenterMRDetailSection.drafts.showsNextStep(for: model, isRecheckingFeedback: false))
    }

    @Test(arguments: [false, true])
    func completedReviewKeepsItsSummaryInDetailsWithoutACardAction(_ openThread: Bool) throws {
        var item = try item()
        item.reviewingProgress = .current
        item.approvalProgress = .init(completed: 2, required: 2, approvedBy: [
            .init(id: 3, username: "user3", name: "Reviewer", avatarURL: nil),
            .init(id: 4, username: "user4", name: "Other reviewer", avatarURL: nil)
        ])
        let discussions: [GitLabMergeRequestDiscussion] = openThread
            ? [.init(id: "thread", notes: [note(1, user: 3)])] : []
        item.reviewingActivity = ReviewingActivity(discussions: discussions, reviewerID: 3, authorID: 7)
        let snapshot = row(item, humanAttention: false)
        let model = MRCardPresentation(row: snapshot, reviewingContext: ReviewingContext(row: snapshot, viewerUsername: "user3"),
            allowsRemoval: true, assistantReady: true)

        #expect(model.status == (openThread ? "Open review thread from @user3" : "Review run completed"))
        #expect(model.nextStep == (openThread ? "Waiting for updates to your review threads." : "Watching for updates."))
        #expect(model.actionLabel.map { String(localized: $0) } == (openThread ? "View discussions" : nil))
        #expect(model.cardNeutralStatus.map { String(localized: $0) } == (openThread ? model.status : nil))
        #expect(model.cardNextStep == (openThread ? model.nextStep : nil))
        #expect(model.nextStepExplainsReviewStatus == openThread)

        let projected = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "me@host"), model: model)
        let phone = try JSONDecoder().decode(RemoteCard.self, from: JSONEncoder().encode(projected))
        #expect(phone.visibleStatus == model.status)
        #expect(phone.visibleNextStep == model.nextStep)
        #expect(phone.presentation?.steps == nil)
        #expect(phone.presentation?.timelineStyle?.detail == nil)
        #expect(phone.boardStatus == nil && phone.boardNextStep == nil)
        #expect(phone.presentation?.reviewSummary?.title == (openThread ? "1 of your threads is open" : nil))
        #expect(phone.presentation?.nextStepExplainsStatus == (openThread ? true : nil))
        #expect(phone.primaryCTA?.destination == (openThread ? .discussions : nil))
    }

    @Test(arguments: ["quiet", "visible", "freshChange", "otherHead", "otherMR", "idle", "failedRead", "needsInput", "nextRun"])
    func aFinishedReviewWaitsForFreshEvidenceBeforeAskingForAnotherReview(_ scenario: String) throws {
        var job = reviewJob(.succeeded)
        let finished = job.createdAt.addingTimeInterval(30)
        var item = try item()
        item.reviewingAssessment = .init(progress: .needsReview, reasons: [.headChanged, .discussionsChanged])
        item.discussionReadStartedAt = finished.addingTimeInterval(scenario == "freshChange" ? 1 : -1)
        job.execution?.finishedAt = finished
        job.expectedHeadSHA = scenario == "otherHead" ? "previous" : "abc"
        job.mergeRequestURL = scenario == "otherMR" ? item.url.appendingPathComponent("different") : item.url
        if scenario == "needsInput" { item.drafts = attentionFixtureDrafts(1) }
        let snapshot = row(item, job: job, humanAttention: scenario == "needsInput")
        let pending = scenario == "nextRun"
        let update = MergeWorkflowActivityEntry(id: "update", event: .init(kind: .reviewUpdate,
            mergeRequest: try #require(item.mergeRequest), identity: "update", context: "",
            reviewUpdateReasons: [.authorReplied], reviewTimeline: .init(head: "abc", comparisonHead: "earlier")),
            createdAt: pending ? finished.addingTimeInterval(1) : job.createdAt,
            host: job.key.work.host, user: .init(id: 3, username: "me"),
            state: pending ? .queued : .waitingForAssistant, assistantJobID: pending ? nil : job.id)
        let input = MRBoardProjector.RowInput(account: nil, automation: .init(),
            workflowEntries: [WorkflowExecutionProjection.entry(update, job: job)], assistantReady: true,
            catalogLoading: scenario != "idle", catalogReadFailed: scenario == "failedRead")
        let context = MRBoardProjector.reviewingContext(for: snapshot, input: input)
        let model = MRCardPresentation(row: snapshot, reviewingContext: context, allowsRemoval: true, assistantReady: true,
            isRefreshingAttention: MRBoardProjector.isRecheckingAttention(for: snapshot, input: input, reviewing: context),
            refreshFailures: MRBoardProjector.attentionRefreshFailures(for: snapshot, input: input),
            showsReadProgress: scenario == "visible")
        let phone = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "me@host"), model: model)

        if scenario == "quiet" || scenario == "visible" {
            #expect(model.status == "Checking review result")
            #expect(model.working && model.actionsBlocked)
            #expect(model.actionLabel == nil && model.nextStep == nil && model.reviewActionReason == nil)
            #expect(model.activityStartedAt == nil && model.activityEffect == nil)
            #expect(model.stepChain?.labels == ["Code review", "Checking review result"])
            #expect(model.stepChain?.style.titleIncludesStatus == true)
            #expect(phone.presentation?.steps == model.stepChain?.labels)
            #expect(phone.boardStatus == nil && phone.boardNextStep == nil)
            #expect(phone.primaryCTA == nil)
        } else {
            #expect(model.status != "Checking review result")
            if scenario == "idle" || scenario == "freshChange" {
                #expect(model.status == "Review required")
                #expect(model.reviewActionReason == "Source commit (HEAD) changed · Discussion content changed")
            }
            if scenario == "idle" {
                #expect(model.boardPrimary == .workflow)
                #expect(model.actionLabel.map { String(localized: $0) } == "Run review")
            }
            if scenario == "failedRead" { #expect(model.refreshFailed && model.stepChain == nil) }
            if pending {
                #expect(model.stepChain?.labels == ["Author replied", "Waiting for an agent", "Code review"])
                #expect(model.stepChain?.style.info(at: 2, count: 3)?.facts.contains { $0.value == "earlier" } == true)
                #expect(model.working && model.actionLabel == nil)
            }
        }
    }

    @Test(arguments: [false, true])
    func completedReviewShowsAnotherReviewersBlockingThreadOnBothBoards(_ approved: Bool) throws {
        var item = try item()
        item.mergeRequest = try request(discussionsResolved: false)
        item.approvalProgress = .init(completed: approved ? 1 : 0, required: 2,
            approvedBy: approved ? [.init(id: 3, username: "user3", name: "Reviewer", avatarURL: nil)] : [])
        item.reviewingProgress = .current
        item.reviewingActivity = .init(discussions: [.init(id: "thread", notes: [note(1, user: 4)])],
            reviewerID: 3, authorID: 7)
        let snapshot = row(item)
        let model = MRCardPresentation(row: snapshot, reviewingContext: ReviewingContext(row: snapshot, viewerUsername: "user3"),
            allowsRemoval: true, assistantReady: true)
        let phone = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "user3@host"), model: model)

        #expect(model.stepChain == nil && phone.presentation?.timelineStyle == nil)
        #expect(model.showsReviewApprovalOutline == approved)
        #expect(phone.presentation?.reviewApprovedByViewer == (approved ? true : nil))
        #expect(model.cardNeutralStatus.map { String(localized: $0) } == "Open review thread from @user4")
        #expect(model.cardNextStep == "Open discussions block merge.")
        #expect(phone.boardStatus == (approved ? nil : model.status))
        #expect(phone.boardNextStep == (approved ? nil : model.cardNextStep))
        #expect(phone.primaryCTA?.destination == .discussions)
        #expect(phone.needsAttention == false)
    }

    @Test(arguments: [false, true])
    func completedReviewKeepsPendingApprovalVisible(_ viewerApproved: Bool) throws {
        var item = try item()
        item.reviewingProgress = .current
        let approvers: [Todo.Author] = viewerApproved ? [
            .init(id: 3, username: "user3", name: "Reviewer", avatarURL: nil)
        ] : [
            .init(id: 4, username: "user4", name: "First reviewer", avatarURL: nil),
            .init(id: 5, username: "user5", name: "Second reviewer", avatarURL: nil)
        ]
        item.approvalProgress = .init(completed: approvers.count, required: 2, approvedBy: approvers)
        let snapshot = row(item)
        let model = MRCardPresentation(row: snapshot, reviewingContext: ReviewingContext(row: snapshot, viewerUsername: "user3"),
            allowsRemoval: true, assistantReady: true)
        let phone = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "user3@host"), model: model)

        #expect(model.cardNeutralStatus.map { String(localized: $0) } == (viewerApproved ? nil : "Review run completed"))
        #expect(model.cardNextStep == (viewerApproved ? nil : "You haven’t approved this revision."))
        #expect(!model.nextStepExplainsReviewStatus)
        #expect(phone.presentation?.steps == nil)
        #expect(phone.presentation?.timelineStyle == nil)
        #expect(phone.boardStatus == (viewerApproved ? nil : model.status))
        #expect(phone.boardNextStep == (viewerApproved ? nil : model.cardNextStep))
        #expect(phone.visibleNextStep == model.nextStep)
        #expect(phone.presentation?.nextStepExplainsStatus == nil)
        #expect(model.showsReviewApprovalOutline == viewerApproved)
        #expect(phone.presentation?.reviewApprovedByViewer == (viewerApproved ? true : nil))
    }

    @Test(arguments: ["open", "merge", "mixed", "unknown", "changed"])
    func aCurrentApprovalLeavesOnlyQuietDiscussionContext(_ scenario: String) throws {
        var item = try item()
        item.mergeRequest = try request(discussionsResolved: scenario != "merge")
        item.reviewingProgress = scenario == "changed" ? .needsReview : .current
        let viewer = Todo.Author(id: 3, username: "user3", name: "Reviewer", avatarURL: nil)
        item.approvalProgress = .init(completed: 1, required: 2, approvedBy: [viewer])
        var threads = [GitLabMergeRequestDiscussion(id: "other", notes: [note(1, user: scenario == "unknown" ? nil : 4)])]
        if scenario == "mixed" { threads.append(.init(id: "mine", notes: [note(2, user: 3)])) }
        item.reviewingActivity = .init(discussions: threads, reviewerID: 3, authorID: 7)
        let snapshot = row(item, humanAttention: false)
        let model = MRCardPresentation(row: snapshot, reviewingContext: ReviewingContext(row: snapshot, viewerUsername: "user3"),
            allowsRemoval: true, assistantReady: true)
        let card = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "user3@host"), model: model)
        let focus = model.boardFocus()
        if scenario == "changed" || scenario == "unknown" {
            #expect(focus.summary?.kind != .context)
            return
        }
        #expect(focus.chain == nil)
        let summary = try #require(focus.summary)
        #expect(summary.kind == .context)
        let expected = switch scenario {
        case "merge": "1 open thread from @user4 · Blocks merge"
        case "mixed": "1 of your threads is open · 1 other open thread"
        default: "1 open thread from @user4"
        }
        #expect(summary.title == expected)
        #expect(card.presentation?.reviewSummary == summary)
        #expect(card.boardStatus == nil && card.boardNextStep == nil)
        #expect(model.boardPrimary == .none && card.needsAttention == false)
        #expect(card.presentation?.reviewApprovedByViewer == true)
    }

    @Test(arguments: ["current", "reset", "stale", "mine", "new"])
    func reviewApprovalOutlineFollowsTheSignedInReviewersCurrentApproval(_ scenario: String) throws {
        var item = try item()
        item.reviewingProgress = .current
        let viewer = Todo.Author(id: 3, username: "user3", name: "Reviewer", avatarURL: nil)
        let reset = scenario == "reset"
        var progress = try #require(MergeRequestApprovalProgress(
            completed: reset ? 0 : 1, required: 2, approvedBy: reset ? [] : [viewer]))
        if reset {
            progress.reviewHistory.activities[viewer.id] = .init(
                author: viewer, previouslyApproved: true, commented: false, changedAt: nil)
        }
        item.approvalProgress = progress
        var snapshot = row(item)
        snapshot.evidenceMatchesCatalogContext = scenario != "stale"
        snapshot.waitsForReviewStart = scenario == "new"
        let model = MRCardPresentation(row: snapshot,
            reviewingContext: ReviewingContext(row: snapshot, viewerUsername: viewer.username),
            allowsRemoval: scenario != "mine", assistantReady: true)
        let projected = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "user3@host"), model: model)
        let phone = try JSONDecoder().decode(RemoteCard.self, from: JSONEncoder().encode(projected))

        #expect(model.showsReviewApprovalOutline == (scenario == "current"))
        #expect(phone.presentation?.reviewApprovedByViewer == (scenario == "current" ? true : nil))
    }

    @Test(arguments: [1, 2, 5])
    func waitingForAReplySeparatesUnrelatedOpenThreads(_ count: Int) throws {
        var item = try item()
        item.reviewingProgress = .current
        var threads = [GitLabMergeRequestDiscussion(id: "mine", notes: [note(1, user: 3), note(2, user: 7), note(3, user: 3)]),
                       .init(id: "closed", notes: [note(4, user: 4, resolved: true)])]
        for index in 0..<count {
            threads.append(.init(id: "other-\(index)", notes: [note(5 + index, user: 4)]))
        }
        item.reviewingActivity = .init(discussions: threads, reviewerID: 3, authorID: 7)
        let snapshot = row(item, humanAttention: false)
        let model = MRCardPresentation(row: snapshot, reviewingContext: ReviewingContext(row: snapshot),
            allowsRemoval: true, assistantReady: true)
        let card = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "me@host"), model: model)
        let phone = try JSONDecoder().decode(RemoteCard.self, from: JSONEncoder().encode(card))
        let detail = count == 1 ? "1 other open thread" : "\(count) other open threads"
        #expect(model.stepChain?.labels == ["You commented", "Waiting for a reply"])
        let previous = try #require(phone.presentation?.timelineStyle?.info(at: 0, count: 2))
        #expect(previous.comments.map(\.noteID) == [3])
        #expect(previous.comments.first?.excerpt == "Comment")
        #expect(phone.presentation?.timelineStyle?.info(at: 1, count: 2)?.showsDiscussions == true)
        #expect(model.stepChain?.style.detail == detail)
        #expect(model.stepChain?.style.phase == .waiting)
        #expect(phone.presentation?.steps == model.stepChain?.labels)
        #expect(phone.presentation?.timelineStyle?.detail == detail)
        #expect(phone.boardStatus == nil && phone.boardNextStep == nil)
        #expect(phone.visibleStatus == "Open review thread from @user3")
        #expect(phone.primaryCTA?.destination == .discussions)
        #expect(phone.needsAttention == false && !model.working)
    }

    @Test(arguments: ["current", "edited", "off", "incomplete"])
    func waitingOnlyLabelsThreadsSafeWhenTheCurrentReviewCoversThem(_ scenario: String) throws {
        var item = try item()
        item.reviewingProgress = .current
        item.reviewingActivity = .init(discussions: [.init(id: "mine", notes: [note(1, user: 3)]),
            .init(id: "other", notes: [note(2, user: 4)]), .init(id: "another", notes: [note(3, user: 5)])],
            reviewerID: 3, authorID: 7)
        item.approvalObservation = .checked(manualVerdictPermitsApproval: true, automaticGatePassed: false,
            awaitsDiscussionReadiness: false)
        item.metApprovalThreshold = .noMajorIssues
        item.metThresholdDiscussionFingerprint = scenario == "incomplete" ? nil : "recorded"
        item.observedActiveDiscussionFingerprint = scenario == "edited" ? "changed" : "recorded"
        let snapshot = row(item, humanAttention: false)
        let model = MRCardPresentation(row: snapshot, reviewingContext: ReviewingContext(row: snapshot),
            allowsRemoval: true, assistantReady: true, timelinePolicy: .init(enabled: true, approval: scenario != "off"))
        let focus = model.boardFocus()
        #expect(focus.summary == nil)
        #expect(focus.chain?.style.detail == (scenario == "current"
            ? "2 other open threads · Neither blocks auto-approval" : "2 other open threads"))
    }

    @Test(arguments: [true, false])
    func waitingForAnAnswerStillIdentifiesAConfirmedMergeBlocker(_ blocked: Bool) throws {
        var item = try item()
        item.mergeRequest = try request(discussionsResolved: !blocked)
        item.reviewingProgress = .current
        item.reviewingActivity = .init(discussions: [.init(id: "mine", notes: [note(1, user: 3)]),
            .init(id: "other", notes: [note(2, user: 4)])], reviewerID: 3, authorID: 7)
        let snapshot = row(item, humanAttention: false)
        let model = MRCardPresentation(row: snapshot, reviewingContext: ReviewingContext(row: snapshot),
            allowsRemoval: true, assistantReady: true)
        #expect(model.stepChain?.style.detail == (blocked
            ? "1 other open thread · Open discussions block merge." : "1 other open thread"))
    }

    @Test(arguments: ["unknownViewer", "unknownApprovers", "unknownRequirement", "laterReply", "otherReply", "incomplete", "mixedRoots"])
    func waitingTimelineNeedsUnambiguousParticipation(_ scenario: String) throws {
        var item = try item()
        item.reviewingProgress = .current
        item.approvalProgress = .init(completed: 1, required: scenario == "unknownRequirement" ? 0 : 2,
            approvedBy: scenario != "unknownApprovers"
            ? [.init(id: 3, username: "user3", name: "Reviewer", avatarURL: nil)] : [])
        if scenario == "unknownRequirement" { item.approvalProgress?.requirementsSatisfied = false }
        if !scenario.hasPrefix("unknown") {
            var threads = [GitLabMergeRequestDiscussion(id: "mine", notes: [note(1, user: 3)])]
            switch scenario {
            case "laterReply": threads = [.init(id: "mine", notes: [note(1, user: 3), note(2, user: 7)])]
            case "incomplete": threads.append(.init(id: "partial", notes: [note(nil, user: nil)]))
            case "otherReply": threads = [.init(id: "mine", notes: [note(1, user: 3), note(2, user: 4)])]
            default: threads.append(.init(id: "shared", notes: [note(2, user: 4), note(3, user: 3)]))
            }
            item.reviewingActivity = .init(discussions: threads, reviewerID: 3, authorID: 7)
        }
        let snapshot = row(item, humanAttention: false)
        let context = ReviewingContext(row: snapshot, viewerUsername: scenario == "unknownViewer" ? nil : "user3")
        let model = MRCardPresentation(row: snapshot, reviewingContext: context, allowsRemoval: true, assistantReady: true)
        #expect(model.stepChain == nil)
        #expect(model.cardNextStep != nil)
    }

    @Test func freshWaitingForOtherThreadsSupersedesAnOlderFailedWorkflow() throws {
        var item = try item(); item.reviewingProgress = .waitingForOtherDiscussions
        let context = ReviewingContext(row: row(item, humanAttention: false), workflowState: .failed, assistantReady: false)
        #expect(context.status == .waitingForOtherDiscussions)
        #expect(context.nextStep == .monitoring)
        #expect(!context.isAutomaticProcessing)
        #expect(String(localized: context.nextStepMessage) == "Waiting for other review threads to be resolved.")
        #expect(String(localized: try #require(context.actionLabel)) == "View discussions")
    }

    @Test func missingCLICannotPretendAQueuedReviewIsBeingHandled() throws {
        let context = ReviewingContext(row: row(try item()), workflowState: .waitingForAssistant,
            assistantReady: false, assistantChecking: false)
        #expect(context.nextStep == .setupAgent)
        #expect(!context.isAutomaticProcessing)
        #expect(String(localized: try #require(context.actionLabel)) == "Open settings")
    }

    @Test func aPendingDependencyCheckKeepsActualQueuedWorkNeutral() throws {
        let context = ReviewingContext(row: row(try item()), workflowState: .queued,
            assistantReady: false, assistantChecking: true)
        #expect(context.nextStep == .automaticReview && context.isAutomaticProcessing)
        #expect(context.actionLabel == nil)
    }

}
