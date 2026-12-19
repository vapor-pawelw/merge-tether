import Foundation
import Testing
import MergeTetherRemote
@testable import MergeTether

@MainActor
struct MRBoardProjectorTests {
    private let account = MRBoardProjector.Account(host: "gitlab.test", username: "me", revision: 1)
    private func request(_ changes: [String: Any] = [:]) throws -> GitLabMergeRequest {
        var data: [String: Any] = ["project_id": 1, "iid": 42,
            "author": ["id": 3, "username": "me", "name": "Me"], "title": "Checked", "description": "Body",
            "web_url": "https://gitlab.test/g/p/-/merge_requests/42", "state": "opened", "draft": false,
            "sha": "a", "source_branch": "feature", "target_branch": "main", "labels": []]
        for (key, value) in changes { data[key] = value }
        return try JSONDecoder().decode(GitLabMergeRequest.self, from: JSONSerialization.data(withJSONObject: data))
    }
    private func item(_ request: GitLabMergeRequest) -> MergeRequestAttentionMonitor.Item {
        .init(id: .init(projectID: request.projectID, iid: request.iid), title: request.title,
            url: request.webURL, mergeRequest: request, isAuthored: request.author.username == account.username)
    }
    private func input(evidence: MergeRequestAttentionMonitor.Item, catalog: MergeRequestAttentionMonitor.Item) -> MRBoardProjector.Input {
        var input = MRBoardProjector.Input(account: account)
        input.attention = .init(host: account.host, username: account.username, revision: account.revision,
            evidence: [evidence], attention: [evidence], catalog: [catalog])
        input.automation.applyPreset(.manual, for: .codex)
        input.assistantReady = true
        input.reviewAssistantReady = true
        input.trackedReviewedTargets = [.init(host: account.host, username: account.username, projectID: 1, iid: 42)]
        return input
    }

    @Test func pendingAttentionIsSharedOnlyWithinOneCapturedInput() throws {
        var evidence = item(try request())
        evidence.drafts = [.init(id: 7, authorID: 3, note: "First reply", discussionID: nil, position: nil)]
        let initial = input(evidence: evidence, catalog: evidence)
        let projector = MRBoardProjector(input: initial)
        let first = projector.pendingUserAttention.candidates
        let draft = try #require(first.first)
        try #require(draft.actions.contains { $0.reason == .drafts })

        // Menu, notification and board reads should reuse the same immutable projection.
        let repeated = projector.pendingUserAttention.candidates
        let shared = first.withUnsafeBufferPointer { lhs in
            repeated.withUnsafeBufferPointer { rhs in lhs.baseAddress == rhs.baseAddress }
        }
        #expect(shared)

        evidence.drafts = [.init(id: 7, authorID: 3, note: "Edited reply", discussionID: nil, position: nil)]
        let updated = MRBoardProjector(input: input(evidence: evidence, catalog: evidence))
        let edited = try #require(updated.pendingUserAttention.candidates.first)
        #expect(edited.id == draft.id && edited.actions != draft.actions)
        #expect(projector.pendingUserAttention.candidates == first)

        var nextSession = MRBoardProjector.Input(account: .init(host: account.host, username: account.username,
            revision: account.revision + 1))
        nextSession.attention = initial.attention
        #expect(MRBoardProjector(input: nextSession).pendingUserAttention.candidates.isEmpty)
    }

    @Test func confirmedAttentionDoesNotOverwritePendingActionsOrUnconfirmedRows() throws {
        var evidence = item(try request())
        evidence.drafts = [.init(id: 7, authorID: 3, note: "Private reply", discussionID: nil, position: nil)]
        let projector = MRBoardProjector(input: input(evidence: evidence, catalog: evidence))
        let hidden = try #require(projector.board(humanAttention: .empty).own.first)
        #expect(hidden.presented.humanActionRequired == false)

        let pending = projector.pendingUserAttention
        let confirmed = UserAttentionSnapshot(candidates: pending.candidates)
        let visible = try #require(projector.board(humanAttention: confirmed).own.first)
        #expect(visible.presented.humanActionRequired == true)
        let unconfirmed = try #require(projector.board().own.first)
        #expect(unconfirmed.presented.humanActionRequired == nil)
        #expect(hidden.presented.humanActionRequired == false)
        #expect(projector.pendingUserAttention.candidates == pending.candidates)
    }

