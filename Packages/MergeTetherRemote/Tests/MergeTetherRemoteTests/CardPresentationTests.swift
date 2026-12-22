import Foundation
import Testing
@testable import MergeTetherRemote

@Suite struct CardPresentationTests {
    @Test func oldTimelineTitlesStillNeedTheirStatusBadge() throws {
        let legacy = #"{"phase":"waiting","badge":"Waiting","replaces":["status"]}"#
        let existing = try JSONDecoder().decode(RemoteCardStepStyle.self, from: Data(legacy.utf8))
        #expect(existing.titleIncludesStatus == nil)
        #expect(existing.detail == nil)
        let updated = RemoteCardStepStyle(phase: .waiting, badge: "Waiting", replaces: [.status], titleIncludesStatus: true)
        let decoded = try JSONDecoder().decode(RemoteCardStepStyle.self, from: JSONEncoder().encode(updated))
        #expect(decoded.titleIncludesStatus == true)
        #expect(decoded.badge == existing.badge)
    }

    @Test func timelineKeepsSecondaryContextSeparateFromTheFullExplanation() throws {
        let style = RemoteCardStepStyle(phase: .active, badge: "Codex", replaces: [.status, .launchReason],
                                        detail: "Discussion content changed")
        let decoded = try JSONDecoder().decode(RemoteCardStepStyle.self, from: JSONEncoder().encode(style))
        #expect(decoded == style)
        #expect(decoded.detail == "Discussion content changed")
    }

    @Test func aFailedPreviousStepCanReplaceItsOwnChipWithoutLosingDetails() throws {
        let json = """
        {"repository":"app","working":false,"chips":[
          {"title":"Conflict","symbol":"arrow.triangle.branch","timelineFailure":"conflict"},
          {"title":"In train","symbol":"arrow.triangle.branch"}],
         "steps":["Merge conflict","Review issue"],"currentStep":1,
         "stepStyle":{"phase":"action","badge":"Your turn","replaces":["attention"],"previousFailure":"conflict"}}
        """
        var text = try JSONDecoder().decode(RemoteCardText.self, from: Data(json.utf8))
        #expect(text.boardChips.map(\.title) == ["In train"])
        #expect(text.chips.count == 2)
        text.currentStep = nil
        #expect(text.boardChips.count == 2)
    }

    @Test func aManualReviewCanKeepAdditionalReasonsAlongsideTheTimeline() throws {
        var card = RemoteCard(id: "mr:1:2", title: "Test", project: "example/app", url: nil,
            presentation: .init(repository: "app", nextStep: "Review requested by Alex", working: false,
                                steps: ["Code review", "Check result"], currentStep: 0))
        let json = #"{"phase":"action","badge":"Your turn","replaces":["status"],"showsNextStep":true}"#
        card.presentation?.stepStyle = try JSONDecoder().decode(RemoteCardStepStyle.self, from: Data(json.utf8))
        #expect(card.boardNextStep == "Review requested by Alex")
        #expect(card.visibleNextStep == card.boardNextStep)
    }

    @Test func timelineOnlyCompactsAnIntactBoardCardAndKeepsDetailsAndActions() throws {
        var card = RemoteCard(id: "mr:1:2", title: "Test", project: "example/app", url: nil,
            actions: [.init(id: "stop", kind: .stopJob, token: "task")],
            presentation: .init(repository: "app", status: "Reviewing", nextStep: "Check result",
                                working: true, steps: ["Review", "Check result"], currentStep: 0))
        let legacy = try JSONDecoder().decode(RemoteCard.self, from: JSONEncoder().encode(card))
        #expect(legacy.presentation?.stepStyle == nil)
        #expect(legacy.boardStatus == "Reviewing")
        card.presentation?.stepStyle = .init(phase: .active, badge: "Codex", replaces: [.status])
        let copy = try JSONDecoder().decode(RemoteCard.self, from: JSONEncoder().encode(card))
        #expect(copy == card)
        #expect(copy.boardStatus == nil)
        #expect(copy.boardNextStep == nil)
        #expect(copy.visibleStatus == "Reviewing")
        #expect(copy.visibleNextStep == "Check result")
        #expect(copy.detailContextDigest == legacy.detailContextDigest)
        #expect(copy.actions == legacy.actions)

        card.presentation?.currentStep = 7
        #expect(card.boardStatus == "Reviewing")
        card.presentation?.steps = nil
        #expect(card.boardNextStep == "Check result")
    }

    @Test func aSecondMergeRequirementCannotBeHiddenByTheReviewTimeline() {
        var text = RemoteCardText(repository: "app", requirements: ["Waiting for a reviewer"],
                                  steps: ["Waiting for a reviewer", "Check merge"], currentStep: 0)
        text.stepStyle = .init(phase: .waiting, badge: "Waiting", replaces: [.status, .requirements])
        #expect(text.timelineStyle != nil)
        text.requirements?.append("Check merge permissions")
        #expect(text.timelineStyle == nil)
    }

    @Test func onlyTheCompactTimelineCanReplaceACorrespondingChip() throws {
        let failed = RemoteCardChip(title: "CI failed", symbol: "xmark.circle", timelineElement: .pipeline)
        let independent = RemoteCardChip(title: "Conflict", symbol: "arrow.triangle.branch")
        var text = RemoteCardText(repository: "app", chips: [failed, independent],
                                  steps: ["Pipeline failed", "Investigate failure"], currentStep: 0)
        #expect(text.boardChips == text.chips)
        text.stepStyle = .init(phase: .failed, badge: "CI", replaces: [.attention, .pipeline])
        let copy = try JSONDecoder().decode(RemoteCardText.self, from: JSONEncoder().encode(text))
        #expect(copy.chips == [failed, independent])
        #expect(copy.boardChips == [independent])
        text.steps = nil
        #expect(text.boardChips == text.chips)
    }

    @Test func boardAvatarsPrioritizeVisibleAuthorsAndIncludeOnlyAssigneesFromHiddenCards() throws {
        let urls = try (1...10).map { try #require(URL(string: "https://gitlab.example.org/avatar/\($0)")) }
        func person(_ index: Int) -> RemotePerson { .init(name: "User", username: nil, avatarURL: urls[index]) }
        var first = RemoteCard(id: "mr:1:1", title: "First", project: "example/app", url: nil,
            drafts: [.init(id: 1, body: "A reply", replyRecipients: [person(6), person(0)])],
            presentation: .init(repository: "app", authorAvatarURL: urls[0], approvalPeople: [
                .init(id: 1, name: "Approver", username: "approver", status: .approved, avatarURL: urls[2])
            ], assignees: [person(7)]))
        first.presentation?.statusPeopleMessage = .init(prefix: "", people: [person(3)], remainingCount: 0)
        first.presentation?.requirementPeopleMessage = .init(prefix: "", people: [person(4)], remainingCount: 0)
        first.presentation?.threadResolutionPeople = [person(5)]
        let second = RemoteCard(id: "mr:1:2", title: "Second", project: "example/app", url: nil,
            presentation: .init(repository: "app", authorAvatarURL: urls[1]))
        var board = RemoteBoard(hostSession: UUID(), account: "test",
            lanes: [.init(id: .own, cards: [first]), .init(id: .reviewed, cards: [second])])
        board.hiddenReviews = [.init(id: "mr:1:3", title: "Hidden", project: "example/app", url: nil,
            presentation: .init(repository: "app", authorAvatarURL: urls[9], assignees: [person(8)]))]
        board.hiddenOwn = [first]

        #expect(board.avatarThumbnailURLs == Array(urls.prefix(9)))
    }

    @Test func manualReplyLinksUseTheOriginalServiceAndDoNotBypassLegacyConfirmation() throws {
        let action = RemoteAction(id: "finishCommentReview", kind: .finishCommentReview, token: "current",
            label: "I’ve replied. Continue", confirmationID: "finishCommentReview.manual-replies")
        var card = RemoteCard(id: "mr:1:2:gh", title: "PR", project: "g/p", url: URL(string: "https://github.com/g/p/pull/2"),
            actions: [action], primaryCTA: .init(title: "Continue", destination: .actions, actionID: action.id))
        card.manualReplyNoteID = GitHubCommentKind.inline.noteID(75)
        card.agentCommentsDisabled = true
        let board = RemoteBoard(hostSession: UUID(), account: "me@host", lanes: [.init(id: .own, cards: [card])])
        let current = board.forClient(supportsCommentReview: true, supportsCommentWorkflows: true)
        let decoded = try JSONDecoder().decode(RemoteBoard.self, from: JSONEncoder().encode(current))
        #expect(decoded.cards[0].manualReplyURL?.absoluteString == "https://github.com/g/p/pull/2#discussion_r75")
        #expect(decoded.cards[0].agentCommentsDisabled == true)
        let previous = board.forClient(supportsCommentReview: true, supportsDraftSelection: true)
        #expect(previous.cards[0].manualReplyURL == nil && previous.cards[0].agentCommentsDisabled == nil)
        #expect(previous.cards[0].actions.first?.requiresExplicitConfirmation == true)
        let legacy = board.forClient(supportsCommentReview: true)
        #expect(legacy.cards[0].actions.isEmpty && legacy.cards[0].primaryCTA == nil)
    }

    @Test func compatibilityDropsUnsupportedActionsAndTheirButtons() {
        let merge = RemoteAction(id: "merge", kind: .merge, token: "merge")
        let stop = RemoteAction(id: "stopJob:1", kind: .stopJob, token: "stop")
        let card = RemoteCard(id: "mr:1:2", title: "MR", project: "repo", url: nil, actions: [merge, stop],
            primaryCTA: .init(title: "Merge", destination: .actions, actionID: merge.id),
            presentation: .init(repository: "repo", secondaryCTA: .init(title: "Stop", destination: .actions, actionID: stop.id)))
        let board = RemoteBoard(hostSession: UUID(), account: "me@host", lanes: [.init(id: .own, cards: [card])])

        let legacy = board.forClient(supportsCommentReview: true).cards.first
        #expect(legacy?.actions.isEmpty == true)
        #expect(legacy?.primaryCTA == nil)
        #expect(legacy?.presentation?.secondaryCTA == nil)
        #expect(board.forClient(supportsCommentReview: true, supportsMergeActions: true, supportsMRControls: true)
            .cards.first == card)
    }