    @Test func assignedReviewsAppearWithoutTrackingAndLeaveAfterUnassignment() throws {
        let foreign = item(try request(["author": ["id": 8, "username": "author", "name": "Author"]]))
        var input = input(evidence: foreign, catalog: foreign)
        input.trackedReviewedTargets = []
        let initial = Date(timeIntervalSince1970: 100)
        var assignments = ReviewAssignmentLedger()
        assignments.observe([], host: account.host, username: account.username, at: initial)
        assignments.observe([try #require(foreign.mergeRequest)], host: account.host, username: account.username,
            at: initial.addingTimeInterval(20))
        input.reviewAssignments = assignments.entries(host: account.host, username: account.username)

        let row = try #require(MRBoardProjector(input: input).board().reviewed.first)
        #expect(row.newReviewAssignedAt == initial.addingTimeInterval(20))

        assignments.observe([], host: account.host, username: account.username, at: initial.addingTimeInterval(30))
        input.reviewAssignments = assignments.entries(host: account.host, username: account.username)
        #expect(MRBoardProjector(input: input).board().reviewed.isEmpty)
    }

    @Test func hiddenAndFinishedAssignmentsStayOutOfReviewing() throws {
        let foreign = item(try request(["author": ["id": 8, "username": "author", "name": "Author"]]))
        var input = input(evidence: foreign, catalog: foreign)
        let target = MRAutomationScope.Target(host: account.host, username: account.username, projectID: 1, iid: 42)
        let active = try #require(foreign.mergeRequest)
        input.reviewAssignments = [.init(request: active, newSince: Date())]
        input.ignoredTargets = [target]
        #expect(MRBoardProjector(input: input).board().reviewed.isEmpty)
        input.ignoredTargets = []
        #expect(MRBoardProjector(input: input).board().reviewed.count == 1)
        input.retainedRequests = [try request(["state": "merged", "author": ["id": 8, "username": "author", "name": "Author"]])]
        #expect(MRBoardProjector(input: input).board().reviewed.isEmpty)
    }

    @Test(arguments: [false, true])
    func existingBoardMarksOnlyAdditionalAssignmentsNew(_ alreadyReadByOlderApp: Bool) throws {
        let known = try request(["author": ["id": 8, "username": "author", "name": "Author"]])
        let additional = try request(["iid": 43, "web_url": "https://gitlab.test/g/p/-/merge_requests/43",
            "author": ["id": 8, "username": "author", "name": "Author"]])
        let firstRead = Date(timeIntervalSince1970: 100)
        let upgradeRead = Date(timeIntervalSince1970: 200)
        let knownTarget = MRAutomationScope.Target(host: account.host, username: account.username, projectID: 1, iid: 42)
        let additionalTarget = MRAutomationScope.Target(host: account.host, username: account.username, projectID: 1, iid: 43)
        var assignments = ReviewAssignmentLedger()
        if alreadyReadByOlderApp {
            assignments.observe([known, additional], host: account.host, username: account.username, at: firstRead)
            var legacy = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(assignments)) as? [String: Any])
            legacy.removeValue(forKey: "baselinesEstablished")
            assignments = try JSONDecoder().decode(ReviewAssignmentLedger.self, from: JSONSerialization.data(withJSONObject: legacy))
        }

        assignments.observe([known, additional], host: account.host, username: account.username, at: upgradeRead,
            previouslyVisible: [knownTarget])