    @Test(arguments: ["codex", "claude", "future-provider"])
    func codingProviderSurvivesBoardRoundTrip(_ provider: String) throws {
        let legacy = RemoteBoard(hostSession: UUID(), account: "me@host", lanes: [])
        let encoder = JSONEncoder()
        let encoded = try encoder.encode(legacy)
        var payload = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(payload["codingProvider"] == nil)

        payload["codingProvider"] = provider
        let board = try JSONDecoder().decode(RemoteBoard.self, from: JSONSerialization.data(withJSONObject: payload))
        let roundTrip = try JSONSerialization.jsonObject(with: encoder.encode(board)) as? [String: Any]
        #expect(roundTrip?["codingProvider"] as? String == provider)
    }

    @Test func pinStateAndCommandsRequireThePhoneCapabilityWithoutChangingLegacyDetailRequests() throws {
        let payload = Data(#"{"id":"mr:1:2","title":"MR","project":"g/p","detail":"","drafts":[],"pinned":true,"actions":[{"id":"editCard","kind":"editCard","token":"pin"}]}"#.utf8)
        let card = try JSONDecoder().decode(RemoteCard.self, from: payload)
        let board = RemoteBoard(hostSession: UUID(), account: "me@host", lanes: [.init(id: .own, cards: [card])])
        let modern = try #require(board.forClient(supportsCommentReview: true, supportsCardActions: true).cards.first)
        #expect(modern.pinned == true && modern.actions.map(\.kind) == [.editCard])
        let legacy = try #require(board.forClient(supportsCommentReview: true).cards.first)
        #expect(legacy.actions.isEmpty && legacy.pinned == nil)
        #expect(modern.detailContextDigest == legacy.detailContextDigest)
        let previousVersion = RemoteCard(id: card.id, title: card.title, project: card.project, url: nil)
        let request = try RemoteDetailRequest(card: previousVersion, board: board)
        #expect(request.matches(board.forClient(supportsCommentReview: true)))
    }

    @Test func assigneesSurviveTheWireWithoutChangingDetailIdentity() throws {
        let wire = Data(#"{"id":"mr:1:2","title":"MR","project":"g/p","detail":"","drafts":[],"actions":[],"presentation":{"repository":"p","chips":[],"working":false,"assignees":[{"name":"Sam Example","username":"sam"}]}}"#.utf8)
        let card = try JSONDecoder().decode(RemoteCard.self, from: wire)
        let encoded = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(card)) as? [String: Any])
        let presentation = try #require(encoded["presentation"] as? [String: Any])
        #expect(presentation["assignees"] as? [[String: String]] == [["name": "Sam Example", "username": "sam"]])

        let legacy = RemoteCard(id: card.id, title: card.title, project: card.project, url: nil,
            presentation: .init(repository: "p"))
        let legacyWire = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as? [String: Any])
        #expect((legacyWire["presentation"] as? [String: Any])?["assignees"] == nil)
        #expect(card.detailContextDigest == legacy.detailContextDigest)
        let board = RemoteBoard(hostSession: UUID(), account: "me@host", lanes: [.init(id: .own, cards: [card])])
        #expect(try RemoteDetailRequest(card: legacy, board: board).matches(board))
    }

    @Test func assigneeMetadataCannotPushAnOtherwiseValidSnapshotOverTheRelayLimit() throws {
        let wire = Data(#"{"repository":"p","chips":[],"working":false,"assignees":[{"name":"Sam Example","username":"sam"}]}"#.utf8)
        let presentation = try JSONDecoder().decode(RemoteCardText.self, from: wire)
        var card = RemoteCard(id: "mr:1:2", title: "MR", project: "g/p", url: nil,
            actions: [.init(id: "review", kind: .runReview, token: "current")], presentation: .init(repository: "p"))
        let session = UUID()
        func snapshot(_ card: RemoteCard) -> RemoteMessage {
            .init(type: .snapshot, board: .init(hostSession: session, account: "me@host", lanes: [.init(id: .own, cards: [card])]))
        }
        let encoder = JSONEncoder()
        let overhead = try encoder.encode(snapshot(card)).count
        card.detail = String(repeating: "x", count: RemoteCipher.maximumPayloadBytes - overhead)
        let limitSized = snapshot(card)
        card.presentation = presentation
        let oversized = snapshot(card)

        #expect(try encoder.encode(limitSized).count == RemoteCipher.maximumPayloadBytes)
        #expect(try encoder.encode(oversized).count > RemoteCipher.maximumPayloadBytes)
        let fitted = oversized.fittingSnapshotMetadata()
        #expect(fitted.board == limitSized.board)
        #expect(try encoder.encode(fitted).count <= RemoteCipher.maximumPayloadBytes)
    }

    @Test func stackListsYieldToTheBoardAtTheRelayLimit() throws {
        let url = try #require(URL(string: "https://gitlab.example.test/g/p/-/merge_requests/2"))
        var card = RemoteCard(id: "mr:1:2", title: "Child", project: "g/p", url: url,
            dependencies: .init(stackPosition: "2/2"))
        let session = UUID()
        func snapshot(_ card: RemoteCard) -> RemoteMessage {
            .init(type: .snapshot, board: .init(hostSession: session, account: "me@host", lanes: [.init(id: .own, cards: [card])]))
        }
        let encoder = JSONEncoder()
        let overhead = try encoder.encode(snapshot(card)).count
        card.detail = String(repeating: "x", count: RemoteCipher.maximumPayloadBytes - overhead)
        let limitSized = snapshot(card)
        card.dependencies?.stackMembers = [.init(reference: "!2", title: "Child", url: url, isCurrentRequest: true)]
        let oversized = snapshot(card)
        #expect(try encoder.encode(oversized).count > RemoteCipher.maximumPayloadBytes)
        let fitted = oversized.fittingSnapshotMetadata()
        #expect(try encoder.encode(fitted).count == encoder.encode(limitSized).count)
        #expect(fitted.board?.cards.map(\.id) == [card.id])
        #expect(fitted.board?.cards.first?.dependencies == limitSized.board?.cards.first?.dependencies)
    }

    @Test func issueTagsSurviveTheWireWithoutChangingDetailIdentity() throws {
        let wire = Data(##"{"id":"mr:1:2","title":"Fix retries","project":"g/p","head":"head","detail":"","drafts":[],"actions":[],"issues":[{"reference":"#123","title":"Retry payments","url":"https://gitlab.example.test/g/p/-/issues/123"},{"reference":"PAY-73"}]}"##.utf8)
        let upgraded = try JSONDecoder().decode(RemoteCard.self, from: wire)
        let legacy = RemoteCard(id: "mr:1:2", title: "Fix retries", project: "g/p", url: nil, head: "head")
        let board = RemoteBoard(hostSession: UUID(), account: "me@host", lanes: [.init(id: .own, cards: [upgraded])])

        let encoded = try JSONEncoder().encode(upgraded)
        let decoded = try JSONSerialization.jsonObject(with: encoded)
        let object = try #require(decoded as? [String: Any])
        let issues = object["issues"] as? [[String: String]]
        #expect(issues?.compactMap { $0["reference"] } == ["#123", "PAY-73"])
        #expect(issues?.last?["url"] == nil)
        #expect(try RemoteDetailRequest(card: legacy, board: board).matches(board))
        #expect(upgraded.detailContextDigest == legacy.detailContextDigest)
    }

    @Test(arguments: [
        ("#42", "https://gitlab.example.test/group/team/backend/-/issues/42", "group/team/backend", "#42"),
        ("#42", "https://gitlab.example.test/group/team/frontend/-/issues/42", "group/team/frontend", "frontend #42"),
        ("#42", "https://gitlab.example.test/group/subgroup/frontend/-/work_items/42?view=full", "group/subgroup/frontend", "frontend #42"),
        ("#42", "https://gitlab.example.test/group/teams/backend/-/issues/42", "group/teams/backend", "backend #42"),
        ("#42", "https://gitlab.example.test/other/backend/-/issues/42", "other/backend", "backend #42"),
        ("#42", "https://gitlab.other.test/group/team/backend/-/issues/42", "group/team/backend", "backend #42"),
        ("#42", "https://gitlab.example.test:8443/group/team/backend/-/issues/42", "group/team/backend", "backend #42"),
        ("#42", "https://GITLAB.example.test:443/group/team/backend/-/issues/42#note_1", "group/team/backend", "#42"),
        ("group/team/backend#42", nil, "group/team/backend", "#42"),
        ("group/team/frontend#42", nil, "group/team/frontend", "frontend #42"),
        ("frontend#42", nil, nil, "frontend #42"),
        ("PAY-42", "https://tracker.example.test/browse/PAY-42", nil, "PAY-42"),
    ] as [(String, String?, String?, String)])
    func issueReferencesSeparateTheShortLabelFromTheFullProjectPath(_ example: (reference: String, url: String?, projectPath: String?, label: String)) throws {
        let mergeRequest = try #require(URL(string: "https://gitlab.example.test/group/team/backend/-/merge_requests/12"))
        let issue = RemoteMRIssue(reference: example.reference, url: example.url.flatMap { URL(string: $0) })

        let reference = issue.displayReference(relativeTo: mergeRequest)

        #expect(reference.projectPath == example.projectPath)
        #expect(reference.label == example.label)
    }

    @Test func githubIssuesKeepTheOwnerAndMatchOnlyTheSameRepositoryAndHost() throws {
        let pr = try #require(URL(string: "https://hub.example.test/team/backend/pull/42"))
        for (root, label) in [("hub.example.test/team", "#7"), ("hub.example.test/tools", "backend #7"),
                              ("github.com/team", "backend #7")] {
            let item = RemoteMRIssue(reference: "#7", url: URL(string: "https://\(root)/backend/issues/7"))
            let reference = item.displayReference(relativeTo: pr)
            #expect(reference.label == label)
            #expect(reference.projectPath == "\(root.split(separator: "/").last!)/backend")
        }
    }

    @Test func issueNamesCanBeTrimmedToFitWithoutLosingTheirLinksOrBoardActions() throws {
        var card = RemoteCard(id: "mr:1:2", title: "Fix retries", project: "g/p", url: nil,
            detail: String(repeating: "x", count: 130_200), actions: [.init(id: "review", kind: .runReview, token: "current")])
        let url = try #require(URL(string: "https://gitlab.example.test/g/p/-/issues/123"))
        card.issues = [.init(reference: "#123", title: String(repeating: "y", count: 900), url: url)]
        let board = RemoteBoard(hostSession: UUID(), account: "me@host", lanes: [.init(id: .own, cards: [card])])
        let message = RemoteMessage(type: .snapshot, board: board)

        let fitted = message.fittingSnapshotMetadata()

        #expect(try JSONEncoder().encode(message).count > RemoteCipher.maximumPayloadBytes)
        #expect(try JSONEncoder().encode(fitted).count <= RemoteCipher.maximumPayloadBytes)
        #expect(fitted.board?.cards.first?.issues == [.init(reference: "#123", url: url)])
        #expect(fitted.board?.cards.first?.actions == card.actions)
    }

    @Test func onlyPlainOverviewShortcutsDuplicateTheCardTap() {
        #expect(RemoteCardCTA(title: "Show details", destination: .overview).duplicatesCardTap)
        #expect(!RemoteCardCTA(title: "Run", destination: .overview, actionID: "run").duplicatesCardTap)
        #expect(!RemoteCardCTA(title: "Review drafts", destination: .drafts).duplicatesCardTap)
        #expect(!RemoteCardCTA(title: "View discussions", destination: .discussions).duplicatesCardTap)
    }

    @Test func approvalPeopleAreAdditiveDisplayMetadataAndOlderPhonesCanStillReadDetails() throws {
        let viewer = RemoteApprovalPerson(id: 7, name: "Reviewer", username: "me", status: .approved)
        let card = RemoteCard(id: "mr:1:2", title: "Feature", project: "g/p", url: nil,
            presentation: .init(repository: "p", approvalPeople: [viewer], viewerApprovalID: 7))
        let board = RemoteBoard(hostSession: UUID(), account: "me@host", lanes: [.init(id: .reviewed, cards: [card])])
        let wire = try JSONDecoder().decode(RemoteCard.self, from: JSONEncoder().encode(card))
        #expect(wire.presentation?.approvalPeople == [viewer])
        #expect(wire.presentation?.viewerApprovalID == 7)
        #expect(wire.actions.isEmpty)
        var legacy = card
        legacy.presentation?.approvalPeople = nil; legacy.presentation?.viewerApprovalID = nil
        #expect(try RemoteDetailRequest(card: legacy, board: board).matches(board))
        #expect(try RemoteDetailRequest(card: legacy, board: board, presentationIndependent: true).matches(board))
    }

    @Test(arguments: [RemoteActionKind.personalApprove, .removeApproval])
    func personalApprovalActionsRequireThePhoneCapability(_ kind: RemoteActionKind) throws {
        let approval = RemoteAction(id: "approve", kind: .approve, token: "legacy")
        let personal = RemoteAction(id: kind.rawValue, kind: kind, token: "checked")
        var card = RemoteCard(id: "mr:1:2", title: "Feature", project: "g/p", url: nil, actions: [approval, personal],
            presentation: .init(repository: "p"))
        card.presentation?.automaticApprovalOff = true
        let board = RemoteBoard(hostSession: UUID(), account: "me@host", lanes: [.init(id: .reviewed, cards: [card])])
        let compatible = board.forClient(supportsCommentReview: true, supportsMRControls: true).cards[0]
        #expect(compatible.actions == [approval])
        #expect(compatible.presentation?.automaticApprovalOff == nil)
        #expect(board.forClient(supportsCommentReview: true, supportsPersonalApproval: true).cards[0] == card)
        #expect(personal.suppressibleConfirmationID == nil)
    }

    @Test func olderPhonesNeverReceiveMarkReadyOrItsExecutableCTA() throws {
        let action = try JSONDecoder().decode(RemoteAction.self,
            from: Data(#"{"id":"markReady","kind":"markReady","token":"checked"}"#.utf8))
        let cta = RemoteCardCTA(title: "Mark ready", destination: .actions, actionID: action.id)
        let card = RemoteCard(id: "mr:1:2", title: "Draft: Feature", project: "g/p", url: nil,
            actions: [action], primaryCTA: cta,
            presentation: .init(repository: "p", secondaryCTA: cta))
        let board = RemoteBoard(hostSession: UUID(), account: "me@host", lanes: [.init(id: .own, cards: [card])])
        let legacy = board.forClient(supportsCommentReview: true, supportsMergeActions: true, supportsMRControls: true)
        #expect(legacy.cards[0].actions.isEmpty)
        #expect(legacy.cards[0].primaryCTA?.actionID == nil)
        #expect(legacy.cards[0].presentation?.secondaryCTA == nil)
        #expect(board.forClient(supportsCommentReview: true, supportsMarkReady: true).cards[0] == card)
    }

    @Test func olderPhonesCanReadDetailsAfterDroppingActionLinksAndAnUnknownDestination() throws {
        // given
        var card = RemoteCard(id: "mr:1:2", title: "MR", project: "g/p", url: nil,
            primaryCTA: .init(title: "Discussions", destination: .discussions))
        card.presentation = .init(repository: "p", secondaryCTA: .init(title: "Retry", destination: .actions, actionID: "retry"))
        let board = RemoteBoard(hostSession: UUID(), account: "me@host", lanes: [.init(id: .own, cards: [card])])
        // when
        var legacy = card
        legacy.primaryCTA?.destination = .overview
        legacy.presentation?.secondaryCTA?.actionID = nil
        // then
        #expect(try RemoteDetailRequest(card: legacy, board: board).matches(board))
    }

    @Test(arguments: [RemoteCardCTA.Destination.drafts, .feedback, .assistantRuns, .actions, .setup, .discussions])
    func cardSelectionKeepsTheTappedDestinationSeparateFromTheHeader(_ destination: RemoteCardCTA.Destination) {
        let card = RemoteCard(id: "mr:1:2", title: "MR", project: "g/p", url: nil,
            primaryCTA: .init(title: "Primary", destination: .drafts))
        let selection = RemoteCardSelection(card: card, cta: .init(title: "Tapped", destination: destination))
        #expect(selection.destination == destination)
        #expect(selection.needsDetails == [.feedback, .assistantRuns, .discussions].contains(destination))
        #expect(RemoteCardSelection(card: card).destination == .overview)
        #expect(selection.action(in: card) == nil)
    }

    @Test func onlyTheQuotedTimelineReplyCanOpenItsUniqueThread() throws {
        var card = RemoteCard(id: "mr:1:2", title: "MR", project: "g/p", url: nil)
        card.presentation = .init(repository: "g/p", steps: ["Discussion changed", "Review", "Check result"], currentStep: 1)
        card.presentation?.stepStyle = .init(phase: .active, badge: "Codex", replaces: [.status])
        card.presentation?.stepStyle?.stepDetails = [
            .init(title: "1 new comment", comments: [.init(noteID: 43, author: "Max", label: "Reply", excerpt: "Done")]),
            .init(title: "Scope", facts: [.init(label: "Target", value: "main")]), nil
        ]
        let decoded = try JSONDecoder().decode(RemoteCard.self, from: JSONEncoder().encode(card))
        #expect(decoded.presentation?.timelineStyle?.info(at: 1, count: 3)?.facts.first?.value == "main")
        #expect(decoded.presentation?.timelineStyle?.info(at: 2, count: 3) == nil)
        let selection = RemoteCardSelection(card: decoded, quotedNoteID: 43)
        let reply = RemoteDetailNote(id: "43", body: "Done")
        let thread = RemoteDetailThread(id: "target", state: .resolved, notes: [.init(id: "42", body: "Fix"), reply])
        #expect(selection.destination == .discussions && selection.needsDetails)
        #expect(selection.action(in: card) == nil)
        #expect(selection.quotedThreadID(in: [thread]) == "target")
        #expect(selection.quotedThreadID(in: [thread, .init(id: "other", state: .open, notes: [reply])]) == nil)
        #expect(selection.quotedThreadID(in: [.init(id: "other", state: .open, notes: [reply, reply])]) == nil)
        #expect(RemoteCardSelection(card: card, quotedNoteID: 42).quotedNoteID == nil)
        card.presentation?.steps?.removeLast()
        #expect(RemoteCardSelection(card: card, quotedNoteID: 43).quotedNoteID == nil)
        #expect(card.presentation?.timelineStyle?.info(at: 0, count: 2) == nil)
    }

    @Test func tappingAQuoteFindsItsOriginalThreadAfterDetailsArrive() {
        var card = RemoteCard(id: "mr:1:2", title: "MR", project: "g/p", url: nil)
        card.presentation = .init(repository: "g/p")
        card.presentation?.reviewSummary = .init(kind: .blocker, title: "Finding", detail: "Please check",
                                                 detailIsQuote: true, noteID: 42)
        let selection = RemoteCardSelection(card: card, quotedNoteID: 42)
        #expect(selection.destination == .discussions && selection.needsDetails)
        #expect(selection.cta == nil && selection.action(in: card) == nil)
        #expect(selection.quotedThreadID(in: nil) == nil)
        let other = RemoteDetailThread(id: "other", state: .open, notes: [.init(id: "1", body: "Please check")])
        let thread = RemoteDetailThread(id: "target", state: .resolved,
            notes: [.init(id: "42", body: "Edited"), .init(id: "43", body: "Done")])
        #expect(selection.quotedThreadID(in: [other]) == nil)
        #expect(selection.quotedThreadID(in: [other, thread]) == "target")
        #expect(selection.quotedThreadID(in: [thread, thread]) == nil)
        #expect(RemoteCardSelection(card: card).destination == .overview)
        #expect(RemoteCardSelection(card: card, quotedNoteID: 43).quotedNoteID == nil)
        card.presentation?.reviewSummary = .init(kind: .blocker, title: "Hold", detail: "1 open thread", noteID: 42)
        #expect(RemoteCardSelection(card: card, quotedNoteID: 42).quotedNoteID == nil)
    }

    @Test(arguments: ["unchanged", "head", "token", "missing", "unrelated"])
    func actionSelectionUsesOnlyTheExactCommandFromTheTappedCard(_ change: String) {
        // given
        let action = RemoteAction(id: "retry", kind: .retryJob, token: "current")
        let cta = RemoteCardCTA(title: "Retry", destination: .actions, actionID: "retry")
        let card = RemoteCard(id: "mr:1:2", title: "MR", project: "g/p", url: nil, head: "old",
            actions: [action, .init(id: "other", kind: .prepare, token: "other")], primaryCTA: cta)
        let selection = RemoteCardSelection(card: card, cta: cta)
        var current = card
        switch change {
        case "head": current.head = "new"
        case "token": current.actions[0].token = "new"
        case "missing": current.actions.removeFirst()
        case "unrelated": current.id = "mr:1:3"
        default: break
        }
        // when + then
        #expect(selection.action(in: current) == (change == "unchanged" ? action : nil))
    }

    @Test func actionCTAsKeepTheirExactCommandWhileOlderPhonesCanStillReadDetails() throws {
        // given
        let data = Data(#"{"title":"Retry run","destination":"actions","actionID":"job:retry"}"#.utf8)
        let cta = try JSONDecoder().decode(RemoteCardCTA.self, from: data)
        let card = RemoteCard(id: "mr:1:2", title: "MR", project: "g/p", url: nil,
            actions: [.init(id: "job:retry", kind: .retryJob, token: "current")], primaryCTA: cta)
        let board = RemoteBoard(hostSession: UUID(), account: "me@host", lanes: [.init(id: .own, cards: [card])])

        // when
        let wire = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(cta)) as? [String: Any])
        struct OlderCTA: Codable { let title: String; let destination: RemoteCardCTA.Destination }
        let older = try JSONDecoder().decode(OlderCTA.self, from: data)
        var legacy = card
        legacy.primaryCTA = try JSONDecoder().decode(RemoteCardCTA.self, from: JSONEncoder().encode(older))

        // then
        #expect(wire["actionID"] as? String == "job:retry")
        #expect(try RemoteDetailRequest(card: legacy, board: board).matches(board))
    }

    @Test func activeAgentMarkersSurviveTheWireWithoutBreakingOlderPeers() throws {
        let legacy = Data(#"{"repository":"repo","status":"Monitoring MR","working":false,"chips":[]}"#.utf8)
        #expect(try JSONDecoder().decode(RemoteCardText.self, from: legacy).statusSymbol == nil)
        let current = RemoteCardText(repository: "repo", status: "Checking replies · Claude CLI", working: true,
            pendingDrafts: "1 unpublished draft", statusSymbol: "sparkle.magnifyingglass")
        let data = try JSONEncoder().encode(current)
        #expect(try JSONDecoder().decode(RemoteCardText.self, from: data) == current)
        struct LegacyText: Decodable { let status: String; let working: Bool }
        let oldPhone = try JSONDecoder().decode(LegacyText.self, from: data)
        #expect(oldPhone.status == current.status && oldPhone.working)
    }

    @Test func draftWarningsAreAdditiveAndSurviveTheWire() throws {
        let legacy = try JSONDecoder().decode(RemoteDraft.self, from: Data(#"{"id":11,"body":"Reply"}"#.utf8))
        #expect(legacy.publicationWarnings == nil)
        let warned = RemoteDraft(id: 12, body: "/merge", context: "thread",
            publicationWarnings: ["Draft #12 contains potential GitLab quick actions.", "Thread thread"])
        #expect(try JSONDecoder().decode(RemoteDraft.self, from: JSONEncoder().encode(warned)) == warned)
        let board = RemoteBoard(hostSession: UUID(), account: "me@host", lanes: [.init(id: .drafts,
            cards: [.init(id: "mr:1:2", title: "MR", project: "g/p", url: nil, drafts: [warned])])])
        #expect(board.forClient(supportsCommentReview: false).cards.first?.drafts == [warned])
    }

    @Test(arguments: [false, true])
    func anAdditiveAutomationPauseSurvivesTheWireAndLegacyClientFiltering(_ paused: Bool) throws {
        let board = RemoteBoard(hostSession: UUID(), account: "me@host", lanes: [])
        var payload = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(board)) as? [String: Any])
        payload["automationPaused"] = paused
        let decoded = try JSONDecoder().decode(RemoteBoard.self, from: JSONSerialization.data(withJSONObject: payload))
        let compatible = decoded.forClient(supportsCommentReview: false, supportsMergeActions: false)
        let wire = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(compatible)) as? [String: Any])
        #expect(wire["automationPaused"] as? Bool == paused)
        struct LegacyBoard: Decodable { let account: String; let partial: Bool }
        let legacy = try JSONDecoder().decode(LegacyBoard.self, from: JSONEncoder().encode(compatible))
        #expect(legacy.account == board.account && legacy.partial == false)
    }

    @Test func anOlderHostWithoutThePauseFlagRemainsDecodableWithoutInventingAState() throws {
        let board = RemoteBoard(hostSession: UUID(), account: "me@host", lanes: [])
        let decoded = try JSONDecoder().decode(RemoteBoard.self, from: JSONEncoder().encode(board))
        let wire = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: Any])
        #expect(wire["automationPaused"] == nil)
    }

    @Test func olderPhonesReceiveOnlyActionsTheirDecoderUnderstands() {
        let actions: [RemoteAction] = [.init(id: "approve", kind: .approve, token: "a"),
            .init(id: "deleteDraft:11", kind: .deleteDraft, token: "b"),
            .init(id: "finishCommentReview", kind: .finishCommentReview, token: "c")]
        let board = RemoteBoard(hostSession: UUID(), account: "me@host", lanes: [
            .init(id: .own, cards: [.init(id: "mr:1:2", title: "Example", project: "g/p", url: nil, actions: actions,
                primaryCTA: .init(title: "Finish comment review", destination: .drafts))])])
        #expect(board.forClient(supportsCommentReview: false).cards.first?.actions.map(\.kind) == [.approve])
        #expect(board.forClient(supportsCommentReview: false).cards.first?.primaryCTA == nil)
        #expect(board.forClient(supportsCommentReview: true).cards.first?.actions == actions)
    }

    @Test func olderPhonesKeepDraftDeletionWithoutReceivingDismissal() throws {
        let delete = RemoteAction(id: "deleteDraft:11", kind: .deleteDraft, token: "a")
        let dismiss = RemoteAction(id: "ignoreReviewFinding:11", kind: .ignoreReviewFinding, token: "b")
        let board = RemoteBoard(hostSession: UUID(), account: "me@host", lanes: [
            .init(id: .reviewed, cards: [.init(id: "mr:1:2", title: "Example", project: "g/p", url: nil,
                actions: [delete, dismiss])])])
        #expect(board.forClient(supportsCommentReview: true, supportsMRControls: true).cards.first?.actions == [delete])
        #expect(board.forClient(supportsCommentReview: true, supportsDraftFindingDismissal: true).cards.first?.actions == [delete, dismiss])
        #expect(board.forClient(supportsCommentReview: false, supportsDraftFindingDismissal: true).cards.first?.actions.isEmpty == true)
    }

    @Test func optionalApprovalsSurviveTheWireWithTheirActualCount() throws {
        let progress = try #require(RemoteApprovalProgress(completed: 0, required: 0, received: 3))
        let decoded = try JSONDecoder().decode(RemoteApprovalProgress.self, from: JSONEncoder().encode(progress))
        #expect(decoded.completed == 0 && decoded.required == 0 && decoded.received == 3)
    }
    @Test func requiredApprovalProgressSurvivesTheWireWithoutAddingACommand() throws {
        let progress = try #require(RemoteApprovalProgress(completed: 1, required: 2))
        let card = RemoteCard(id: "mr:1:2", title: "Example", project: "group/repo", url: nil, approvals: progress)
        let decoded = try JSONDecoder().decode(RemoteCard.self, from: JSONEncoder().encode(card))
        #expect(decoded.approvals?.completed == 1 && decoded.approvals?.required == 2)
        #expect(decoded.actions.isEmpty)
        #expect(RemoteApprovalProgress(completed: -1, required: 2) == nil)
        #expect(RemoteApprovalProgress(completed: 3, required: 2) == nil)
    }

    @Test func invalidRemoteApprovalProgressIsRejected() {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(RemoteApprovalProgress.self, from: Data(#"{"completed":3,"required":2}"#.utf8))
        }
    }
    @Test func attentionAndNavigationSurviveTheWireWithoutGrantingACommand() throws {
        let data = Data(#"{"id":"mr:1:2","title":"Example","project":"group/repo","detail":"Review needed","drafts":[],"actions":[],"needsAttention":true,"primaryCTA":{"title":"Review comments","destination":"drafts"},"mergeRequestIID":2}"#.utf8)
        let card = try JSONDecoder().decode(RemoteCard.self, from: data)
        let wire = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(card)) as? [String: Any])
        #expect(wire["needsAttention"] as? Bool == true)
        #expect((wire["primaryCTA"] as? [String: Any])?["destination"] as? String == "drafts")
        #expect(wire["mergeRequestIID"] as? Int == 2)
        #expect(card.actions.isEmpty)
    }

    @Test func oldMacPayloadStillDecodesWithoutClaimingAKnownAttentionState() throws {
        let data = Data(#"{"id":"mr:1:2","title":"Example","project":"group/repo","head":"abcdef","detail":"Old Mac","drafts":[],"actions":[]}"#.utf8)
        let card = try JSONDecoder().decode(RemoteCard.self, from: data)
        #expect(card.title == "Example")
        #expect(card.head == "abcdef")
        let wire = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(card)) as? [String: Any])
        #expect(wire["needsAttention"] == nil)
        #expect(wire["primaryCTA"] == nil)
        #expect(card.approvals == nil)
    }
    @Test func anUnknownFutureNavigationDestinationFallsBackToTheOverview() throws {
        let data = Data(#"{"id":"mr:1:2","title":"Example","project":"group/repo","detail":"","drafts":[],"actions":[],"primaryCTA":{"title":"Inspect","destination":"futureSection"}}"#.utf8)
        let card = try JSONDecoder().decode(RemoteCard.self, from: data)
        #expect(card.primaryCTA?.destination == .overview)
        #expect(card.actions.isEmpty)
    }

}

@Test func oldPhonesNeverReceiveMergeActionEnumCases() throws {
    let actions = [RemoteAction(id: "merge", kind: .merge, token: "checked"),
                   RemoteAction(id: "enqueue", kind: .enqueueMerge, token: "checked"),
                   RemoteAction(id: "resolve", kind: .resolveThreads, token: "checked"),
                   RemoteAction(id: "check", kind: .checkThreads, token: "checked")]
    let board = RemoteBoard(hostSession: UUID(), account: "me@host", lanes: [
        .init(id: .own, cards: [.init(id: "mr", title: "Feature", project: "g/p", url: nil, actions: actions)])])
    #expect(board.forClient(supportsCommentReview: true).cards[0].actions.isEmpty)
    #expect(board.forClient(supportsCommentReview: true, supportsMergeActions: true).cards[0].actions == actions)
    let oldCompatible = try JSONSerialization.jsonObject(with: JSONEncoder().encode(board.forClient(supportsCommentReview: true)))
    #expect(!String(describing: oldCompatible).contains("enqueueMerge"))
}
import Foundation