        let entries = try #require(assignments.entries(host: account.host, username: account.username))
        #expect(entries.first(where: { $0.request.iid == 42 })?.newSince == nil)
        #expect(entries.first(where: { $0.request.iid == 43 })?.newSince == upgradeRead)
        let markedSeen = assignments.markSeen(additionalTarget)
        #expect(markedSeen)
        assignments = try JSONDecoder().decode(ReviewAssignmentLedger.self, from: JSONEncoder().encode(assignments))
        assignments.observe([known, additional], host: account.host, username: account.username, at: upgradeRead.addingTimeInterval(10),
            previouslyVisible: [knownTarget])
        #expect(assignments.entries(host: account.host, username: account.username)?.allSatisfy { $0.newSince == nil } == true)
    }

    @Test func firstPollIsBaselineAndSeenSurvivesRefreshAndRestart() throws {
        let previouslyAssigned = try request(["author": ["id": 8, "username": "author", "name": "Author"]])
        let newRequest = try request(["iid": 43, "web_url": "https://gitlab.test/g/p/-/merge_requests/43",
            "author": ["id": 8, "username": "author", "name": "Author"]])
        let initial = Date(timeIntervalSince1970: 100)
        var assignments = ReviewAssignmentLedger()
        assignments.observe([previouslyAssigned], host: account.host, username: account.username, at: initial)
        #expect(assignments.entries(host: account.host, username: account.username)?.first?.newSince == nil)
        assignments.observe([previouslyAssigned, newRequest], host: account.host, username: account.username,
            at: initial.addingTimeInterval(20))
        let target = MRAutomationScope.Target(host: account.host, username: account.username, projectID: 1, iid: 43)
        let markedSeen = assignments.markSeen(target)
        #expect(markedSeen)
        assignments = try JSONDecoder().decode(ReviewAssignmentLedger.self, from: JSONEncoder().encode(assignments))
        assignments.observe([previouslyAssigned, newRequest], host: account.host, username: account.username,
            at: initial.addingTimeInterval(30))
        #expect(assignments.entries(host: account.host, username: account.username)?.allSatisfy { $0.newSince == nil } == true)
        #expect(assignments.entries(host: account.host, username: "another-account") == nil)
    }

    @Test func mergeableCardsAppearBelowPinsAndAboveCardsNeedingAttention() throws {
        func mr(_ iid: Int, _ status: String, pipeline: String = "success") throws -> MergeRequestAttentionMonitor.Item {
            item(try request(["iid": iid, "web_url": "https://gitlab.test/g/p/-/merge_requests/\(iid)",
                "detailed_merge_status": status, "head_pipeline": ["id": iid, "status": pipeline],
                "has_conflicts": false, "blocking_discussions_resolved": true, "user": ["can_merge": true]]))
        }
        let pinned = try mr(1, "not_approved")
        var attention = try mr(2, "requested_changes")
        attention.catalogIssues.insert(.changesRequested)
        var ready = try mr(3, "mergeable")
        ready.approvalProgress = .init(completed: 2, required: 2)
        var waiting = try mr(4, "mergeable", pipeline: "running")
        waiting.approvalProgress = .init(completed: 2, required: 2)
        let pin = try #require(BoardCardPin.mergeRequest(host: account.host, username: account.username, projectID: 1, iid: 1))
        let board = MergeRequestBoardSnapshot(own: [attention, waiting, ready, pinned], reviewed: [], todos: [],
            attention: [attention], handoffs: [], host: account.host, username: account.username,
            pinnedCards: [pin], preservedOrder: [attention.id: 0])

        #expect(board.own.map(\.id.iid) == [1, 3, 2, 4])
    }

    @Test(arguments: [true, false], [true, false])
    func attentionPrecedesReadyCardsOnlyWhenAutomaticMergeCanTakeOver(_ mergePolicyEnabled: Bool, _ assistantReady: Bool) throws {
        let mergeable = try request(["detailed_merge_status": "mergeable", "has_conflicts": false,
            "blocking_discussions_resolved": true, "user": ["can_merge": true], "sha": String(repeating: "a", count: 40)])
        let ready = item(mergeable)
        var attention = item(try request(["iid": 43, "web_url": "https://gitlab.test/g/p/-/merge_requests/43",
            "detailed_merge_status": "requested_changes"]))
        attention.catalogIssues.insert(.changesRequested)
        let approvals = try JSONDecoder().decode(GitLabMergeRequestApprovalState.self, from: Data(
            #"{"rules":[{"approvals_required":1,"approved":true}]}"#.utf8))
        let status = AuthoredMergeRequestStatus(request: mergeable, approvals: approvals, discussionsResolved: true,
            projectRequiresResolvedDiscussions: true, autoMergeEnabled: true, dependencyReadiness: .ready)
        try #require(status.mayAutoMerge)
        var input = input(evidence: attention, catalog: ready)
        input.automation.applyPreset(.full, for: .codex)
        input.grouping = .drafts
        input.attention = .init(host: account.host, username: account.username, revision: account.revision,
            evidence: [ready, attention], attention: [attention], catalog: [ready, attention])
        input.authored = [status]
        input.requestFacts = [.init(request: mergeable, mergeAutomatic: mergePolicyEnabled)]
        input.assistantReady = assistantReady
        let board = MRBoardProjector(input: input).board()
        let final = board.preservingOrder([ready.id: 0, attention.id: 0], host: account.host,
            username: account.username, pinnedCards: [])
        let expected = mergePolicyEnabled && assistantReady ? [43, 42] : [42, 43]

        #expect(board.own.map(\.id.iid) == expected)
        #expect(final.own.map(\.id.iid) == expected)
    }

    @Test(arguments: ["ordinary", "quickAction", "resolve", "both", "missingID"])
    func boardPublicationShortcutRequiresReviewForDraftsWithSideEffects(_ scenario: String) throws {
        var evidence = item(try request())
        let note = switch scenario {
        case "quickAction", "both", "missingID": "Private reply\n  /merge"
        default: "Private reply about the /merge command."
        }
        evidence.drafts = [
            .init(id: 7, authorID: 3, note: "Ordinary reply", discussionID: "thread", position: nil),
            .init(id: scenario == "missingID" ? nil : 8, authorID: 3, note: note, discussionID: "thread",
                resolveDiscussion: scenario == "resolve" || scenario == "both", position: nil),
        ]
        let projector = MRBoardProjector(input: input(evidence: evidence, catalog: evidence))
        let action = try #require(projector.pendingUserAttention.humanActions.values.first)
        #expect(action.kind == .publication && action.action == .reviewDrafts)
        #expect(action.draftPublicationShortcut(for: evidence.drafts) == (scenario == "ordinary" ? .publishAll : .review))
    }

    @Test func rawAutomaticOwnershipCannotHideAnOlderPrivateCheckpointAfterDraftFlip() throws {
        var evidence = item(try request())
        evidence.drafts = [.init(id: 7, authorID: 3, note: "Private A", discussionID: nil, position: nil)]
        evidence.approvalObservation = .checked(manualVerdictPermitsApproval: true, automaticGatePassed: true, awaitsDiscussionReadiness: false)
        evidence.automaticDraftIDs = [7]
        evidence.observedDiscussionFingerprint = "conversation-a"
        let catalog = item(try request(["draft": true]))
        var input = input(evidence: evidence, catalog: catalog)
        input.automation.applyPreset(.full, for: .codex)
        input.publicationPolicies = Dictionary(uniqueKeysWithValues: input.trackedReviewedTargets.map {
            ($0, input.automation.automaticPublicationPolicy)
        })
        evidence.automaticPublicationPolicy = input.automation.automaticPublicationPolicy
        input.attention = .init(host: account.host, username: account.username, revision: account.revision,
            evidence: [evidence], attention: [evidence], catalog: [catalog])
        let projector = MRBoardProjector(input: input)
        let pending = projector.pendingUserAttention
        let presenter = BoardAttentionPresenter()
        presenter.updateAttention(pending)
        let attention = presenter.userAttention(account: account)
        #expect(attention.hasAttention)
        let row = try #require(projector.board(humanAttention: attention).own.first)
        let model = MRCardPresentation(row: row, reviewingContext: projector.reviewingContext(for: row),
            allowsRemoval: false, assistantReady: true)
        let human = try #require(model.humanAction)
        #expect(human.kind == .uncheckedDrafts && human.action == .reviewDrafts)
        #expect(pending.humanActions.values.first?.kind == human.kind)
        #expect(row.item.mergeRequest?.draft == false && row.displayRequest?.draft == true)
        #expect(row.item.drafts == evidence.drafts && row.item.observedDiscussionFingerprint == "conversation-a")
        let phone = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(row.item, account: "me@gitlab.test"), model: model)
        #expect(phone.detail == human.explanation && phone.needsAttention == attention.hasAttention)
        #expect(phone.primaryCTA?.title == String(localized: human.actionLabel))
        #expect(phone.actions.allSatisfy { ![RemoteActionKind.publish, .approve, .merge, .enqueueMerge].contains($0.kind) })
        #expect(input.attention?.evidence.first?.approvalObservation != .unchecked)
    }

    @Test(arguments: ["host", "username", "revision"])
    func aSnapshotCannotCrossItsAccountOrRevision(_ change: String) throws {
        let evidence = item(try request())
        var input = input(evidence: evidence, catalog: evidence)
        input.attention = .init(host: change == "host" ? "other.test" : account.host,
            username: change == "username" ? "other" : account.username,
            revision: change == "revision" ? 0 : account.revision,
            evidence: [evidence], attention: [evidence], catalog: [evidence])
        let projector = MRBoardProjector(input: input)
        #expect(projector.board().own.isEmpty && projector.board().reviewed.isEmpty)
        #expect(projector.attentionItems.isEmpty && projector.pendingUserAttention.candidates.isEmpty)
    }

    @Test(arguments: ["sha", "target_branch"])
    func displayDependenciesComeFromTheCurrentCatalogWithoutRewritingEvidence(_ change: String) throws {
        var evidence = item(try request())
        evidence.drafts = attentionFixtureDrafts(1)
        let oldParent = try request(["iid": 40, "web_url": "https://gitlab.test/g/p/-/merge_requests/40"])
        evidence.dependencies = .init(request: try request(), stack: nil,
            dependencies: .init(requests: [oldParent], hasHiddenDependency: false))
        var catalog = item(try request([change: "b"]))
        let newParent = try request(["iid": 41, "web_url": "https://gitlab.test/g/p/-/merge_requests/41"])
        catalog.dependencies = .init(request: try request([change: "b"]), stack: nil,
            dependencies: .init(requests: [newParent], hasHiddenDependency: false))
        let projector = MRBoardProjector(input: input(evidence: evidence, catalog: catalog))
        let row = try #require(projector.board().own.first)
        #expect(row.item.dependencies?.predecessors.first?.iid == 40)
        #expect(row.displayItem.dependencies?.predecessors.first?.iid == 41)
        let phone = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(row.item, account: "me@gitlab.test"), row: row)
        #expect(phone.dependencies?.predecessors.first?.url == newParent.webURL)
    }

    @Test func aRetainedCatalogObservationDoesNotErasePrivateMaterialsOrChangeTheirAuthorRole() throws {
        var evidence = item(try request())
        evidence.requiresCommentReview = true
        evidence.drafts = attentionFixtureDrafts(1)
        var input = input(evidence: evidence, catalog: evidence)
        input.retainedRequests = [try request(["author": ["id": 8, "username": "other", "name": "Other"]])]
        let projector = MRBoardProjector(input: input)
        let row = try #require(projector.board().reviewed.first)
        #expect(row.item.isAuthored && row.item.mergeRequest?.author.username == "me")
        #expect(!row.displayItem.isAuthored && row.displayRequest?.author.username == "other")
        #expect(row.item.requiresCommentReview && row.item.draftCount == 1)
        #expect(!row.evidenceMatchesCatalogContext)
    }
    @Test func aDetailsSelectionCannotAdoptTheSameNumericMRFromAnotherHost() throws {
        let selected = item(try request())
        let foreign = item(try request(["web_url": "https://other.test/g/p/-/merge_requests/42"]))
        let board = MergeRequestBoardSnapshot(own: [foreign], reviewed: [], todos: [], attention: [],
            handoffs: [], host: "other.test", username: "me")
        #expect(board.row(matching: selected, host: "other.test", username: "me") == nil)
        #expect(board.row(matching: foreign, host: "other.test", username: "me")?.id == foreign.id)
        #expect(board.row(matching: foreign, host: "other.test", username: nil) == nil)
    }

    @Test func aContextMismatchRetainsFreshManualChecksWhileWithholdingCheckedWrites() throws {
        let evidence = item(try request())
        let catalog = item(try request(["target_branch": "release"]))
        let projection = MRCurrentRowProjection(evidence: evidence, catalog: catalog, username: "me")
        let row = MergeRequestBoardSnapshot.Row(item: projection.item, latestJob: nil, intents: [],
            catalog: projection.catalog, evidenceMatchesCatalogContext: projection.evidenceMatchesCatalogContext)
        var original = RemoteBoardAdapter.card(row.item, account: "me@gitlab.test")
        original.actions = [RemoteActionKind.checkThreads, .finishCommentReview, .deleteDraft, .verify,
                            .publish, .approve, .merge, .enqueueMerge].map { .init(id: $0.rawValue, kind: $0, token: "checked-a") }
        let phone = RemoteBoardAdapter.presentation(original, row: row)
        #expect(Set(phone.actions.map(\.kind)) == [.checkThreads, .finishCommentReview, .deleteDraft, .verify])
    }

    @Test(arguments: ["pipeline", "conflict"])
    func currentFactsDoNotInheritBusyStateFromAnOlderSameContextRequest(_ change: String) throws {
        let old = try request(["head_pipeline": ["id": 10, "status": "failed"], "has_conflicts": true])
        let current = try request(["head_pipeline": ["id": change == "pipeline" ? 11 : 10,
            "status": change == "pipeline" ? "success" : "failed"], "has_conflicts": change != "conflict"])
        #expect(MRAttentionRecord.sameContext(old, current))
        var evidence = item(old)
        evidence.drafts = [.init(id: 7, authorID: 3, note: "Private reply", discussionID: nil, position: nil)]
        var input = input(evidence: evidence, catalog: item(current))
        input.requestFacts = [.init(request: old, conflictProcessing: change == "conflict", pipelineProcessing: change == "pipeline"),
            .init(request: current)]
        let projector = MRBoardProjector(input: input)
        let row = try #require(projector.board().own.first)
        #expect(row.item.mergeRequest?.headPipeline?.id == (change == "pipeline" ? 11 : 10))
        let pending = projector.pendingUserAttention
        #expect(UserAttentionSnapshot(candidates: pending.candidates).hasAttention)
        #expect(pending.humanActions.values.first?.action == .reviewDrafts)
    }

    @Test func pointQueriesPreserveReviewAndRefreshReasonsWithoutBuildingACatalog() throws {
        var evidence = item(try request(["author": ["id": 8, "username": "other", "name": "Other"]]))
        evidence.reviewingProgress = .needsReview
        let row = MergeRequestBoardSnapshot.Row(item: evidence, latestJob: nil, intents: [])
        var configuration = AutomationSettings()
        configuration.applyPreset(.manual, for: .codex)
        var point = MRBoardProjector.RowInput(account: account, automation: configuration, workflowEntries: [],
            assistantReady: true, catalogLoading: true)
        let review = MRBoardProjector.reviewingContext(for: row, input: point)
        #expect(review.status == .reviewNeeded && review.nextStep == .runReview)
        #expect(MRBoardProjector.isRecheckingAttention(for: row, input: point))
        #expect(!MRBoardProjector.attentionRefreshFailed(for: row, input: point))
        point.catalogLoading = false
        point.catalogReadFailed = true
        #expect(!MRBoardProjector.isRecheckingAttention(for: row, input: point))
        #expect(MRBoardProjector.attentionRefreshFailed(for: row, input: point))
        point.confirmationBusy = true
        #expect(!MRBoardProjector.attentionRefreshFailed(for: row, input: point))
        #expect(!MRBoardProjector.isRecheckingAttention(for: row, input: point))
        #expect(MRBoardProjector.reviewingContext(for: row, input: point).nextStep == review.nextStep)
    }

    @Test(arguments: ["project_id", "iid", "web_url", "sha", "source_project_id", "source_branch",
        "target_project_id", "target_branch", "state", "title", "description", "authorID", "authorUsername",
        "draft", "pipelineID", "pipelineProjectID", "pipelineStatus", "pipelineSHA", "pipelineRef",
        "has_conflicts", "detailed_merge_status", "blocking_discussions_resolved", "merge_when_pipeline_succeeds",
        "user", "labels"])
    func preparedFactsRequireEveryOriginalBindingField(_ change: String) throws {
        // given
        var fields: [String: Any] = ["source_project_id": 1, "target_project_id": 1,
            "head_pipeline": ["id": 10, "project_id": 1, "status": "failed", "sha": "a", "ref": "feature"],
            "has_conflicts": false, "detailed_merge_status": "mergeable", "blocking_discussions_resolved": true,
            "merge_when_pipeline_succeeds": false, "user": ["can_merge": true], "labels": ["first", "second"]]
        let original = try request(fields)
        switch change {
        case "project_id", "iid", "source_project_id", "target_project_id": fields[change] = 99
        case "web_url": fields[change] = "https://other.test/g/p/-/merge_requests/42"
        case "sha", "source_branch", "target_branch", "state", "title", "description", "detailed_merge_status":
            fields[change] = "changed"
        case "authorID": fields["author"] = ["id": 8, "username": "me", "name": "Me"]
        case "authorUsername": fields["author"] = ["id": 3, "username": "other", "name": "Me"]
        case "draft", "has_conflicts", "merge_when_pipeline_succeeds": fields[change] = true
        case "blocking_discussions_resolved": fields[change] = false
        case "user": fields[change] = ["can_merge": false]
        case "labels": fields[change] = ["second", "first"]
        default:
            var pipeline = try #require(fields["head_pipeline"] as? [String: Any])
            switch change {
            case "pipelineID": pipeline["id"] = 11
            case "pipelineProjectID": pipeline["project_id"] = 2
            case "pipelineStatus": pipeline["status"] = "success"
            case "pipelineSHA": pipeline["sha"] = "b"
            default: pipeline["ref"] = "other"
            }
            fields["head_pipeline"] = pipeline
        }
        let changed = try request(fields)
        let index = MRBoardProjector.RequestFacts.Index([.init(request: original, pipelineProcessing: true)])

        // when + then
        #expect(index.facts(for: original)?.pipelineProcessing == true)
        #expect(index.facts(for: changed) == nil)
    }

    @Test(arguments: [false, true])
    func preparedFactsDoNotReuseReadinessAcrossTrainEvidence(_ unavailable: Bool) throws {
        let original = try request([:])
        var changed = original
        if unavailable { changed.mergeTrainEvidenceUnavailable = true }
        else {
            changed.mergeTrainConflict = .init(context: .init(original), noteID: 1,
                sourceSHA: original.sha ?? "a", targetSHA: String(repeating: "b", count: 40))
        }
        let index = MRBoardProjector.RequestFacts.Index([.init(request: original, conflictProcessing: true)])
        #expect(index.facts(for: changed) == nil)
    }

    @Test func preparedFactsKeepFirstMatchAndEquivalentAbsentBody() throws {
        let original = try request(["description": NSNull()])
        let equivalent = try request(["description": ""])
        let index = MRBoardProjector.RequestFacts.Index([
            .init(request: original, conflictProcessing: true), .init(request: equivalent, pipelineProcessing: true)])
        #expect(index.values.count == 1)
        #expect(index.facts(for: equivalent)?.conflictProcessing == true)
        #expect(index.facts(for: equivalent)?.pipelineProcessing == false)
    }

    @Test(arguments: ["title", "description"])
    func preparedFactsPreserveByteSensitiveSemanticFingerprints(_ field: String) throws {
        // given
        let composed = try request([field: "\u{00e9}"])
        let decomposed = try request([field: "e\u{0301}"])
        #expect(composed.semanticContextFingerprint != decomposed.semanticContextFingerprint)
        var index = MRBoardProjector.RequestFacts.Index()

        // when
        index.insert(composed) { .init(request: composed, conflictProcessing: true) }
        index.insert(decomposed) { .init(request: decomposed, pipelineProcessing: true) }

        // then
        #expect(index.values.count == 2)
        #expect(index.facts(for: composed)?.conflictProcessing == true)
        #expect(index.facts(for: composed)?.pipelineProcessing == false)
        #expect(index.facts(for: decomposed)?.conflictProcessing == false)
        #expect(index.facts(for: decomposed)?.pipelineProcessing == true)
    }

    @Test func preparedFactsDistinguishWhitespaceFromAnEmptyBody() throws {
        let empty = try request(["description": ""])
        let whitespace = try request(["description": " "])
        let index = MRBoardProjector.RequestFacts.Index([.init(request: empty, pipelineProcessing: true)])
        #expect(index.facts(for: whitespace) == nil)
    }

    @Test(arguments: [10, 100], [false, true])
    func projectionPreparesEachDistinctRequestFingerprintOnce(_ count: Int, _ includeFacts: Bool) throws {
        // given
        let requests = try (1...count).map { iid in
            try request(["iid": iid, "web_url": "https://gitlab.test/g/p/-/merge_requests/\(iid)"])
        }
        var fingerprintCount = 0
        let fingerprint: (GitLabMergeRequest) -> String = {
            fingerprintCount += 1
            return $0.semanticContextFingerprint
        }
        var index = MRBoardProjector.RequestFacts.Index(semanticFingerprint: fingerprint)
        if includeFacts {
            for request in requests + requests {
                index.insert(request) { .init(request: request, pipelineProcessing: true, semanticFingerprint: fingerprint) }
            }
        }
        let items = requests.map(item)
        var input = MRBoardProjector.Input(account: account)
        input.requestFacts = index.values
        input.attention = .init(host: account.host, username: account.username, revision: account.revision,
            evidence: items, attention: items, catalog: items)

        // when
        let projector = MRBoardProjector(input: input, semanticFingerprint: fingerprint)
        let rows = items.map { MergeRequestBoardSnapshot.Row(item: $0, latestJob: nil, intents: []) }
        for _ in 0..<3 {
            for row in rows { #expect(projector.rowInput(for: row).pipelineProcessing == includeFacts) }
        }

        // then
        #expect(index.values.count == (includeFacts ? count : 0))
        #expect(fingerprintCount == count)
    }

    @Test func evidenceAndCatalogFactsRemainSeparateAtTheSameHead() throws {
        let evidence = item(try request())
        let catalog = item(try request(["description": "New text", "head_pipeline": ["id": 11, "status": "success"]]))
        var input = input(evidence: evidence, catalog: catalog)
        input.requestFacts = [.init(request: try #require(evidence.mergeRequest), pipelineProcessing: true),
            .init(request: try #require(catalog.mergeRequest), workflowReadFailed: true)]
        let projector = MRBoardProjector(input: input)
        let evidenceRow = MergeRequestBoardSnapshot.Row(item: evidence, latestJob: nil, intents: [])
        let catalogRow = MergeRequestBoardSnapshot.Row(item: catalog, latestJob: nil, intents: [])
        #expect(projector.rowInput(for: evidenceRow).pipelineProcessing)
        #expect(!projector.rowInput(for: evidenceRow).workflowReadFailed)
        #expect(!projector.rowInput(for: catalogRow).pipelineProcessing)
        #expect(projector.rowInput(for: catalogRow).workflowReadFailed)
    }

    @Test func feedbackFailurePresentationUsesTheCurrentCanonicalDecisionRevision() throws {
        var evidence = item(try request())
        evidence.discussionObservation = .unresolvedIncoming
        evidence.observedDiscussionFingerprint = "checked-discussions"
        evidence.feedback = [.init(id: 20, author: .init(id: 7, username: "reviewer", name: "Reviewer"),
            system: false, resolvable: true, resolved: false, resolvedBy: nil, body: "Please rename X")]
        var input = input(evidence: evidence, catalog: evidence)
        input.automation.applyPreset(.full, for: .codex)
        input.automation.scope.setEnabled(true, for: .init(host: account.host, username: account.username, projectID: 1, iid: 42))
        let context = MRFeedbackLaunchCoordinator.Context(request: try request(), noteIDs: [20],
            fingerprint: evidence.observedDiscussionFingerprint, notes: evidence.feedback,
            configuration: input.automation, decisionRevision: "decision-a")
        input.feedbackLaunchFailures = [.init(account: .init(host: account.host, username: account.username, revision: account.revision), context: context)]
        input.feedbackDecisionRevisions[evidence.id] = "decision-a"
        #expect(MRBoardProjector(input: input).attentionItems.first?.feedback.count == 1)
        input.feedbackDecisionRevisions[evidence.id] = "decision-b"
        #expect(MRBoardProjector(input: input).attentionItems.isEmpty)
    }

}
