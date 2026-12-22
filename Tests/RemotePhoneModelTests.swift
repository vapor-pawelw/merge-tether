import Foundation
import Observation
import os
import Testing
import MergeTetherRemote

@MainActor @Suite struct RemotePhoneModelTests {
    @Test func laneRowsRetainFilteredOrderAndPlaceHeadingsAtSectionBoundaries() throws {
        let paused = try #require(RemoteBoardOrderGroup(lane: .reviewed, automationEnabled: false,
            pinned: false, cardIDs: ["new", "legacy", "idle"]))
        var promoted = RemoteCard(id: "new", title: "", project: "", url: nil)
        promoted.orderGroup = paused
        promoted.boardTraits = .init(needsAttention: true, isNew: true, isInactive: false)
        var legacy = RemoteCard(id: "legacy", title: "", project: "", url: nil)
        legacy.orderGroup = paused
        var idle = RemoteCard(id: "idle", title: "", project: "", url: nil)
        idle.orderGroup = paused
        idle.boardTraits = .init(needsAttention: false, isNew: false, isInactive: true)
        let active = try #require(RemoteBoardOrderGroup(lane: .reviewed, automationEnabled: true,
            pinned: false, cardIDs: ["active"]))
        var automated = RemoteCard(id: "active", title: "", project: "", url: nil)
        automated.orderGroup = active

        let rows = RemoteLaneRows(cards: [promoted, automated, legacy, idle])
        #expect(rows.positions.map(\.id) == ["new", "active", "legacy", "idle"])
        #expect(rows.positions.map(\.index) == [0, 1, 2, 3])
        #expect(rows.positions.map(\.heading) == [.manual, nil, .inactive, nil])
        #expect(rows.inactiveCount == 2)
        #expect(rows.hasAutomation && rows.hasPromotedReview)
        let filtered = RemoteLaneRows(cards: [idle])
        #expect(filtered.positions.first?.heading == .inactive)
        #expect(filtered.inactiveCount == 1)
        #expect(!filtered.hasAutomation && !filtered.hasPromotedReview)
        #expect(RemoteLaneRows(cards: []).positions.isEmpty)
    }

    @Test func lanePositionsTrackDependencyAndOrderChangesWithoutIncludingCardText() {
        var card = RemoteCard(id: "one", title: "Original", project: "", url: nil)
        let other = RemoteCard(id: "two", title: "Other", project: "", url: nil)
        let original = RemoteLaneRows(cards: [card, other]).positions
        card.title = "Updated"
        #expect(RemoteLaneRows(cards: [card, other]).positions == original)
        #expect(RemoteLaneRows(cards: [other, card]).positions != original)
        card.dependencies = .init(stackPosition: "1/2")
        #expect(RemoteLaneRows(cards: [card, other]).positions != original)
    }

    @Test func draftHeadingSurvivesFilteringAndSnapshotsWithoutReviewTraits() {
        let ready = RemoteCard(id: "ready", title: "", project: "", url: nil,
            presentation: .init(repository: "", isDraft: false))
        let drafts = ["first", "second"].map { id in
            RemoteCard(id: id, title: "", project: "", url: nil, presentation: .init(repository: "", isDraft: true))
        }
        let rows = RemoteLaneRows(cards: [ready] + drafts, groupsDrafts: true)
        #expect(rows.positions.map(\.heading) == [nil, .drafts, nil])
        #expect(RemoteLaneRows(cards: drafts, groupsDrafts: true).positions.map(\.heading) == [.drafts, nil])
        #expect(RemoteLaneRows(cards: [ready], groupsDrafts: true).positions.map(\.heading) == [nil])
    }

    @Test(arguments: [CodeHost.gitLab, .gitHub])
    func draftControlsMatchTheCountForUniqueNonemptyDraftsOnTheCurrentBoard(_ provider: CodeHost) async throws {
        let f = try PhoneFixture(), model = f.model
        let card = RemoteCard(id: provider.scopedCardID("mr:5:42"), title: "Test", project: "example/app", url: nil,
            head: "abc", drafts: [
                .init(id: 1, body: "First"), .init(id: 2, body: " \n\t"), .init(id: 3, body: "Duplicate"),
                .init(id: 3, body: ""), .init(id: 0, body: "Invalid"), .init(id: 4, body: "Another")
            ])
        var board = f.board
        board.lanes.append(.init(id: .reviewed, cards: [card]))
        board.draftRegeneration = .init(card: .init(id: RemoteDraftRegenerationControl.cardID,
            title: "", project: "", url: nil), count: 7)
        let capability = [RemoteMessage.draftRegenerationCapability]
        model.connect(); await model.refresh(); await f.reply(board: board)
        #expect(model.draftRegenerationCount(for: .all) == 0)
        #expect(model.draftRegenerationTargets(for: card.id) == nil)

        await model.refresh(force: true); await f.reply(board: board, capabilities: capability)
        let targets = try #require(model.draftRegenerationTargets(for: card.id))
        #expect(targets.mergeRequest == .mergeRequest(projectID: 5, iid: 42))
        #expect(model.draftRegenerationCount(for: targets.mergeRequest) == 2)
        #expect(model.draftRegenerationCount(for: .all) == 7)
        for id in 0...4 {
            let scope = DraftRegenerationScope.draft(projectID: 5, iid: 42, draftID: id)
            let eligible = id == 1 || id == 4
            #expect(targets.draft(id) == (eligible ? scope : nil))
            #expect(model.draftRegenerationCount(for: scope) == (eligible ? 1 : 0))
        }

        board.lanes[1].cards[0].head = nil
        await model.refresh(force: true); await f.reply(board: board, capabilities: capability)
        #expect(model.draftRegenerationTargets(for: card.id) == nil)
        #expect(model.draftRegenerationCount(for: targets.mergeRequest) == 0)
        #expect(await model.startDraftRegeneration(targets.mergeRequest, style: nil) == false)
        #expect(f.transports[0].sent.compactMap(\.command).isEmpty)
    }

    @Test func detailSectionsMatchAvailableDraftsAndControlsWhileReadingDetails() {
        var card = RemoteCard(id: "mr:1:42", title: "Test", project: "example/app", url: nil,
            actions: [.init(id: "origin", kind: .setCommentOrigin, token: "1"),
                      .init(id: "reviewers", kind: .editReviewers, token: "2")])
        let loading = RemoteCardSections(card: card, actionCard: card, details: nil)
        #expect(loading.drafts.isEmpty)
        #expect(!loading.hasActions)
        #expect(loading.details == nil)

        card.drafts = [.init(id: 1, body: "A private reply")]
        card.actions.append(.init(id: "publishDraft:1", kind: .publishDraft, token: "3"))
        let details = RemoteMRDetails(checkedAt: .now)
        let drafts = RemoteCardSections(card: card, actionCard: card, details: details)
        #expect(drafts.drafts == card.drafts)
        #expect(!drafts.hasActions)
        #expect(drafts.details == details)

        let publish = RemoteAction(id: "publish", kind: .publish, token: "4")
        card.actions.append(publish)
        let active = RemoteCardSections(card: card, actionCard: card, details: details)
        #expect(active.hasActions)
        #expect(active.actions == [publish])
        let removed = RemoteCardSections(card: card, actionCard: nil, details: details)
        #expect(!removed.hasActions)
        #expect(removed.drafts == card.drafts)
    }

    @Test func detailSectionsKeepManualRepliesAndRecoveryReachableWithoutOtherActions() throws {
        let url = try #require(URL(string: "https://gitlab.example.org/example/app/-/merge_requests/42"))
        var card = RemoteCard(id: "mr:1:42", title: "Test", project: "example/app", url: url)
        card.manualReplyNoteID = 5
        let manual = RemoteCardSections(card: card, actionCard: card, details: nil)
        #expect(manual.hasActions)
        #expect(manual.manualReplyURL == card.manualReplyURL)

        card.manualReplyNoteID = nil
        var details = RemoteMRDetails(checkedAt: .now)
        details.followUpRecovery = .init(stage: .stopped, reason: nil, diagnostics: nil, comments: [],
            commentCount: nil, retryActionID: "job:retry")
        #expect(RemoteCardSections(card: card, actionCard: card, details: details).hasActions)
        let retry = RemoteAction(id: "job:retry", kind: .retryJob, token: "retry")
        card.actions = [retry]
        let recovery = RemoteCardSections(card: card, actionCard: card, details: details)
        #expect(recovery.hasActions)
        #expect(recovery.recoveryActions == [retry])
        #expect(recovery.actions.isEmpty)
    }

    @Test func mergeResultAllowsLocalDraftSelectionButBlocksPublicationUntilAcknowledged() async throws {
        let f = try PhoneFixture(), model = f.model
        let merge = RemoteAction(id: "enqueueMerge", kind: .enqueueMerge, token: "checked")
        let publish = RemoteAction(id: RemoteDraftPublication.actionID, kind: .publish, token: "publication")
        let token = String(repeating: "a", count: 64)
        var board = f.board
        var card = RemoteCard(id: "mr:1:2", title: "Retry", project: "example", url: nil,
            drafts: [.init(id: 1, body: "Cover the retry")], actions: [merge, publish])
        card.draftPublication = .init(drafts: [.init(id: 1, token: token, selectedByDefault: true)])
        board.lanes[0].cards = [card]
        model.connect(); await model.refresh(); await f.reply(board: board)
        let transport = f.transports[0]
        transport.onCommand = { command in
            #expect(!model.canEditDraftSelection)
            let status: RemoteCommandResult.Status = command.actionID == merge.id ? .inTrain : .completed
            await transport.onMessage?(.init(type: .result, result: .init(id: command.id, status: status)))
        }

        await model.perform(card: card, action: merge)
        await f.reply(board: board)
        #expect(model.canEditDraftSelection)
        let argument = try #require(card.draftPublication?.argument(selecting: [token]))
        await model.perform(card: card, action: publish, argument: argument)
        #expect(transport.sent.compactMap(\.command).map(\.actionID) == [merge.id])
        #expect(model.state.result?.status == .inTrain && f.pendingRecovery != nil)
        #expect(!model.state.canAct(now: f.date))

        model.state.acknowledgeResult()
        #expect(model.state.canAct(now: f.date) && f.pendingRecovery == nil)
        #expect(transport.sent.compactMap(\.command).count == 1)

        await model.perform(card: card, action: publish, argument: argument)
        let commands = transport.sent.compactMap(\.command)
        #expect(commands.map(\.actionID) == [merge.id, publish.id])
        #expect(commands.last?.argument == argument)
    }

    @Test(arguments: [RemoteCommandResult.Status.changed, .uncertain, .queued])
    func refreshesGitLabAfterAnUnresolvedMergeWithoutRepeatingTheCommand(_ status: RemoteCommandResult.Status) async throws {
        let f = try PhoneFixture(), model = f.model
        var board = f.board
        board.lanes[0].cards[0].id = "mr:1:2"
        board.lanes[0].cards[0].actions = [.init(id: "enqueueMerge", kind: .enqueueMerge, token: "checked")]
        model.connect(); await model.refresh(); await f.reply(board: board)
        let transport = f.transports[0], card = board.cards[0]
        transport.onCommand = { command in
            await transport.onMessage?(.init(type: .result, result: .init(id: command.id, status: status)))
        }

        await model.perform(card: card, action: card.actions[0])

        #expect(transport.sent.compactMap(\.command).count == 1)
        #expect(transport.sent.last?.type == .hello && transport.sent.last?.refresh == (status != .queued))
        #expect(model.state.result?.status == status)
    }

    @Test(arguments: [false, true])
    func tappingANewReviewAcknowledgesBeforeItCanOpenDetails(_ partial: Bool) async throws {
        let f = try PhoneFixture(), model = f.model
        let seen = RemoteAction(id: RemoteAction.reviewSeenID, kind: .markDone, token: String(repeating: "a", count: 64))
        var card = f.board.cards[0]
        card.id = "mr:1:2"
        card.boardTraits = .init(needsAttention: false, isNew: true, isInactive: false)
        card.actions = [seen]
        var board = f.board
        board.lanes = [.init(id: .reviewed, cards: [card])]
        board.partial = partial
        model.connect(); await model.refresh(); await f.reply(board: board)
        let transport = f.transports[0]
        transport.onCommand = { command in
            await transport.onMessage?(.init(type: .result, result: .init(id: command.id, status: .completed)))
        }

        var detailsOpened = 0
        await model.activateCard(card) { detailsOpened += 1 }
        await model.activateCard(card) { detailsOpened += 1 }
        #expect(detailsOpened == 0)
        #expect(transport.sent.compactMap(\.command).map(\.actionID) == (partial ? [] : [seen.id]))

        card.boardTraits?.isNew = false
        card.actions = []
        board.lanes[0].cards = [card]
        await model.refresh(); await f.reply(board: board)
        await model.activateCard(card) { detailsOpened += 1 }
        #expect(detailsOpened == 1)
    }

    @Test(arguments: [false, true])
    func openingANewReviewRequestsSeenOnlyForATappedCTAOnAWritableSnapshot(_ partial: Bool) async throws {
        let f = try PhoneFixture(), model = f.model
        let seen = RemoteAction(id: RemoteAction.reviewSeenID, kind: .markDone, token: String(repeating: "a", count: 64))
        var card = f.board.cards[0]
        card.id = "mr:1:2"
        card.boardTraits = .init(needsAttention: false, isNew: true, isInactive: false)
        card.actions = [seen]
        var board = f.board
        board.lanes = [.init(id: .reviewed, cards: [card])]
        board.partial = partial
        model.connect()
        await model.refresh()
        await f.reply(board: board, capabilities: [RemoteMessage.detailsCapability, RemoteMessage.detailContextCapability,
            RemoteMessage.cachedDetailsCapability, RemoteMessage.reviewBoardCapability])
        let transport = f.transports[0]
        #expect(transport.sent.first?.capabilities?.contains(RemoteMessage.reviewBoardCapability) == true)
        let overview = RemoteCardSelection(card: card)
        await model.requestDetails(card: card, acknowledgingReview: overview.reviewSeenAction)
        #expect(try #require(transport.sent.last?.detailRequest).reviewSeenToken == nil)
        model.cancelDetails()
        let action = RemoteCardSelection(card: card, cta: .init(title: "Review", destination: .actions))
        await model.requestDetails(card: card, acknowledgingReview: action.reviewSeenAction)
        let request = try #require(transport.sent.last?.detailRequest)
        #expect(request.reviewSeenToken == (partial ? nil : seen.token))
        #expect(request.cachedOnly == true)
        await model.requestDetails(card: card, force: true)
        #expect(transport.sent.last?.detailRequest?.reviewSeenToken == nil)
    }

    @Test func changedDetailsRetryAcknowledgesTheNewReviewUsingTheRefreshedCard() async throws {
        let f = try PhoneFixture(), model = f.model
        let capabilities = [RemoteMessage.detailsCapability, RemoteMessage.detailContextCapability,
            RemoteMessage.cachedDetailsCapability, RemoteMessage.reviewBoardCapability]
        var board = f.board
        var card = board.cards[0]
        card.id = "mr:1:2"
        card.boardTraits = .init(needsAttention: false, isNew: true, isInactive: false)
        let first = RemoteAction(id: RemoteAction.reviewSeenID, kind: .markDone, token: String(repeating: "a", count: 64))
        card.actions = [first]
        board.lanes = [.init(id: .reviewed, cards: [card])]
        model.connect()
        await model.refresh()
        await f.reply(board: board, capabilities: capabilities)
        await model.requestDetails(card: card, acknowledgingReview: first)
        let transport = f.transports[0]
        let request = try #require(transport.sent.last?.detailRequest)
        #expect(request.reviewSeenToken == first.token)

        await transport.onMessage?(.init(type: .details, detailResponse: .init(request: request, status: .changed)))
        let current = RemoteAction(id: RemoteAction.reviewSeenID, kind: .markDone, token: String(repeating: "b", count: 64))
        card.actions = [current]
        card.contextRevision = "advanced"
        board.lanes[0].cards = [card]
        await f.reply(board: board, capabilities: capabilities)
        let retry = try #require(transport.sent.last?.detailRequest)
        #expect(retry.id != request.id)
        #expect(retry.reviewSeenToken == current.token)

        await transport.onMessage?(.init(type: .details,
            detailResponse: .init(request: retry, status: .current, details: .init(checkedAt: .now))))
        await model.requestDetails(card: card, force: true)
        #expect(transport.sent.last?.detailRequest?.reviewSeenToken == nil)
    }

    @Test(arguments: [true, false])
    func droppingACardUsesOneChallengeAndOnlyAcceptsTheCurrentMacOrder(_ moveAccepted: Bool) async throws {
        let f = try PhoneFixture(), model = f.model
        let capability = RemoteMessage.boardOrderCapability
        var board = f.board
        let group = try #require(RemoteBoardOrderGroup(lane: .own, automationEnabled: true, pinned: false, cardIDs: ["one", "two"]))
        var first = RemoteCard(id: "one", title: "One", project: "example", url: nil)
        var second = RemoteCard(id: "two", title: "Two", project: "example", url: nil)
        first.orderGroup = group
        second.orderGroup = group
        board.lanes = [.init(id: .own, cards: [first, second])]
        model.connect()
        await model.refresh()
        await f.reply(board: board, capabilities: [capability])
        let transport = f.transports[0]
        #expect(transport.sent.first?.capabilities?.contains(capability) == true)
        await model.refresh()
        let oldChallenge = try #require(transport.sent.last?.challenge)
        let source = try #require(board.orderSource(for: second))
        let move = RemoteBoardOrderMove(source: source, destinationID: first.id)
        await model.moveBoardCard(move)
        let request = try #require(transport.sent.last)
        #expect(request.type == .boardOrderRequest && request.boardOrderMove == move)
        #expect(request.challenge != oldChallenge)
        await model.moveBoardCard(move)
        #expect(transport.sent.filter { $0.type == .boardOrderRequest }.count == 1)
        await transport.onMessage?(.init(type: .snapshot, challenge: oldChallenge, board: board, boardOrderApplied: false))
        #expect(!model.boardOrderMoveRejected)
        let revised = try #require(RemoteBoardOrderGroup(lane: .own, automationEnabled: true, pinned: false, cardIDs: ["two", "one"]))
        first.orderGroup = revised
        second.orderGroup = revised
        board.lanes[0].cards = [second, first]
        await transport.onMessage?(.init(type: .snapshot, challenge: request.challenge, board: board, boardOrderApplied: moveAccepted))
        #expect(model.state.board?.cards.map(\.id) == ["two", "one"])
        #expect(model.boardOrderMoveRejected == !moveAccepted)
        await model.moveBoardCard(move)
        #expect(transport.sent.filter { $0.type == .boardOrderRequest }.count == 1)
        #expect(model.boardOrderMoveRejected)
    }

    @Test func detailCommentAvatarsArriveThroughTheCurrentRelayRequest() async throws {
        let f = try PhoneFixture(), model = f.model
        let url = try #require(URL(string: "https://gitlab.example.org/commenter"))
        var board = f.board
        board.lanes[0].cards[0].id = "mr:1:2"
        model.connect()
        await model.refresh()
        await f.reply(board: board, capabilities: [RemoteMessage.detailsCapability])
        let transport = f.transports[0]
        await model.requestDetails(card: board.cards[0])
        let request = try #require(transport.sent.last?.detailRequest)
        let details = RemoteMRDetails(checkedAt: f.date, threads: [
            .init(id: "thread", state: .open, notes: [.init(id: "1", body: "Comment", avatarURL: url)])
        ])
        await transport.onMessage?(.init(type: .details, detailResponse: .init(request: request, status: .current, details: details)))
        let jpeg = Data([1, 2, 3])
        let message = RemoteMessage(type: .avatarThumbnails, challenge: request.id, avatarThumbnails: [.init(url: url, jpeg: jpeg)])
        await transport.onMessage?(message)
        #expect(model.avatarThumbnails[url] == jpeg)
        model.cancelDetails()
        await transport.onMessage?(message)
        #expect(model.avatarThumbnails[url] == nil)
    }

    @Test func phoneAdvertisesBoardAvatarThumbnails() async throws {
        let fixture = try PhoneFixture()
        fixture.model.connect()
        await fixture.model.refresh()
        #expect(fixture.transports[0].sent.first?.capabilities?.contains(RemoteMessage.boardAvatarsCapability) == true)
    }

    @Test func duplicateAvatarBatchesAndUnchangedSnapshotsDoNotInvalidateViews() async throws {
        let f = try PhoneFixture(), model = f.model
        let url = try #require(URL(string: "https://gitlab.example.org/author"))
        var board = f.board
        board.lanes[0].cards[0].presentation = .init(repository: "example", authorAvatarURL: url)
        model.connect()
        await model.refresh()
        let transport = f.transports[0]
        let challenge = try #require(transport.sent.last?.challenge)
        await f.reply(board: board)
        let original = RemoteAvatarThumbnail(url: url, jpeg: Data([1, 2]))
        let message = RemoteMessage(type: .avatarThumbnails, challenge: challenge, avatarThumbnails: [original])
        await transport.onMessage?(message)
        #expect(model.avatarThumbnails == [url: original.jpeg])

        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = model.avatarThumbnails } onChange: {
            changed.withLock { $0 = true }
        }
        await transport.onMessage?(message)
        #expect(!changed.withLock { $0 })
        let updated = RemoteAvatarThumbnail(url: url, jpeg: Data([3, 4]))
        await transport.onMessage?(.init(type: .avatarThumbnails, challenge: challenge, avatarThumbnails: [updated, original]))
        #expect(!changed.withLock { $0 })
        await model.refresh()
        let next = try #require(transport.sent.last?.challenge)
        await f.reply(board: board)
        #expect(!changed.withLock { $0 })

        await transport.onMessage?(.init(type: .avatarThumbnails, challenge: next, avatarThumbnails: [original, updated]))
        #expect(changed.withLock { $0 })
        #expect(model.avatarThumbnails == [url: updated.jpeg])
        board.lanes[0].cards[0].presentation = nil
        await model.refresh()
        await f.reply(board: board)
        #expect(model.avatarThumbnails.isEmpty)
    }

    @Test func cachedBoardAvatarListFollowsTheLatestBoardOrderAndStopsAt64() async throws {
        let f = try PhoneFixture(), model = f.model
        let urls = try (1...68).map { try #require(URL(string: "https://gitlab.example.org/avatar/\($0)")) }
        var board = f.board
        board.lanes[0].cards = urls.enumerated().map { index, url in
            RemoteCard(id: "mr:1:\(index)", title: "Test", project: "example/app", url: nil,
                presentation: .init(repository: "app", authorAvatarURL: url))
        }
        model.connect()
        await model.refresh()
        let transport = f.transports[0]
        let first = try #require(transport.sent.last?.challenge)
        await f.reply(board: board)
        for start in stride(from: 0, to: urls.count, by: RemoteAvatarThumbnail.batchSize) {
            let batch = urls.dropFirst(start).prefix(RemoteAvatarThumbnail.batchSize)
                .map { RemoteAvatarThumbnail(url: $0, jpeg: Data([1])) }
            await transport.onMessage?(.init(type: .avatarThumbnails, challenge: first, avatarThumbnails: batch))
        }
        #expect(model.avatarThumbnails.count == urls.count)
        await model.refresh()
        #expect(transport.sent.last?.cachedAvatarURLs == Array(urls.prefix(64)))

        board.lanes[0].cards.reverse()
        await f.reply(board: board)
        await model.refresh()
        #expect(transport.sent.last?.cachedAvatarURLs == Array(urls.reversed().prefix(64)))
    }

    @Test func reviewerAvatarsAreAcceptedOnlyForTheMatchingSearchAndCandidate() async throws {
        let f = try PhoneFixture(), model = f.model
        let avatar = try #require(URL(string: "https://gitlab.example.org/reviewer.png"))
        let unrelated = try #require(URL(string: "https://gitlab.example.org/unrelated.png"))
        let (board, action, transport) = await f.connectWithReviewerEditing()
        let candidate = ReviewerCandidate(id: 7, name: "Alice", username: "alice", avatarURL: avatar)
        transport.onReviewerSearch = { [weak transport] request in
            await transport?.onMessage?(.init(type: .reviewerResults,
                reviewerResults: .init(id: request.id, candidates: [candidate])))
        }
        let results = try await model.searchReviewers(card: board.cards[0], action: action, query: "")
        #expect(results == [candidate])
        #expect(model.supportsReviewerBatches)

        let request = try #require(transport.sent.last?.reviewerSearch)
        let jpeg = Data([1, 2, 3])
        let images: [RemoteAvatarThumbnail] = [.init(url: avatar, jpeg: jpeg), .init(url: unrelated, jpeg: jpeg)]
        await transport.onMessage?(.init(type: .avatarThumbnails, challenge: UUID(), avatarThumbnails: images))
        #expect(model.avatarThumbnails.isEmpty)
        await transport.onMessage?(.init(type: .avatarThumbnails, challenge: request.id, avatarThumbnails: images))
        #expect(model.avatarThumbnails == [avatar: jpeg])
        model.disconnect()
        #expect(model.avatarThumbnails.isEmpty)
    }

    @Test func reviewerSearchRejectsAReplyWhenTheCardChangesBeforeDelivery() async throws {
        let f = try PhoneFixture(), model = f.model
        let (board, action, transport) = await f.connectWithReviewerEditing()
        transport.onReviewerSearch = { [weak transport] request in
            let candidate = ReviewerCandidate(id: 7, name: "Alice", username: "alice")
            await transport?.onMessage?(.init(type: .reviewerResults,
                reviewerResults: .init(id: request.id, candidates: [candidate])))
            // The refreshed card no longer allows reviewer changes by the time the editor resumes.
            var changed = board
            changed.lanes[0].cards[0].actions = []
            await model.refresh()
            await f.reply(board: changed)
        }
        defer { transport.onReviewerSearch = nil }
        do {
            _ = try await model.searchReviewers(card: board.cards[0], action: action, query: "alice")
            Issue.record("The editor received results for an obsolete action")
        } catch RemoteProtocolError.invalid {}
        #expect(transport.sent.contains { $0.reviewerSearch != nil })
    }

    @Test func peopleSheetTracksReadOnlyCardsWithoutGainingEditingPermission() throws {
        let f = try PhoneFixture()
        var board = f.board
        let target = try #require(RemoteApprovalTarget(card: board.lanes[0].cards[0], board: board))
        board.lanes[0].cards[0].approvals = .init(completed: 1, required: 2)
        board.lanes[0].cards[0].actions = [.init(id: "editReviewers", kind: .editReviewers, token: "new")]
        #expect(target.current(in: board)?.approvals?.completed == 1)
        #expect(target.reviewerAction == nil)
    }

    @Test func reviewerEditorFollowsItsRequestAcrossReorderingButNeverRetargetsEdits() async throws {
        let f = try PhoneFixture()
        var (board, _, _) = await f.connectWithReviewerEditing()
        let original = board.lanes[0].cards[0]
        let target = try #require(RemoteApprovalTarget(card: original, board: board))
        var other = original
        other.id = "mr:1:900"
        board.lanes[0].cards.insert(other, at: 0)
        board.lanes[0].cards[1].approvals = .init(completed: 2, required: 2)
        #expect(target.current(in: board) == board.lanes[0].cards[1])

        var changed = board
        changed.account += "-other"
        #expect(target.current(in: changed) == nil)
        changed = board
        changed.hostSession = UUID()
        #expect(target.current(in: changed) == nil)
        changed = board
        changed.partial = true
        #expect(target.current(in: changed) == nil)
        changed = board
        changed.lanes[0].cards[1].head = "replacement"
        #expect(target.current(in: changed) == nil)
        changed = board
        changed.lanes[0].cards[1].actions = [.init(id: "editReviewers", kind: .editReviewers, token: "changed")]
        #expect(target.current(in: changed) == nil)
        board.lanes[0].cards.removeLast()
        #expect(target.current(in: board) == nil)
        #expect(target.current(in: nil) == nil)
    }

    @Test func reviewerSearchAcceptsOnlyTheFirstResponseForTheLatestQuery() async throws {
        let f = try PhoneFixture(), model = f.model
        let (board, action, transport) = await f.connectWithReviewerEditing()
        let card = board.cards[0]
        let first = Task { try? await model.searchReviewers(card: card, action: action, query: "a") }
        defer { first.cancel() }
        let previous = try await transport.waitForReviewerSearch()
        let candidate = ReviewerCandidate(id: 7, name: "Alice", username: "alice")
        transport.onReviewerSearch = { [weak transport] request in
            await transport?.onMessage?(.init(type: .reviewerResults,
                reviewerResults: .init(id: previous.id, candidates: [])))
            await transport?.onMessage?(.init(type: .reviewerResults,
                reviewerResults: .init(id: request.id, candidates: [candidate])))
            await transport?.onMessage?(.init(type: .reviewerResults,
                reviewerResults: .init(id: request.id, candidates: [])))
        }
        let current = try await model.searchReviewers(card: card, action: action, query: "alice")
        #expect(current == [candidate])
        #expect(await first.value == nil)
    }

    @Test func cancellingAReviewerSearchLeavesTheNextQueryUsable() async throws {
        let f = try PhoneFixture(), model = f.model
        let (board, action, transport) = await f.connectWithReviewerEditing()
        let card = board.cards[0]
        let search = Task { try await model.searchReviewers(card: card, action: action, query: "a") }
        defer { search.cancel() }
        let cancelled = try await transport.waitForReviewerSearch()
        search.cancel()
        do {
            _ = try await search.value
            Issue.record("A cancelled reviewer search returned candidates")
        } catch is CancellationError {}
        let candidate = ReviewerCandidate(id: 8, name: "Bob", username: "bob")
        transport.onReviewerSearch = { [weak transport] request in
            Task { @MainActor in
                await transport?.onMessage?(.init(type: .reviewerResults,
                    reviewerResults: .init(id: cancelled.id, candidates: [])))
                await transport?.onMessage?(.init(type: .reviewerResults,
                    reviewerResults: .init(id: request.id, candidates: [candidate])))
            }
        }
        let next = try await model.searchReviewers(card: card, action: action, query: "bob")
        #expect(next == [candidate])
    }

    @Test func phoneKeepsOnlyBoundedThumbnailsForTheAcceptedBoard() async throws {
        let f = try PhoneFixture(), model = f.model
        let author = try #require(URL(string: "https://gitlab.example.org/author"))
        let approver = try #require(URL(string: "https://gitlab.example.org/approver"))
        let unrelated = try #require(URL(string: "https://gitlab.example.org/unrelated"))
        let jpeg = Data([1, 2, 3])
        var board = f.board
        board.lanes[0].cards[0].presentation = .init(repository: "example", authorAvatarURL: author,
            approvalPeople: [.init(id: 1, name: "Approver", username: "approver", status: .approved, avatarURL: approver)])
        model.connect()
        await model.refresh()
        let transport = f.transports[0]
        let challenge = try #require(transport.sent.last?.challenge)
        let images: [RemoteAvatarThumbnail] = [
            .init(url: author, jpeg: jpeg), .init(url: unrelated, jpeg: jpeg),
            .init(url: approver, jpeg: Data(repeating: 0, count: RemoteAvatarThumbnail.maximumBytes + 1))
        ]
        await transport.onMessage?(.init(type: .avatarThumbnails, challenge: challenge, avatarThumbnails: images))
        #expect(model.avatarThumbnails.isEmpty)
        await f.reply(board: board)
        await transport.onMessage?(.init(type: .avatarThumbnails, challenge: UUID(), avatarThumbnails: images))
        #expect(model.avatarThumbnails.isEmpty)
        await transport.onMessage?(.init(type: .avatarThumbnails, challenge: challenge, avatarThumbnails: images))
        #expect(model.avatarThumbnails == [author: jpeg])
        await model.refresh()
        #expect(transport.sent.last?.cachedAvatarURLs == [author])
        board.account = "another-account"
        await f.reply(board: board)
        await transport.onMessage?(.init(type: .avatarThumbnails, challenge: challenge, avatarThumbnails: images))
        #expect(model.avatarThumbnails.isEmpty)
    }

    @Test(arguments: [RemoteCommandResult.Status.completed, .changed, .uncertain])
    func inboxSeenClosesOnlySuccessfulResultsAndRequestsTheUpdatedBoard(_ status: RemoteCommandResult.Status) async throws {
        let f = try PhoneFixture(), model = f.model
        var board = f.board
        board.lanes[0].cards[0].id = "completion:update"
        board.lanes[0].cards[0].actions = [.init(id: "seen", kind: .markDone, token: "checked")]
        model.connect(); await model.refresh(); await f.reply(board: board)
        let transport = f.transports[0], card = board.cards[0]
        transport.onCommand = { command in
            await transport.onMessage?(.init(type: .result, result: .init(id: command.id, status: status)))
        }
        await model.perform(card: card, action: card.actions[0])
        #expect(model.state.result?.status == (status == .completed ? nil : status))
        #expect(transport.sent.last?.type == .hello && transport.sent.last?.refresh == false)
    }

    @Test(arguments: [false, true])
    func pendingActionKeepsItsCardControlsOnlyInTheOriginalSession(_ sessionChanged: Bool) async throws {
        let f = try PhoneFixture(), model = f.model, board = f.board
        model.connect(); await model.refresh(); await f.reply(board: board)
        let transport = f.transports[0], card = board.cards[0], action = card.actions[0]
        await model.refresh()
        let challenge = try #require(transport.sent.last?.challenge)
        transport.onCommand = { command in
            #expect(model.state.pending?.actionID == action.id)
            #expect(model.pendingActionCard == card)
            var updated = board
            updated.lanes[0].cards[0].actions = []
            if sessionChanged { updated.hostSession = UUID() }
            await transport.onMessage?(.init(type: .snapshot, challenge: challenge, board: updated))
            #expect(model.state.board?.cards.first?.actions.isEmpty == true)
            #expect(model.pendingActionCard == (sessionChanged ? nil : card))
            await transport.onMessage?(.init(type: .result, result: .init(id: command.id, status: .completed)))
        }
        await model.perform(card: card, action: action)
        #expect(model.pendingActionCard == nil)
    }

    @Test(arguments: [false, true], [false, true])
    func actionsReloadOpenDetailsEvenWhenTheBoardContextDoesNotChange(_ closeBeforeResult: Bool, _ canEditComments: Bool) async throws {
        let f = try PhoneFixture(), model = f.model
        var board = f.board; board.lanes[0].cards[0].id = "mr:1:2"
        if canEditComments {
            board.lanes[0].cards[0].actions.append(.init(id: "commentOrigin", kind: .setCommentOrigin, token: "origin-token"))
        }
        let capabilities = [RemoteMessage.detailsCapability, RemoteMessage.detailContextCapability, RemoteMessage.cachedDetailsCapability]
        model.connect(); await model.refresh(); await f.reply(board: board, capabilities: capabilities)
        let transport = f.transports[0], card = board.cards[0]
        await model.requestDetails(card: card)
        let original = try #require(transport.sent.last?.detailRequest)
        #expect((original.cachedOnly != true) == canEditComments)
        await transport.onMessage?(.init(type: .details, detailResponse: .init(request: original,
            status: .current, details: .init(checkedAt: f.date))))
        if closeBeforeResult { model.cancelDetails() }
        transport.onCommand = { command in
            await transport.onMessage?(.init(type: .result, result: .init(id: command.id, status: .completed)))
        }
        await model.perform(card: card, action: card.actions[0])
        await f.reply(board: board, capabilities: capabilities)
        #expect(transport.sent.filter { $0.type == .detailRequest }.count == (closeBeforeResult ? 1 : 2))
        if !closeBeforeResult {
            let reloaded = try #require(transport.sent.last?.detailRequest)
            #expect(reloaded.id != original.id)
            #expect((reloaded.cachedOnly != true) == canEditComments)
        }
    }

    @Test(arguments: [false, true])
    func openingDetailsLoadsCurrentDiscussionsWhenCommentControlsAreAvailable(_ canEditComments: Bool) async throws {
        let f = try PhoneFixture(), model = f.model
        var board = f.board
        board.lanes[0].cards[0].id = "mr:1:2"
        if canEditComments {
            board.lanes[0].cards[0].actions = [.init(id: "commentOrigin", kind: .setCommentOrigin, token: "origin-token")]
        }
        let card = board.cards[0]
        model.connect()
        await model.refresh()
        await f.reply(board: board, capabilities: [RemoteMessage.detailsCapability, RemoteMessage.cachedDetailsCapability])
        let transport = f.transports[0]

        await model.requestDetails(card: card)
        let request = try #require(transport.sent.last?.detailRequest)
        let note = RemoteDetailNote(id: "1", body: "Review comment", authorID: 7)
        let details = RemoteMRDetails(checkedAt: f.date, threads: [.init(id: "thread", state: .open, notes: [note])])
        await transport.onMessage?(.init(type: .details, detailResponse: .init(request: request, status: .current, details: details)))

        #expect((request.cachedOnly != true) == canEditComments)
        #expect(model.detailState.displayedDetails(for: card, board: board)?.threads == details.threads)
        #expect(model.detailState.details(for: card, board: board)?.threads == (canEditComments ? details.threads : nil))
    }

    @Test func commentChoicesStayAvailableWhenTheFullDetailsReadFails() async throws {
        let f = try PhoneFixture(), model = f.model
        let action = RemoteAction(id: "commentOrigin", kind: .setCommentOrigin, token: "origin-token")
        var board = f.board
        board.lanes[0].cards[0].id = "mr:1:2"
        board.lanes[0].cards[0].actions = [action]
        let card = board.cards[0]
        model.connect()
        await model.refresh()
        await f.reply(board: board, capabilities: [RemoteMessage.detailsCapability, RemoteMessage.detailPreviewCapability])
        let transport = f.transports[0]
        await model.requestDetails(card: card)
        let read = try #require(transport.sent.last?.detailRequest)
        let note = RemoteDetailNote(id: "7", body: "Review comment", origin: .uncertain, authorID: 12)
        var thread = RemoteDetailThread(id: "discussion/thread", state: .open, notes: [note])
        thread.publicationPreference = .default
        let details = RemoteMRDetails(checkedAt: f.date, threads: [thread])
        await transport.onMessage?(.init(type: .details,
            detailResponse: .init(request: read, status: .current, details: details, isPreview: true)))
        await transport.onMessage?(.init(type: .details, detailResponse: .init(request: read, status: .unavailable)))

        #expect(model.commentOriginAction(for: card, now: f.date) == action)
        #expect(model.commentOriginAction(for: card, now: f.date.addingTimeInterval(45)) == nil)
        let selection = try #require(RemoteCommentOriginRequest.set(.ai, notes: [note], in: thread.id))
        transport.onCommand = { command in
            await transport.onMessage?(.init(type: .result, result: .init(id: command.id, status: .completed)))
        }
        await model.setCommentOrigin(selection, card: card)
        let sent = try #require(transport.sent.compactMap(\.command).last)
        #expect(RemoteCommentOriginRequest(argument: sent.argument) == selection)
        #expect(model.state.result == nil && f.pendingRecovery == nil)

        await f.reply(board: board, capabilities: [RemoteMessage.detailsCapability, RemoteMessage.detailPreviewCapability])
        let nextSelection = try #require(RemoteCommentOriginRequest.set(.human, notes: [note], in: thread.id))
        await model.setCommentOrigin(nextSelection, card: card)
        #expect(transport.sent.compactMap(\.command).compactMap { RemoteCommentOriginRequest(argument: $0.argument) }
            == [selection, nextSelection])
    }

    @Test(arguments: [false, true])
    func openDiscussionAcceptsChoicesDuringBoardRefreshWithoutSendingThemEarly(_ changesHead: Bool) async throws {
        let f = try PhoneFixture(), model = f.model
        let capabilities = [RemoteMessage.detailsCapability]
        var board = f.board
        board.lanes[0].cards[0].id = "mr:1:2"
        board.lanes[0].cards[0].actions = [.init(id: RemoteAction.commentOriginID, kind: .setCommentOrigin, token: "origin-token")]
        let card = board.cards[0]
        model.connect(); await model.refresh(); await f.reply(board: board, capabilities: capabilities)
        let transport = f.transports[0]
        await model.requestDetails(card: card)
        let read = try #require(transport.sent.last?.detailRequest)
        let note = RemoteDetailNote(id: "7", body: "Review comment", origin: .human, authorID: 12)
        let thread = RemoteDetailThread(id: "discussion/thread", state: .open, notes: [note])
        let details = RemoteMRDetails(checkedAt: f.date, threads: [thread])
        await transport.onMessage?(.init(type: .details, detailResponse: .init(request: read, status: .current, details: details)))

        await transport.onMessage?(.init(type: .hostReady))
        #expect(model.canChooseCommentOrigin(for: card, now: f.date))
        var refreshing = board
        refreshing.partial = true
        refreshing.refreshing = true
        refreshing.lanes[0].cards[0].actions = []
        await f.reply(board: refreshing, capabilities: capabilities)
        let readOnly = refreshing.cards[0]
        #expect(!model.state.canAct(now: f.date))
        #expect(model.canChooseCommentOrigin(for: readOnly, now: f.date))
        let choice = try #require(RemoteCommentOriginRequest.set(.ai, notes: [note], in: thread.id))
        await model.setCommentOrigin(choice, card: readOnly)
        #expect(model.displayedDetails(for: readOnly)?.threads?.first?.notes.first?.displayOrigin == .ai)
        #expect(transport.sent.compactMap(\.command).isEmpty)

        await transport.onMessage?(.init(type: .hostReady))
        if changesHead { board.lanes[0].cards[0].head = "new-head" }
        await f.reply(board: board, capabilities: capabilities)
        let deadline = ContinuousClock.now + .seconds(2)
        while transport.sent.compactMap(\.command).isEmpty && model.commentOriginFailure(for: board.cards[0]) == nil,
              ContinuousClock.now < deadline {
            await Task.yield()
        }
        if changesHead {
            #expect(transport.sent.compactMap(\.command).isEmpty)
            #expect(model.commentOriginFailure(for: board.cards[0]) == .changed)
        } else {
            let command = try #require(transport.sent.compactMap(\.command).first)
            #expect(RemoteCommentOriginRequest(argument: command.argument) == choice)
            await transport.onMessage?(.init(type: .accepted, result: .init(id: command.id, status: .running)))
            await transport.onMessage?(.init(type: .result, result: .init(id: command.id, status: .completed)))
        }
    }

    @Test(arguments: [false, true], [RemoteCommandResult.Status.completed, .failed])
    func classificationChoicesEnteredDuringASaveAreSentWithoutWaitingForTheBoard(
        _ sameNote: Bool, _ firstOutcome: RemoteCommandResult.Status
    ) async throws {
        let f = try PhoneFixture(), model = f.model
        var board = f.board
        board.lanes[0].cards[0].id = "mr:1:2"
        board.lanes[0].cards[0].actions = [.init(id: RemoteAction.commentOriginID, kind: .setCommentOrigin, token: "origin-token")]
        let card = board.cards[0]
        model.connect(); await model.refresh(); await f.reply(board: board, capabilities: [RemoteMessage.detailsCapability])
        let transport = f.transports[0]
        await model.requestDetails(card: card)
        let read = try #require(transport.sent.last?.detailRequest)
        let firstNote = RemoteDetailNote(id: "7", body: "First comment", origin: .human, authorID: 12)
        let secondNote = RemoteDetailNote(id: "8", body: "Second comment", origin: .ai, authorID: 13)
        let thread = RemoteDetailThread(id: "discussion/thread", state: .open, notes: [firstNote, secondNote])
        let details = RemoteMRDetails(checkedAt: f.date, threads: [thread])
        await transport.onMessage?(.init(type: .details, detailResponse: .init(request: read, status: .current, details: details)))
        let first = try #require(RemoteCommentOriginRequest.set(.ai, notes: [firstNote], in: thread.id))
        let second = try #require(RemoteCommentOriginRequest.set(.uncertain, notes: [sameNote ? firstNote : secondNote], in: thread.id))
        let apply = Task { await model.setCommentOrigin(first, card: card) }
        let deadline = ContinuousClock.now + .seconds(2)
        while transport.sent.compactMap(\.command).isEmpty, ContinuousClock.now < deadline { await Task.yield() }
        let sentFirst = try #require(transport.sent.compactMap(\.command).first)
        #expect(model.displayedDetails(for: card)?.threads?.first?.notes.first?.displayOrigin == .ai)
        await transport.onMessage?(.init(type: .accepted, result: .init(id: sentFirst.id, status: .running)))
        #expect(model.canChooseCommentOrigin(for: card, now: f.date))
        await model.setCommentOrigin(second, card: card)
        let changedNote = sameNote ? firstNote.id : secondNote.id
        #expect(model.displayedDetails(for: card)?.threads?.first?.notes.first(where: { $0.id == changedNote })?.displayOrigin == .uncertain)
        await transport.onMessage?(.init(type: .result, result: .init(id: sentFirst.id, status: firstOutcome)))

        let secondDeadline = ContinuousClock.now + .seconds(2)
        while transport.sent.compactMap(\.command).count == 1, ContinuousClock.now < secondDeadline { await Task.yield() }
        let commands = transport.sent.compactMap(\.command)
        if let last = commands.last, last.id != sentFirst.id {
            await transport.onMessage?(.init(type: .accepted, result: .init(id: last.id, status: .running)))
            await transport.onMessage?(.init(type: .result, result: .init(id: last.id, status: .completed)))
        }
        await apply.value
        #expect(commands.compactMap { RemoteCommentOriginRequest(argument: $0.argument) } == [first, second])
        #expect(transport.sent.filter { $0.type == .hello }.count == 1)
        #expect(model.state.result == nil)
        #expect(model.commentOriginFailure(for: card) == (firstOutcome == .failed ? .failed : nil))
        #expect(model.canChooseCommentOrigin(for: card, now: f.date))
        let displayedNotes = model.displayedDetails(for: card)?.threads?.first?.notes
        #expect(displayedNotes?.first(where: { $0.id == changedNote })?.displayOrigin == .uncertain)
        if !sameNote {
            #expect(displayedNotes?.first?.displayOrigin == (firstOutcome == .failed ? .human : .ai))
        }
    }

    @Test(arguments: [false, true], [RemoteCommandResult.Status.completed, .failed, .changed, .uncertain])
    func acceptedCommentChoicesUpdateImmediatelyAndReconcileWithTheResult(_ threadChoice: Bool,
                                                                            _ status: RemoteCommandResult.Status) async throws {
        let f = try PhoneFixture(), model = f.model
        var board = f.board
        board.lanes[0].cards[0].id = "mr:1:2"
        board.lanes[0].cards[0].actions = [.init(id: RemoteAction.commentOriginID, kind: .setCommentOrigin, token: "origin-token")]
        let card = board.cards[0]
        let capabilities = [RemoteMessage.detailsCapability, RemoteMessage.detailPreviewCapability]
        model.connect(); await model.refresh(); await f.reply(board: board, capabilities: capabilities)
        let transport = f.transports[0]
        await model.requestDetails(card: card)
        let read = try #require(transport.sent.last?.detailRequest)
        let note = RemoteDetailNote(id: "7", body: "Review comment", origin: .human, authorID: 12)
        var thread = RemoteDetailThread(id: "discussion/thread", state: .open, notes: [note])
        thread.publicationPreference = .default
        let details = RemoteMRDetails(checkedAt: f.date, threads: [thread])
        await transport.onMessage?(.init(type: .details, detailResponse: .init(request: read, status: .current, details: details)))
        let choice = threadChoice ? RemoteCommentOriginRequest(operation: .setThreadPublication,
            threadPublication: .init(discussionID: "thread", expected: .default, preference: .on))
            : try #require(RemoteCommentOriginRequest.set(.ai, notes: [note], in: thread.id))
        func expectDisplayedChoice(_ updated: Bool) {
            let displayed = model.detailState.displayedDetails(for: card, board: board)?.threads?.first
            #expect(displayed?.publicationPreference == (updated && threadChoice ? .on : .default))
            #expect(displayed?.notes.first?.displayOrigin == (updated && !threadChoice ? .ai : .human))
            #expect(displayed?.notes.first?.automaticOrigin == .human)
        }
        transport.onCommand = { command in
            expectDisplayedChoice(false)
            await transport.onMessage?(.init(type: .accepted, result: .init(id: command.id, status: .running)))
            expectDisplayedChoice(true)
            #expect(model.detailState.details(for: card, board: board)?.threads == details.threads)
            #expect(model.commentOriginAction(for: card, now: f.date) == nil)
            await transport.onMessage?(.init(type: .result, result: .init(id: command.id, status: status)))
        }

        await model.setCommentOrigin(choice, card: card)

        expectDisplayedChoice(status == .completed)
        let errorIsInline = !threadChoice && (status == .failed || status == .changed)
        #expect(model.state.result?.status == (status == .completed || errorIsInline ? nil : status))
        #expect(model.commentOriginFailure(for: card) == (errorIsInline ? status : nil))
        if status == .completed {
            if threadChoice { await f.reply(board: board, capabilities: capabilities) }
            let refresh = try #require(transport.sent.last?.detailRequest)
            await transport.onMessage?(.init(type: .details,
                detailResponse: .init(request: refresh, status: .current, details: details, isPreview: true)))
            expectDisplayedChoice(true)
            await transport.onMessage?(.init(type: .details,
                detailResponse: .init(request: refresh, status: .current, details: details)))
            expectDisplayedChoice(false)
        }
    }

    @Test func decisionsRequireCapabilityAndRejectAnAccountChangeDuringAPagedRead() async throws {
        let f = try PhoneFixture(), model = f.model
        var board = f.agentContextBoard
        board.lanes[0].cards[0].businessDecisions = .init(revision: "current", state: .compare, pending: 1, total: 1)
        let card = board.cards[0]
        model.connect()
        await model.refresh()
        let transport = f.transports[0]
        #expect(transport.sent.last?.capabilities?.contains(RemoteMessage.businessDecisionsCapability) == true)
        await f.reply(board: board)
        #expect(model.decisionTarget(for: card) == nil)
        let capabilities = [RemoteMessage.businessDecisionsCapability]
        await model.refresh()
        await f.reply(board: board, capabilities: capabilities)
        let target = try #require(model.decisionTarget(for: card))
        let contents = Data(repeating: 1, count: RemoteBusinessDecisionPage.pageBytes + 1)
        defer { transport.onDecisionRequest = nil; transport.onCommand = nil }
        transport.onDecisionRequest = { [weak transport] challenge, request in
            await transport?.onMessage?(.init(type: .businessDecisionPage, challenge: UUID(),
                businessDecisionPage: .init(request: request, status: .failed)))
            await transport?.onMessage?(.init(type: .businessDecisionPage, challenge: challenge,
                businessDecisionPage: .init(request: request, contents: contents)))
        }
        #expect(await model.readBusinessDecisions(target).data == contents)
        let change = RemoteBusinessDecisionChange(recordID: UUID(), operation: .save(option: nil,
            detail: "Private choice", activityID: nil, restart: false))
        #expect(await model.applyBusinessDecision(change, to: target, revision: "old") == nil)
        #expect(transport.sent.allSatisfy { $0.command == nil })
        transport.onCommand = { [weak transport] command in
            #expect(command.isBusinessDecisionChange)
            #expect(RemoteBusinessDecisionChange(argument: command.argument) == change)
            #expect(f.pendingRecovery?.command == command.receiptIdentity)
            #expect(f.pendingRecovery?.command.argument?.hasPrefix("sha256:") == true)
            await transport?.onMessage?(.init(type: .result, result: .init(id: command.id, status: .completed)))
            #expect(model.foregroundActionResult == nil)
        }
        #expect(await model.applyBusinessDecision(change, to: target, revision: "current")?.status == .completed)
        #expect(model.state.result == nil)
        await f.reply(board: board, capabilities: capabilities)
        transport.onDecisionRequest = { [weak transport] challenge, request in
            if request.offset > 0 {
                var other = board
                other.account = "other"
                await model.refresh()
                await f.reply(board: other, capabilities: capabilities)
            }
            await transport?.onMessage?(.init(type: .businessDecisionPage, challenge: challenge,
                businessDecisionPage: .init(request: request, contents: contents)))
        }
        #expect(await model.readBusinessDecisions(target).data == nil)
        #expect(await model.applyBusinessDecision(change, to: target, revision: "current") == nil)
    }

    @Test func agentContextReadsRequireTheCurrentSessionAndMatchingChallenge() async throws {
        let f = try PhoneFixture(), model = f.model
        let board = f.agentContextBoard, card = board.cards[0]
        model.connect()
        await model.refresh()
        let transport = f.transports[0]
        let capabilities = [RemoteMessage.agentContextCapability]
        #expect(transport.sent.last?.capabilities?.contains(RemoteMessage.agentContextCapability) == true)
        await f.reply(board: board)
        #expect(model.agentContextTarget(for: card) == nil)
        await model.refresh()
        await f.reply(board: board, capabilities: capabilities)
        let target = try #require(model.agentContextTarget(for: card))
        let current = MRAgentContextSnapshot(text: "Use existing clients", revision: UUID(), activityID: "review")
        defer { transport.onAgentContextRequest = nil }
        transport.onAgentContextRequest = { [weak transport] challenge in
            await transport?.onMessage?(.init(type: .agentContextResponse, challenge: UUID(),
                agentContext: .init(text: "Wrong response", revision: nil, activityID: nil)))
            await transport?.onMessage?(.init(type: .agentContextResponse, challenge: challenge, agentContext: current))
        }
        #expect(await model.readAgentContext(target) == current)
        #expect(transport.sent.last?.agentContextTarget == target)
        transport.onAgentContextRequest = { [weak transport] challenge in
            var other = board
            other.hostSession = UUID()
            await model.refresh()
            await f.reply(board: other, capabilities: capabilities)
            await transport?.onMessage?(.init(type: .agentContextResponse, challenge: challenge, agentContext: current))
        }
        #expect(await model.readAgentContext(target) == nil)
        #expect(await model.applyAgentContext("Changed", to: target, expected: current, decision: .restart) == .changed)
        #expect(transport.sent.allSatisfy { $0.command == nil })
    }

    @Test(arguments: [RemoteCommandResult.Status.completed, .changed, .partial, .failed])
    func agentContextEditsKeepOnlyAReceiptAndReportRestartFailure(_ status: RemoteCommandResult.Status) async throws {
        let f = try PhoneFixture(), model = f.model
        let board = f.agentContextBoard, card = board.cards[0]
        model.connect()
        await model.refresh()
        await f.reply(board: board, capabilities: [RemoteMessage.agentContextCapability])
        let transport = f.transports[0]
        let target = try #require(model.agentContextTarget(for: card))
        let initial = MRAgentContextSnapshot(text: "Old context", revision: UUID(), activityID: "current-review")
        let text = "Check legacy clients"
        defer { transport.onCommand = nil }
        transport.onCommand = { [weak transport] command in
            #expect(command.isAgentContextChange)
            #expect(command.cardID == card.id)
            #expect(RemoteAgentContextChange(argument: command.argument) ==
                RemoteAgentContextChange(text: text, expected: initial, decision: .restart))
            #expect(f.pendingRecovery?.command == command.receiptIdentity)
            #expect(f.pendingRecovery?.command.argument?.hasPrefix("sha256:") == true)
            await transport?.onMessage?(.init(type: .result, result: .init(id: command.id, status: status)))
            #expect(model.agentContextRestartFailed == (status == .partial))
        }
        let outcome = await model.applyAgentContext(text, to: target, expected: initial, decision: .restart)
        let expected: MRAgentContextResult = switch status {
        case .completed: .saved
        case .partial: .restartFailed
        case .changed: .changed
        default: .failed
        }
        #expect(outcome == expected)
        #expect(f.pendingRecovery == nil)
        #expect(transport.sent.compactMap(\.command).count == 1)
        #expect(transport.sent.last?.type == .hello)
    }

    @Test(arguments: [RemoteCommandResult.Status.completed, .failed])
    func cardActionSheetReturnsAsSoonAsTheMacSendsItsResult(_ outcome: RemoteCommandResult.Status) async throws {
        let f = try PhoneFixture(), model = f.model
        var board = f.board
        board.lanes[0].cards[0].pinned = false
        board.lanes[0].cards[0].actions = [.init(id: RemoteCardChange.actionID, kind: .editCard, token: "card-token")]
        let card = board.cards[0]
        model.connect(); await model.refresh(); await f.reply(board: board)
        let transport = f.transports[0]
        var status: RemoteCommandResult.Status?
        let task = Task { status = await model.changeCard(.pin(true), card: card, inSheet: true) }
        let deadline = ContinuousClock.now + .seconds(2)
        while transport.sent.last?.command == nil, ContinuousClock.now < deadline { await Task.yield() }
        let command = try #require(transport.sent.last?.command)
        #expect(model.displayedCardChange(for: card) == nil)
        await transport.onMessage?(.init(type: .accepted, result: .init(id: command.id, status: .running)))
        #expect(model.displayedCardChange(for: card) == .pin(true))
        #expect(model.state.board?.cards.first?.pinned == false)
        await transport.onMessage?(.init(type: .result, result: .init(id: command.id, status: outcome)))
        let resultDeadline = ContinuousClock.now + .milliseconds(300)
        while status == nil, ContinuousClock.now < resultDeadline { await Task.yield() }
        #expect(status == outcome)
        await task.value
        #expect(model.displayedCardChange(for: card) == (outcome == .completed ? .pin(true) : nil))
        await f.reply(board: board)
        #expect(model.displayedCardChange(for: card) == nil)
    }

    @Test func refreshingOpenDetailsWhileOfflineReconnectsAndRereadsTheDiscussion() async throws {
        let f = try PhoneFixture(), model = f.model
        var board = f.board
        board.lanes[0].cards[0].id = "mr:1:2"
        board.lanes[0].cards[0].actions = [.init(id: "commentOrigin", kind: .setCommentOrigin, token: "origin-token")]
        let card = board.cards[0]
        let capabilities = [RemoteMessage.detailsCapability, RemoteMessage.cachedDetailsCapability]
        model.connect()
        await model.refresh()
        await f.reply(board: board, capabilities: capabilities)
        await model.requestDetails(card: card)
        let disconnected = f.transports[0]
        disconnected.onStatus?(false, false)

        await model.refreshDetailsFromGitLab(card: card)
        #expect(disconnected.stopped)
        #expect(model.connectionStatus(now: f.date) == .connecting)
        await model.refresh()
        await f.reply(board: board, capabilities: capabilities)

        let read = try #require(f.transports.last?.sent.last?.detailRequest)
        #expect(read.cardID == card.id && read.cachedOnly != true)
    }

    @Test(arguments: [false, true])
    func stableDetailRequestsAreNegotiatedAndOldHostsKeepTheLegacyDigest(_ supported: Bool) async throws {
        let f = try PhoneFixture(), model = f.model
        var board = f.board; board.lanes[0].cards[0].id = "mr:1:2"
        model.connect(); await model.refresh()
        await f.reply(board: board, capabilities: [RemoteMessage.detailsCapability]
            + (supported ? [RemoteMessage.detailContextCapability] : []))
        await model.requestDetails(card: board.cards[0])
        let request = try #require(f.transports[0].sent.last?.detailRequest)
        #expect((request.contentDigest != nil) == supported)
        model.disconnect()
        #expect(!model.supportsDetailContext)
    }

    @Test(arguments: [false, true])
    func manualRefreshWaitsForTheBoardAndOpenDetailsAndCoalescesGestures(_ detailsOpen: Bool) async throws {
        let f = try PhoneFixture(), model = f.model
        var board = f.board; board.lanes[0].cards[0].id = "mr:1:2"
        let capabilities = [RemoteMessage.detailsCapability, RemoteMessage.detailContextCapability, RemoteMessage.detailPreviewCapability,
            RemoteMessage.cachedDetailsCapability]
        model.connect(); await model.refresh(); await f.reply(board: board, capabilities: capabilities)
        let transport = f.transports[0]
        #expect(transport.sent.first?.capabilities?.contains(RemoteMessage.detailPreviewCapability) == true)
        #expect(transport.sent.first?.refresh == false)
        if detailsOpen {
            await model.requestDetails(card: board.cards[0])
            let request = try #require(transport.sent.last?.detailRequest)
            #expect(request.cachedOnly == true)
            await transport.onMessage?(.init(type: .details, detailResponse: .init(request: request,
                status: .current, details: .init(checkedAt: f.date))))
        }
        var firstFinished = false, secondFinished = false
        let first = Task { await model.refreshContent(); firstFinished = true }
        let second = Task { await model.refreshContent(); secondFinished = true }
        let deadline = ContinuousClock.now + .seconds(2)
        while transport.sent.filter({ $0.type == .hello }).count < 2, ContinuousClock.now < deadline { await Task.yield() }
        #expect(!firstFinished && !secondFinished)
        #expect(model.isManuallyRefreshingContent)
        #expect(transport.sent.last?.refresh == false)
        if detailsOpen { #expect(model.detailState.displayedDetails(for: board.cards[0], board: board) != nil) }
        await f.reply(board: board, capabilities: capabilities)
        if detailsOpen {
            let request = try #require(transport.sent.last?.detailRequest)
            #expect(request.contentDigest != nil && request.cachedOnly == true)
            #expect(!firstFinished && !secondFinished)
            #expect(model.detailState.pending == request)
            #expect(model.isManuallyRefreshingContent)
            await transport.onMessage?(.init(type: .details, detailResponse: .init(request: request,
                status: .current, details: .init(checkedAt: f.date, description: "Refreshed"))))
            #expect(model.detailState.displayedDetails(for: board.cards[0], board: board)?.description == "Refreshed")
        }
        await first.value; await second.value
        #expect(!model.isManuallyRefreshingContent)
        #expect(transport.sent.filter { $0.type == .hello }.count == 2)
        #expect(transport.sent.filter { $0.type == .detailRequest }.count == (detailsOpen ? 2 : 0))
        #expect(!model.isSynchronizingDetails)
    }

    @Test(arguments: [false, true], [false, true])
    func explicitGitLabRefreshUsesOnlyTheSafeScope(_ details: Bool, _ partial: Bool) async throws {
        let f = try PhoneFixture(), model = f.model
        var board = f.board; board.lanes[0].cards[0].id = "mr:1:2"
        board.partial = partial
        let capabilities = [RemoteMessage.detailsCapability, RemoteMessage.cachedDetailsCapability]
        model.connect(); await model.refresh(); await f.reply(board: board, capabilities: capabilities)
        let transport = f.transports[0], card = board.cards[0]
        let count = transport.sent.count
        let task = Task {
            if details { await model.refreshDetailsFromGitLab(card: card) }
            else { await model.refreshContent(fromGitLab: true) }
        }
        defer { task.cancel() }
        let deadline = ContinuousClock.now + .seconds(2)
        while transport.sent.count == count, ContinuousClock.now < deadline { await Task.yield() }
        let sent = try #require(transport.sent.dropFirst(count).first)
        #expect(model.isManuallyRefreshingContent)
        let refreshesOnlyOneMR = details && !partial
        try #require(sent.type == .hello)
        #expect(sent.refresh == !refreshesOnlyOneMR)
        #expect(sent.refreshDetailIssues == nil)
        await f.reply(board: board, capabilities: capabilities)
        if refreshesOnlyOneMR {
            let detailRead = try #require(transport.sent.dropFirst(count + 1).first)
            #expect(detailRead.type == .detailRequest && detailRead.refresh == nil)
            #expect(detailRead.refreshDetailIssues == true)
            let request = try #require(detailRead.detailRequest)
            #expect(request.cardID == card.id && request.cachedOnly != true)
            await transport.onMessage?(.init(type: .details, detailResponse: .init(request: request,
                status: .current, details: .init(checkedAt: f.date, description: "From GitLab"))))
            #expect(model.detailState.details(for: card, board: board)?.description == "From GitLab")
        }
        await task.value
        #expect(transport.sent.count == count + (refreshesOnlyOneMR ? 2 : 1))
        #expect(!model.isManuallyRefreshingContent)
    }

    @Test func refreshingDetailsClearsAnOutdatedMergeTrainStatus() async throws {
        let f = try PhoneFixture(), model = f.model
        var board = f.board
        board.lanes[0].cards[0].id = "mr:1:2"
        var status = RemoteCardStatusContext()
        status.mergeStage = .init(kind: .inTrain, title: "In merge train")
        var presentation = RemoteCardText(repository: "Project")
        presentation.statusContext = status
        board.lanes[0].cards[0].presentation = presentation
        let card = board.cards[0]
        let capabilities = [RemoteMessage.detailsCapability, RemoteMessage.cachedDetailsCapability]
        model.connect(); await model.refresh(); await f.reply(board: board, capabilities: capabilities)
        await model.requestDetails(card: card)
        let transport = f.transports[0]
        let cached = try #require(transport.sent.last?.detailRequest)
        await transport.onMessage?(.init(type: .details, detailResponse: .init(request: cached,
            status: .current, details: .init(checkedAt: f.date))))
        #expect(model.state.board?.card(id: card.id)?.presentation?.statusContext?.mergeStage?.kind == .inTrain)

        let count = transport.sent.count
        let refresh = Task { await model.refreshDetailsFromGitLab(card: card) }
        defer { refresh.cancel() }
        let deadline = ContinuousClock.now + .seconds(2)
        while transport.sent.count == count, ContinuousClock.now < deadline { await Task.yield() }
        let update = try #require(transport.sent.dropFirst(count).first)
        try #require(update.type == .hello)
        #expect(update.refresh == false)
        board.lanes[0].cards[0].presentation?.statusContext = nil
        await f.reply(board: board, capabilities: capabilities)

        let details = try #require(transport.sent.last?.detailRequest)
        #expect(details.cardID == card.id && details.cachedOnly != true)
        await transport.onMessage?(.init(type: .details, detailResponse: .init(request: details,
            status: .current, details: .init(checkedAt: f.date))))
        await refresh.value
        let refreshed = try #require(model.state.board?.card(id: card.id))
        #expect(refreshed.presentation?.statusContext?.mergeStage == nil)
    }

    @Test func continuouslyChangingDetailsStopAutomaticRecoveryAfterTwoAttempts() async throws {
        let f = try PhoneFixture(), model = f.model
        var board = f.board; board.lanes[0].cards[0].id = "mr:1:2"
        model.connect(); await model.refresh(); await f.reply(board: board, capabilities: [RemoteMessage.detailsCapability])
        let transport = f.transports[0]
        await model.requestDetails(card: board.cards[0])
        for _ in 0..<2 {
            let request = try #require(transport.sent.last?.detailRequest)
            await transport.onMessage?(.init(type: .details, detailResponse: .init(request: request, status: .changed)))
            await f.reply(board: board, capabilities: [RemoteMessage.detailsCapability])
        }
        let count = transport.sent.count, request = try #require(transport.sent.last?.detailRequest)
        await transport.onMessage?(.init(type: .details, detailResponse: .init(request: request, status: .changed)))
        #expect(transport.sent.count == count)
        #expect(!model.isSynchronizingDetails)
        #expect(model.detailState.failure == .changed)
        #expect(transport.sent.allSatisfy { $0.type != .command })
    }

    @Test(arguments: [false, true])
    func changedDetailsRecoverThroughAFreshBoardWithoutAskingTheUser(_ actionRunning: Bool) async throws {
        let f = try PhoneFixture(), model = f.model
        var board = f.board; board.lanes[0].cards[0].id = "mr:1:2"
        let capabilities = [RemoteMessage.detailsCapability, RemoteMessage.cachedDetailsCapability]
        model.connect(); await model.refresh(); await f.reply(board: board, capabilities: capabilities)
        let transport = f.transports[0], card = board.cards[0]
        await model.requestDetails(card: card)
        let request = try #require(transport.sent.last?.detailRequest)
        let command = actionRunning ? model.state.command(card: card, action: card.actions[0], now: f.date) : nil
        let sends = transport.sent.count
        await transport.onMessage?(.init(type: .details, detailResponse: .init(request: request, status: .changed)))
        #expect(model.detailState.failure != .changed)
        if let command {
            #expect(transport.sent.count == sends)
            await transport.onMessage?(.init(type: .result, result: .init(id: command.id, status: .completed)))
        }
        #expect(transport.sent.last?.type == .hello)
        #expect(transport.sent.last?.refresh == false)
        board.lanes[0].cards[0].head = "after-action"
        await f.reply(board: board, capabilities: capabilities)
        let current = try #require(transport.sent.last?.detailRequest)
        #expect(current.id != request.id && current.cachedOnly == true)
        await transport.onMessage?(.init(type: .details, detailResponse: .init(request: current,
            status: .current, details: .init(checkedAt: f.date, description: "Current details"))))
        #expect(model.detailState.displayedDetails(for: board.cards[0], board: board)?.description == "Current details")
        #expect(model.detailState.failure == nil)
    }

    @Test(arguments: [RemoteCommandResult.Status.completed, .changed, .uncertain, .checked])
    func actionResultsSupersedePreActionSnapshotsWithoutRefreshingGitLab(_ status: RemoteCommandResult.Status) async throws {
        let f = try PhoneFixture(), model = f.model, board = f.board
        model.connect(); await model.refresh(); await f.reply(board: board)
        let transport = f.transports[0], card = board.cards[0]
        await model.refresh()
        let beforeAction = try #require(transport.sent.last?.challenge)
        transport.onCommand = { command in
            await transport.onMessage?(.init(type: .result, result: .init(id: command.id, status: status)))
        }
        await model.perform(card: card, action: card.actions[0])
        let refreshed = try #require(transport.sent.last { $0.type == .hello })
        #expect(refreshed.refresh == false)
        #expect(refreshed.challenge != beforeAction)
        var stale = board; stale.lanes[0].cards[0].title = "Before the action"
        await transport.onMessage?(.init(type: .snapshot, challenge: beforeAction, board: stale))
        #expect(model.state.board == board)
        var current = board; current.lanes[0].cards[0].title = "After the action"
        await f.reply(board: current)
        #expect(model.state.board == current)
        #expect(transport.sent.filter { $0.type == .command }.count == 1)
    }

    @Test func unsolicitedResultsCannotStartRefreshes() async throws {
        let f = try PhoneFixture(), model = f.model
        model.connect(); await model.refresh(); await f.reply()
        let transport = f.transports[0], count = transport.sent.count
        await transport.onMessage?(.init(type: .result, result: .init(id: UUID(), status: .completed)))
        #expect(transport.sent.count == count)
    }

    @Test(arguments: [false, true])
    func originOnlyMessagesUpdateAnOpenConversationAutomaticallyAndCloseCancelsTheCompletedSubscription(_ supported: Bool) async throws {
        let f = try PhoneFixture(), model = f.model
        model.connect(); await model.refresh()
        var board = f.board; board.lanes[0].cards[0].id = "mr:1:2"
        await f.reply(board: board, capabilities: [RemoteMessage.detailsCapability]
            + (supported ? [RemoteMessage.detailOriginsCapability] : []))
        let transport = f.transports[0], card = board.cards[0]
        await model.requestDetails(card: card)
        let request = try #require(transport.sent.last?.detailRequest)
        let note = RemoteDetailNote(id: "1", body: "Root body", authorID: 7)
        let details = RemoteMRDetails(checkedAt: f.date, threads: [.init(id: "thread", state: .open, notes: [note])])
        await transport.onMessage?(.init(type: .details, detailResponse: .init(request: request, status: .current, details: details)))
        let identity = try #require(note.originIdentity(in: "thread"))
        let update = RemoteDetailOrigins(request: request,
            changes: [.init(threadID: "thread", noteID: "1", identity: identity, origin: .ai)])
        await transport.onMessage?(.init(type: .details, detailOrigins: update))
        #expect(model.detailState.response?.details?.threads?.first?.notes.first?.origin == (supported ? .ai : nil))
        #expect(transport.sent.filter { $0.type == .detailRequest }.count == 1)
        #expect(transport.sent.allSatisfy { $0.type != .command })
        model.cancelDetails()
        let deadline = ContinuousClock.now + .seconds(3)
        while !transport.sent.contains(where: { $0.type == .cancelDetails }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(transport.sent.last?.detailRequest == request && model.detailState.openRequest == nil)
        let late = RemoteDetailOrigins(request: request,
            changes: [.init(threadID: "thread", noteID: "1", identity: identity, origin: .human, revision: 2)])
        await transport.onMessage?(.init(type: .details, detailOrigins: late))
        #expect(model.detailState.response?.details?.threads?.first?.notes.first?.origin == (supported ? .ai : nil))
        await model.requestDetails(card: card)
        let reopened = try #require(transport.sent.last?.detailRequest)
        #expect(reopened != request && model.detailState.openRequest == reopened)
    }

    @Test(arguments: [nil, "http://insecure.example.org"] as [String?])
    func unavailableRelayNeverReadsTrustOrRecoveryAndNeverConnects(_ origin: String?) throws {
        let model = RemotePhoneModel(relayConfiguration: .init(rawOrigin: origin),
            loadPairing: { Issue.record("Unconfigured build read trust"); return nil },
            savePairing: { _ in Issue.record("Unconfigured build wrote trust") },
            loadRecovery: { Issue.record("Unconfigured build read recovery"); return nil },
            makeConnection: { _ in Issue.record("Unconfigured build created transport"); return PhoneTransport() })
        model.connect(); model.reconnect()
        #expect(!model.paired)
        let host = try RemotePairing.generate(origin: URL(string: "https://relay.example.org")!, access: String(repeating: "A", count: 43))
        model.offerPairing(host.deepLink.absoluteString)
        #expect(model.pairingCandidate == nil)
        #expect(!model.acceptPairing())
    }

    @Test func savedPairingForAnotherOriginStaysUntouchedAndOffline() throws {
        let fixture = try PhoneFixture()
        let model = RemotePhoneModel(relayConfiguration: .init(rawOrigin: "https://different.example.org"),
            loadPairing: { fixture.pairing }, savePairing: { _ in Issue.record("Migrated existing trust") },
            loadRecovery: { Issue.record("Loaded recovery for mismatched relay"); return nil },
            makeConnection: { _ in Issue.record("Connected to mismatched relay"); return PhoneTransport() })
        model.connect()
        #expect(!model.paired)
        #expect(model.relayMismatch)
        #expect(model.state.board == nil)
        #expect(model.pairingCandidate == nil)
    }

    @Test func otherOriginInvitationAndDirectCandidateCannotReplaceCurrentTrust() throws {
        let fixture = try PhoneFixture(), model = fixture.model
        let host = try RemotePairing.generate(origin: URL(string: "https://relay.example.org.evil.test")!,
            access: String(repeating: "B", count: 43), now: fixture.date)
        model.offerPairing(host.deepLink.absoluteString)
        #expect(model.relayMismatch)
        #expect(model.pairingCandidate == nil)
        model.pairingCandidate = try RemotePairing(url: host.deepLink, now: fixture.date)
        #expect(!model.acceptPairing())
        #expect(model.paired)
        #expect(fixture.saved.isEmpty)
        #expect(fixture.transports.isEmpty)
    }

    @Test func refreshUsesExistingTransportAndCoalescesOutstandingRequests() async throws {
        let fixture = try PhoneFixture()
        let model = fixture.model
        model.connect()
        await model.refresh()
        await model.refresh()
        #expect(fixture.transports.count == 1)
        #expect(fixture.transports[0].sent.map(\.type) == [.hello])
        #expect(fixture.transports[0].sent[0].capabilities?.contains(RemoteMessage.markReadyCapability) == true)
        await fixture.reply()
        #expect(model.state.isConnected(now: fixture.date))
        await model.refresh()
        #expect(fixture.transports[0].sent.map(\.type) == [.hello, .hello])
        #expect(fixture.saved.isEmpty)
    }
    @Test func oldCommandSendFailureCannotDisconnectANewConnection() async throws {
        // given
        let fixture = try PhoneFixture(), model = fixture.model
        model.connect(); await model.refresh(); await fixture.reply()
        let old = fixture.transports[0], card = try #require(model.state.board?.cards.first)
        old.suspendSend = true
        let sending = Task { await model.perform(card: card, action: card.actions[0]) }
        while old.sendBarrier == nil { await Task.yield() }
        // when
        model.reconnect()
        await model.refresh(); await fixture.reply()
        #expect(model.state.result?.status == .uncertain)
        old.sendBarrier?.resume(throwing: RemoteProtocolError.invalid)
        await sending.value
        // then
        #expect(model.state.isConnected(now: fixture.date))
        #expect(fixture.transports[1].sent.map(\.type) == [.hello, .receipt])
        #expect(model.state.result?.status == .uncertain)
    }

    @Test func detailLoadDeadlineSurvivesABoardRefreshUntilTheResponseArrives() async throws {
        let f = try PhoneFixture(), model = f.model
        var board = f.board
        board.lanes[0].cards[0].id = "mr:1:42"
        let capabilities = [RemoteMessage.detailsCapability, RemoteMessage.detailContextCapability]
        model.connect()
        await model.refresh()
        await f.reply(board: board, capabilities: capabilities)
        f.date += 8
        await model.requestDetails(card: board.lanes[0].cards[0])
        let request = try #require(model.detailState.pending)
        let timeout = f.date.addingTimeInterval(45)
        f.date += 17
        await model.refresh()
        await f.reply(board: board, capabilities: capabilities)
        let connectionDeadline = f.date.addingTimeInterval(45)

        #expect(model.nextConnectionChange(after: f.date) == connectionDeadline)
        #expect(model.nextDetailChange(after: f.date) == timeout)
        #expect(model.detailState.isLoading(now: timeout.addingTimeInterval(-1)))
        #expect(model.detailState.hasTimedOut(now: timeout))
        #expect(model.nextDetailChange(after: timeout) == connectionDeadline)

        await f.transports[0].onMessage?(.init(type: .details,
            detailResponse: .init(request: request, status: .current, details: .init(checkedAt: f.date))))
        #expect(!model.detailState.isLoading(now: f.date))
        #expect(model.nextDetailChange(after: f.date) == connectionDeadline)
    }

    @Test func nextConnectionChangeIncludesTheConnectingDeadline() async throws {
        let fixture = try PhoneFixture(), model = fixture.model
        let start = fixture.date
        #expect(model.nextConnectionChange(after: start) == nil)
        model.connect(); await model.refresh()
        let connecting = start.addingTimeInterval(45)
        #expect(model.connectionStatus(now: start) == .connecting)
        #expect(model.nextConnectionChange(after: start) == connecting)
        #expect(model.nextConnectionChange(after: connecting) == nil)
        #expect(model.connectionStatus(now: connecting) == .offline)
        #expect(model.isLoadingBoard(now: start))
        #expect(!model.isLoadingBoard(now: connecting))
    }

    @Test func savedPairingConnectsThenTimesOutWithoutLosingTrustAndAcceptsALateSnapshot() async throws {
        let fixture = try PhoneFixture(), model = fixture.model
        model.connect(); await model.refresh()
        #expect(model.paired)
        #expect(model.connectionStatus(now: fixture.date) == .connecting)
        fixture.date += 46
        #expect(model.connectionStatus(now: fixture.date) == .offline)
        #expect(!model.state.canAct(now: fixture.date))
        await model.refresh(); await fixture.reply()
        #expect(model.connectionStatus(now: fixture.date) == .connected)
        #expect(fixture.saved.isEmpty)
    }

    @Test func reconnectReplacesOnlyTransportCoalescesAndRequiresAFreshSnapshot() async throws {
        // given
        let fixture = try PhoneFixture(), model = fixture.model
        model.connect(); await model.refresh(); await fixture.reply()
        let board = try #require(model.state.board), old = fixture.transports[0]
        // when
        model.reconnect(); model.reconnect(); model.connect()
        // then
        #expect(old.stopped)
        #expect(fixture.transports.count == 2)
        #expect(model.state.board == board)
        #expect(!model.state.canAct(now: fixture.date))
        #expect(model.connectionStatus(now: fixture.date) == .connecting)
        #expect(fixture.saved.isEmpty)
        await model.refresh(); await fixture.reply()
        #expect(model.state.canAct(now: fixture.date))
        #expect(fixture.transports[1].sent.map(\.type) == [.hello])
    }

    @Test func obsoleteCallbacksAndQueuedStatusRefreshCannotAffectReplacement() async throws {
        // given
        let fixture = try PhoneFixture(), model = fixture.model
        model.connect(); await model.refresh(); await fixture.reply()
        let old = fixture.transports[0], callback = old.onMessage, status = old.onStatus
        status?(true, false) // Schedules a refresh that must remain bound to this transport.
        // when
        model.reconnect()
        status?(false, true)
        await callback?(.init(type: .unavailable))
        await callback?(.init(type: .snapshot, challenge: old.sent.last?.challenge, board: fixture.board))
        await Task.yield()
        // then
        #expect(!model.error)
        #expect(model.connectionStatus(now: fixture.date) == .connecting)
        #expect(!model.state.canAct(now: fixture.date))
        #expect(fixture.transports[1].sent.isEmpty)
    }

    @Test func activationWaitsForTransportAndKeepsTheRefreshCadenceAfterAnEarlyReply() async throws {
        let fixture = try PhoneFixture(), model = fixture.model
        model.sceneChanged(.active)
        let transport = try #require(fixture.transports.first)
        await model.refreshWhileActive { delay in
            #expect(delay == .seconds(25))
            throw CancellationError()
        }
        #expect(transport.sent.count == 0)

        transport.onStatus?(true, false)
        let deadline = ContinuousClock.now + .seconds(2)
        while transport.sent.isEmpty, ContinuousClock.now < deadline { await Task.yield() }
        try #require(transport.sent.map(\.type) == [.hello])
        await fixture.reply()
        model.sceneChanged(.inactive)
        fixture.date.addTimeInterval(6)
        model.sceneChanged(.active)
        var delays: [Duration] = []
        await model.refreshWhileActive { delay in
            delays.append(delay)
            if delays.count == 1 {
                #expect(transport.sent.count == 1)
                fixture.date.addTimeInterval(19)
            } else { throw CancellationError() }
        }
        #expect(delays == [.seconds(19), .seconds(25)])
        #expect(transport.sent.map(\.type) == [.hello, .hello])
    }

    @Test func scheduledRefreshUsesTheLatestSnapshotAfterAManualRefresh() async throws {
        let fixture = try PhoneFixture(), model = fixture.model
        model.sceneChanged(.active)
        let transport = try #require(fixture.transports.first)
        await model.refresh()
        await fixture.reply()

        var delays: [Duration] = []
        await model.refreshWhileActive { delay in
            delays.append(delay)
            switch delays.count {
            case 1:
                // Pull to refresh one second before the original timer fires.
                fixture.date.addTimeInterval(24)
                await model.refresh(force: true, fromGitLab: true)
                await fixture.reply()
                fixture.date.addTimeInterval(1)
            case 2:
                #expect(transport.sent.count == 2)
                fixture.date.addTimeInterval(24)
            default:
                throw CancellationError()
            }
        }
        #expect(delays == [.seconds(25), .seconds(24), .seconds(25)])
        #expect(transport.sent.map(\.type) == [.hello, .hello, .hello])
        #expect(transport.sent.map { $0.refresh == true } == [false, true, false])
    }

    @Test func activationRenewsAnOverdueBoardAndRetriesAnExpiredRequest() async throws {
        let fixture = try PhoneFixture(), model = fixture.model
        model.sceneChanged(.active)
        let transport = try #require(fixture.transports.first)
        await model.refresh()
        await fixture.reply()
        fixture.date.addTimeInterval(30)
        await model.refreshWhileActive { _ in throw CancellationError() }
        #expect(transport.sent.count == 2)

        fixture.date.addTimeInterval(40)
        await model.refreshWhileActive { delay in
            #expect(delay == .seconds(5))
            throw CancellationError()
        }
        #expect(transport.sent.count == 2)
        fixture.date.addTimeInterval(5)
        await model.refreshWhileActive { _ in throw CancellationError() }
        try #require(transport.sent.count == 3)
        #expect(transport.sent[1].challenge != transport.sent.last?.challenge)
    }

    @Test func briefInactivityKeepsTheConnectionAndCommandInFlightWhileBackgroundDisconnects() async throws {
        let fixture = try PhoneFixture(), model = fixture.model
        model.sceneChanged(.active); await model.refresh(); await fixture.reply()
        let transport = fixture.transports[0], card = try #require(model.state.board?.cards.first)
        transport.suspendSend = true
        let sending = Task { await model.perform(card: card, action: card.actions[0]) }
        while transport.sendBarrier == nil { await Task.yield() }
        let pending = try #require(model.state.pending)

        // Control Center or a system alert: inactive, then active again.
        model.sceneChanged(.inactive)
        model.sceneChanged(.active)
        #expect(fixture.transports.count == 1 && !transport.stopped)
        #expect(model.state.pending == pending)
        #expect(model.state.result == nil)

        transport.suspendSend = false
        transport.sendBarrier?.resume()
        await transport.onMessage?(.init(type: .result, result: .init(id: pending.id, status: .completed)))
        await sending.value
        #expect(model.state.result?.status != .uncertain)

        model.sceneChanged(.background)
        #expect(transport.stopped)
        #expect(model.connectionStatus(now: fixture.date) == .offline)
    }

    @Test func foregroundRestartsAfterBackgroundAndOldSendFailureOnSameTransportIsIgnored() async throws {
        // given
        let fixture = try PhoneFixture(), model = fixture.model
        model.connect(); await model.refresh(); await fixture.reply()
        let transport = fixture.transports[0], card = try #require(model.state.board?.cards.first)
        transport.suspendSend = true
        let sending = Task { await model.perform(card: card, action: card.actions[0]) }
        while transport.sendBarrier == nil { await Task.yield() }
        // when: automatic socket loss/recovery can reuse the same transport object.
        transport.onStatus?(false, false)
        transport.suspendSend = false
        await model.refresh(); await fixture.reply()
        transport.sendBarrier?.resume(throwing: RemoteProtocolError.invalid)
        await sending.value
        // then
        #expect(model.connectionStatus(now: fixture.date) == .connected)
        #expect(model.state.result?.status == .uncertain)
        model.disconnect(); model.connect(); model.connect()
        #expect(fixture.transports.count == 2)
        #expect(model.connectionStatus(now: fixture.date) == .connecting)
    }

    @Test func successfulTrustClosesPairingEvenWhenTransportCreationFailsAndReplacementClearsOldBoard() async throws {
        // given
        let fixture = try PhoneFixture(), model = fixture.model
        model.connect(); await model.refresh(); await fixture.reply()
        let previousState = model.state
        fixture.failConnection = true
        let replacement = try RemotePairing.generate(origin: URL(string: "https://relay.example.org")!, access: String(repeating: "B", count: 43), now: fixture.date)
        model.offerPairing(replacement.deepLink.absoluteString)
        // when
        let candidate = try #require(model.pairingCandidate)
        let oldMessage = fixture.transports[0].onMessage
        let accepted = model.acceptPairing()
        await oldMessage?(.init(type: .unavailable))
        // then
        #expect(accepted)
        #expect(model.paired)
        #expect(model.pairingCandidate == nil)
        #expect(model.state !== previousState)
        #expect(model.state.board == nil)
        #expect(fixture.saved == [candidate])
        #expect(model.connectionStatus(now: fixture.date) == .failed)
        fixture.failConnection = false
        model.reconnect(); await model.refresh(); await fixture.reply()
        #expect(model.connectionStatus(now: fixture.date) == .connected)
    }

    @Test func rejectedPairingSaveKeepsExistingBoardAndConnection() async throws {
        let fixture = try PhoneFixture(), model = fixture.model
        model.connect(); await model.refresh(); await fixture.reply()
        let board = model.state.board
        fixture.failSave = true
        model.offerPairing(fixture.pairing.deepLink.absoluteString)
        let accepted = model.acceptPairing()
        #expect(!accepted)
        #expect(model.state.board == board)
        #expect(!fixture.transports[0].stopped)
        #expect(model.pairingCandidate != nil)
    }

    @Test func unpairedStartupAndReconnectNeverCreateATransport() throws {
        var connections = 0
        let model = RemotePhoneModel(relayConfiguration: .init(rawOrigin: "https://relay.example.org"), loadPairing: { nil }, savePairing: { _ in Issue.record("Unexpected pairing write") },
            makeConnection: { _ in connections += 1; return PhoneTransport() })
        model.connect(); model.reconnect()
        #expect(model.connectionStatus() == .unpaired)
        #expect(connections == 0)
    }

    @Test func reconnectKeepsPendingCommandUncertainAndIgnoresItsLateResultWithoutReplay() async throws {
        // given
        let fixture = try PhoneFixture(), model = fixture.model
        model.connect(); await model.refresh(); await fixture.reply()
        let old = fixture.transports[0], card = try #require(model.state.board?.cards.first)
        old.suspendSend = true
        let sending = Task { await model.perform(card: card, action: card.actions[0]) }
        while old.sendBarrier == nil { await Task.yield() }
        let command = try #require(model.state.pending), callback = old.onMessage
        await callback?(.init(type: .accepted, result: .init(id: command.id, status: .running)))
        // when
        model.reconnect()
        old.sendBarrier?.resume()
        await sending.value
        await model.refresh(); await fixture.reply()
        await callback?(.init(type: .result, result: .init(id: command.id, status: .completed)))
        await model.perform(card: card, action: card.actions[0])
        // then
        #expect(model.state.result == .init(id: command.id, status: .uncertain))
        #expect(!model.state.canAct(now: fixture.date))
        #expect(fixture.transports[1].sent.map(\.type) == [.hello, .receipt])
        model.state.acknowledgeResult()
        #expect(model.state.canAct(now: fixture.date))
    }

    @Test func expiredOrPartialSnapshotsNeverGrantWritePermission() async throws {
        let fixture = try PhoneFixture(), model = fixture.model
        model.connect(); await model.refresh()
        fixture.date += 46
        await fixture.reply()
        #expect(model.connectionStatus(now: fixture.date) == .offline)
        #expect(!model.state.canAct(now: fixture.date))
        await model.refresh()
        var board = fixture.board; board.partial = true
        let transport = fixture.transports[0]
        await transport.onMessage?(.init(type: .snapshot, challenge: transport.sent.last?.challenge, board: board))
        #expect(model.connectionStatus(now: fixture.date) == .connected)
        #expect(!model.state.canAct(now: fixture.date))
        #expect(!model.canEditDraftSelection)
    }

    @Test func transportFailureIsVisibleAndExplicitReconnectCanRecover() async throws {
        let fixture = try PhoneFixture(), model = fixture.model
        model.connect()
        fixture.transports[0].onStatus?(false, true)
        #expect(model.connectionStatus(now: fixture.date) == .failed)
        model.reconnect(); await model.refresh(); await fixture.reply()
        #expect(model.connectionStatus(now: fixture.date) == .connected)
        await fixture.transports[1].onMessage?(.init(type: .unavailable))
        #expect(model.connectionStatus(now: fixture.date) == .failed)
        #expect(!model.state.canAct(now: fixture.date))
    }

    @Test(arguments: [RemoteActionKind.approve, .personalApprove, .removeApproval])
    func approvalRequiresAnExplicitSingleUseConfirmationForTheDisplayedRequest(_ kind: RemoteActionKind) async throws {
        let fixture = try PhoneFixture(), model = fixture.model
        model.connect(); await model.refresh()
        var board = fixture.approvalBoard
        board.lanes[0].cards[0].actions = [.init(id: kind.rawValue, kind: kind, token: "checked")]
        await fixture.reply(board: board)
        let card = try #require(board.cards.first), action = try #require(card.actions.first)
        await model.perform(card: card, action: action)
        #expect(fixture.transports[0].sent.allSatisfy { $0.type != .command })
        let id = try #require(model.prepareApproval(card: card, action: action))
        let transport = fixture.transports[0]
        transport.onCommand = { command in await transport.onMessage?(.init(type: .result, result: .init(id: command.id, status: .completed))) }
        await model.perform(card: card, action: action, approvalID: id)
        #expect(model.showsAutomaticApprovalOffResult == (kind == .removeApproval))
        model.state.acknowledgeResult()
        await model.perform(card: card, action: action, approvalID: id)
        #expect(transport.sent.filter { $0.type == .command }.count == 1)
    }

    @Test func expiredApprovalOffersARefreshAndRequiresNewConsentForTheCurrentCommit() async throws {
        let fixture = try PhoneFixture(), model = fixture.model
        model.connect(); await model.refresh()
        var board = fixture.approvalBoard
        await fixture.reply(board: board)
        let card = try #require(board.cards.first), action = try #require(card.actions.first)
        let expired = try #require(model.prepareApproval(card: card, action: action))
        let transport = fixture.transports[0]

        fixture.date += 30
        await model.perform(card: card, action: action, approvalID: expired)
        #expect(model.expiredApprovalCardID == card.id)
        #expect(model.state.result == nil)
        #expect(fixture.pendingRecovery == nil)
        #expect(transport.sent.allSatisfy { $0.type != .command })

        let reloading = Task { await model.reloadAfterApprovalExpiry(cardID: card.id) }
        defer { reloading.cancel() }
        let deadline = ContinuousClock.now + .seconds(2)
        while transport.sent.filter({ $0.type == .hello }).count < 2, ContinuousClock.now < deadline { await Task.yield() }
        try #require(transport.sent.last?.type == .hello && transport.sent.last?.refresh == false)
        #expect(model.prepareApproval(card: card, action: action) == nil)
        board.lanes[0].cards[0].head = "current-head"
        board.lanes[0].cards[0].actions[0].token = "current-approval-token"
        await fixture.reply(board: board)
        await reloading.value
        #expect(model.expiredApprovalCardID == nil)
        #expect(model.state.board?.cards.first?.head == "current-head")

        let current = try #require(board.cards.first), currentAction = try #require(current.actions.first)
        await model.perform(card: current, action: currentAction, approvalID: expired)
        #expect(transport.sent.allSatisfy { $0.type != .command })
        let approval = try #require(model.prepareApproval(card: current, action: currentAction))
        transport.onCommand = { command in
            await transport.onMessage?(.init(type: .result, result: .init(id: command.id, status: .completed)))
        }
        await model.perform(card: current, action: currentAction, approvalID: approval)
        #expect(transport.sent.compactMap(\.command).map(\.token) == [currentAction.token])
    }

    @Test(arguments: ["head", "account", "session", "action", "target", "title", "expiry", "disconnect", "cancel"])
    func approvalCannotOutliveOrChangeItsIntendedContext(_ change: String) async throws {
        let fixture = try PhoneFixture(), model = fixture.model
        model.connect(); await model.refresh()
        var board = fixture.approvalBoard
        await fixture.reply(board: board)
        let card = try #require(board.cards.first), action = try #require(card.actions.first)
        let id = try #require(model.prepareApproval(card: card, action: action))
        switch change {
        case "head": board.lanes[0].cards[0].head = "new-head"
        case "account": board.account = "different"
        case "session": board.hostSession = UUID()
        case "action": board.lanes[0].cards[0].actions[0].token = "new-token"
        case "target": board.lanes[0].cards[0].url = URL(string: "https://gitlab.example.org/other/-/merge_requests/2")
        case "title": board.lanes[0].cards[0].title = "Another request"
        case "expiry": fixture.date += 31
        case "disconnect": fixture.transports[0].onStatus?(false, false)
        case "cancel": model.cancelApproval()
        default: Issue.record("Unknown context")
        }
        await model.refresh(force: true); await fixture.reply(board: board)
        await model.perform(card: card, action: action, approvalID: id)
        #expect(fixture.transports[0].sent.allSatisfy { $0.type != .command })
    }
    @Test func pairingCandidateIsRecheckedAtAcceptanceAgainstTheInjectedClock() throws {
        let fixture = try PhoneFixture(), model = fixture.model
        model.offerPairing(fixture.pairing.deepLink.absoluteString)
        #expect(model.pairingCandidate != nil)
        fixture.date = fixture.pairing.expiresAt
        #expect(!model.acceptPairing())
        #expect(fixture.saved.isEmpty)
    }

    @Test func unsupportedInvitationClearsAnyEarlierTrustCandidate() throws {
        let fixture = try PhoneFixture(), model = fixture.model
        model.offerPairing(fixture.pairing.deepLink.absoluteString)
        #expect(model.pairingCandidate != nil)
        model.offerPairing(fixture.pairing.deepLink.absoluteString.replacingOccurrences(of: "v=2", with: "v=1"))
        #expect(model.pairingCandidate == nil)
        #expect(!model.acceptPairing())
        #expect(fixture.saved.isEmpty)
    }

    @Test(arguments: ["ignoreSuggestion:10", "restoreSuggestion:8E309183-A550-48D5-88EC-6FDBCEE90796", "markDone"],
                    [false, true])
    func commandCompletionUsesTheAppropriateRefresh(_ actionID: String, recovered: Bool) async throws {
        let fixture = try PhoneFixture(), model = fixture.model
        model.connect(); await model.refresh()
        var board = fixture.board
        let kind = try #require(RemoteActionKind(rawValue: String(actionID.prefix { $0 != ":" })))
        let action = RemoteAction(id: actionID, kind: kind, token: "token")
        board.lanes[0].cards[0].actions = [action]
        await fixture.reply(board: board)
        let transport = fixture.transports[0], card = try #require(board.cards.first)
        transport.onCommand = { command in
            if recovered { transport.onStatus?(false, false) }
            else { await transport.onMessage?(.init(type: .result, result: .init(id: command.id, status: .completed))) }
        }
        await model.perform(card: card, action: action)
        if recovered {
            model.disconnect()
            let restarted = fixture.makeModel()
            restarted.connect(); await restarted.refresh(); await fixture.reply(board: board)
            let current = try #require(fixture.transports.last)
            let receipt = try #require(current.sent.last)
            try #require(receipt.type == .receipt)
            let command = try #require(receipt.command)
            await current.onMessage?(.init(type: .receiptResult, challenge: receipt.challenge,
                result: .init(id: command.id, status: .completed)))
            #expect(restarted.state.result?.status == .completed)
        } else {
            #expect(model.state.result?.status == .completed)
        }
        let hello = try #require(fixture.transports.last?.sent.last)
        #expect(hello.type == .hello && hello.refresh == false)
    }

    @Test func phoneRestartQueriesTheDurableCommandWithoutSendingItAgainAndRetainsItUntilAcknowledged() async throws {
        let fixture = try PhoneFixture(), model = fixture.model
        model.connect(); await model.refresh(); await fixture.reply()
        let transport = fixture.transports[0], card = try #require(model.state.board?.cards.first)
        transport.suspendSend = true
        let sending = Task { await model.perform(card: card, action: card.actions[0]) }
        while transport.sendBarrier == nil { await Task.yield() }
        let command = try #require(fixture.pendingRecovery?.command)
        model.disconnect(); transport.sendBarrier?.resume(); await sending.value
        let restarted = fixture.makeModel()
        #expect(restarted.state.result == nil)
        restarted.connect(); await restarted.refresh(); await fixture.reply()
        let current = fixture.transports.last!
        #expect(current.sent.map(\.type) == [.hello, .receipt])
        #expect(current.sent.last?.command == command)
        await current.onMessage?(.init(type: .receiptResult, challenge: UUID(), result: .init(id: command.id, status: .completed)))
        #expect(restarted.state.result == nil)
        #expect(!restarted.state.canAct(now: fixture.date))
        #expect(!restarted.canEditDraftSelection)
        await current.onMessage?(.init(type: .receiptResult, challenge: current.sent.last?.challenge, result: .init(id: command.id, status: .running)))
        #expect(restarted.state.result == nil)
        #expect(!restarted.state.canAct(now: fixture.date))
        await restarted.refresh(); await fixture.reply()
        await current.onMessage?(.init(type: .receiptResult, challenge: current.sent.last?.challenge, result: .init(id: command.id, status: .completed)))
        #expect(restarted.state.result?.status == .completed)
        #expect(restarted.restoredActionResult?.status == .completed)
        #expect(restarted.foregroundActionResult == nil)
        #expect(fixture.pendingRecovery?.command == command)
        fixture.recoveryFailure = "remove"
        restarted.state.acknowledgeResult()
        #expect(restarted.state.result?.status == .completed)
        #expect(fixture.pendingRecovery != nil)
        #expect(restarted.canEditDraftSelection)
        #expect(!restarted.state.canAct(now: fixture.date))
        fixture.recoveryFailure = nil
        restarted.state.acknowledgeResult()
        #expect(restarted.state.result == nil)
        #expect(fixture.pendingRecovery == nil)
    }

    @Test func anUnansweredStartupReceiptEventuallyOffersAnInlineDismissal() async throws {
        let fixture = try PhoneFixture()
        let board = fixture.board, card = try #require(board.cards.first)
        let action = try #require(card.actions.first)
        let command = RemoteCommand(hostSession: board.hostSession, account: board.account, cardID: card.id,
            actionID: action.id, token: action.token)
        fixture.pendingRecovery = .init(pairingSession: fixture.pairing.sessionID, command: command)
        let model = fixture.model
        model.connect(); await model.refresh()
        var partial = board
        partial.partial = true; partial.refreshing = true; partial.account = "@"
        await fixture.reply(board: partial)
        #expect(model.state.result == nil && model.isLoadingBoard(now: fixture.date))
        #expect(fixture.transports[0].sent.map(\.type) == [.hello])

        fixture.date += 46
        await model.refresh()

        #expect(model.restoredActionResult == .init(id: command.id, status: .uncertain))
        #expect(model.foregroundActionResult == nil)
        #expect(fixture.pendingRecovery?.command == command)
        await fixture.reply(board: board)
        #expect(!model.state.canAct(now: fixture.date))
        model.state.acknowledgeResult()
        #expect(fixture.pendingRecovery == nil && model.state.canAct(now: fixture.date))
        #expect(fixture.transports[0].sent.allSatisfy { $0.type != .command })
    }
    @Test(arguments: ["read", "save"])
    func phoneRecoveryStorageFailureNeverAllowsAnUnrecordedCommand(_ failure: String) async throws {
        let fixture = try PhoneFixture()
        fixture.recoveryFailure = failure
        let model = fixture.model
        model.connect(); await model.refresh(); await fixture.reply()
        let card = try #require(model.state.board?.cards.first)
        await model.perform(card: card, action: card.actions[0])
        #expect(fixture.transports[0].sent.allSatisfy { $0.type != .command })
        #expect(fixture.pendingRecovery == nil)
    }

    @Test func detailRequestsRequireHostCapabilityAndDoNotRenewTheBoardLeaseOrSendAWrite() async throws {
        let f = try PhoneFixture(), model = f.model
        model.connect(); await model.refresh()
        var board = f.board
        board.lanes[0].cards[0].id = "mr:1:2"
        board.lanes[0].cards[0].actions = []
        let card = board.cards[0]
        await f.reply(board: board)
        await model.requestDetails(card: card)
        #expect(f.transports[0].sent.allSatisfy { $0.type != .detailRequest })
        await model.refresh()
        await f.reply(board: board, capabilities: [RemoteMessage.detailsCapability])
        await model.requestDetails(card: card)
        let request = try #require(f.transports[0].sent.last?.detailRequest)
        let lease = f.date
        f.date += 46
        await f.transports[0].onMessage?(.init(type: .details, detailResponse: .init(request: request,
            status: .current, details: .init(checkedAt: f.date))))
        #expect(model.detailState.details(for: card, board: board) != nil)
        #expect(!model.state.canAct(now: f.date))
        #expect(!model.state.isConnected(now: f.date))
        #expect(model.state.canAct(now: lease))
        #expect(model.state.pending == nil && model.state.result == nil)
        #expect(f.transports[0].sent.allSatisfy { $0.type != .command })
    }

    @Test func closingDetailsCancelsOnlyTheReadAndAnObsoleteTransportCannotSupplyNewDetails() async throws {
        let f = try PhoneFixture(), model = f.model
        model.connect(); await model.refresh()
        var board = f.board; board.lanes[0].cards[0].id = "mr:1:2"
        await f.reply(board: board, capabilities: [RemoteMessage.detailsCapability])
        let old = f.transports[0], card = board.cards[0]
        await model.requestDetails(card: card)
        let request = try #require(old.sent.last?.detailRequest)
        model.cancelDetails()
        #expect(model.detailState.pending == nil)
        await old.onMessage?(.init(type: .details, detailResponse: .init(request: request, status: .current, details: .init(checkedAt: f.date))))
        #expect(model.detailState.response == nil)
        model.disconnect(); model.connect(); await model.refresh()
        await f.reply(board: board, capabilities: [RemoteMessage.detailsCapability])
        await model.requestDetails(card: card)
        let current = try #require(f.transports[1].sent.last?.detailRequest)
        await old.onMessage?(.init(type: .details, detailResponse: .init(request: current, status: .current, details: .init(checkedAt: f.date))))
        #expect(model.detailState.response == nil)
        await f.transports[1].onMessage?(.init(type: .details, detailResponse: .init(request: current, status: .current, details: .init(checkedAt: f.date))))
        #expect(model.detailState.response?.request == current)
        #expect(model.state.pending == nil && model.state.result == nil)
    }

    @Test func detailsForADifferentAccountCannotReplaceTheCurrentReadOrRearmApprovalConfirmation() async throws {
        let f = try PhoneFixture(), model = f.model
        model.connect(); await model.refresh()
        var board = f.approvalBoard; board.lanes[0].cards[0].id = "mr:1:2"
        await f.reply(board: board, capabilities: [RemoteMessage.detailsCapability])
        let card = board.cards[0], action = card.actions[0]
        let approval = try #require(model.prepareApproval(card: card, action: action))
        await model.requestDetails(card: card)
        let request = try #require(f.transports[0].sent.last?.detailRequest)
        board.account = "other@host"
        await model.refresh()
        await f.reply(board: board, capabilities: [RemoteMessage.detailsCapability])
        await f.transports[0].onMessage?(.init(type: .details, detailResponse: .init(request: request, status: .current, details: .init(checkedAt: f.date))))
        #expect(model.detailState.response == nil)
        await model.perform(card: card, action: action, approvalID: approval)
        #expect(f.transports[0].sent.allSatisfy { $0.type != .command })
    }
}

@MainActor private final class PhoneFixture {
    var date = Date()
    var transports: [PhoneTransport] = []
    var failSave = false
    var failConnection = false
    var saved: [RemotePairing] = []
    let pairing: RemotePairing
    var pendingRecovery: RemoteCommandRecovery?
    var recoveryFailure: String?
    lazy var model = makeModel()
    func makeModel() -> RemotePhoneModel {
        RemotePhoneModel(relayConfiguration: .init(rawOrigin: pairing.origin.absoluteString), loadPairing: { self.pairing }, savePairing: { if self.failSave { throw RemoteProtocolError.invalid }; self.saved.append($0) },
            loadRecovery: { if self.recoveryFailure == "read" { throw RemoteProtocolError.invalid }; return self.pendingRecovery },
            saveRecovery: { if self.recoveryFailure == "save" { throw RemoteProtocolError.invalid }; self.pendingRecovery = $0 },
            removeRecovery: { if self.recoveryFailure == "remove" { throw RemoteProtocolError.invalid }; self.pendingRecovery = nil },
            makeConnection: { _ in if self.failConnection { throw RemoteProtocolError.invalid }; let value = PhoneTransport(); self.transports.append(value); return value }, now: { self.date })
    }
    init() throws {
        let invitation = try RemotePairing.generate(origin: URL(string: "https://relay.example.org")!, access: String(repeating: "A", count: 43), now: date)
        pairing = try RemotePairing(url: invitation.deepLink, now: date)
    }
    var board: RemoteBoard {
        .init(hostSession: UUID(), account: "fixture", lanes: [.init(id: .own, cards: [
            .init(id: "card", title: "Fixture", project: "example", url: nil, head: "abc", actions: [.init(id: "done", kind: .markDone, token: "token")])
        ])])
    }
    var agentContextBoard: RemoteBoard {
        var board = board
        var card = RemoteCard(id: "mr:1:42:gh", title: "PR", project: "org/app",
            url: URL(string: "https://github.example.org/org/app/pull/42"),
            actions: [.init(id: RemoteCardChange.actionID, kind: .editCard, token: "card-token")])
        card.hasAgentContext = true
        board.lanes[0].cards = [card]
        return board
    }
    var approvalBoard: RemoteBoard {
        var board = board
        board.lanes[0].cards[0].actions = [.init(id: "approve", kind: .approve, token: "approval-token")]
        return board
    }
    func connectWithReviewerEditing() async -> (RemoteBoard, RemoteAction, PhoneTransport) {
        let action = RemoteAction(id: "editReviewers", kind: .editReviewers, token: "edit")
        var board = self.board
        board.lanes[0].cards[0].actions = [action]
        model.connect()
        await model.refresh()
        await reply(board: board, capabilities: [RemoteMessage.reviewerBatchCapability])
        return (board, action, transports[0])
    }
    func reply(board supplied: RemoteBoard? = nil, capabilities: [String]? = nil) async {
        let transport = transports.last!
        await transport.onMessage?(.init(type: .snapshot, challenge: transport.sent.last?.challenge, board: supplied ?? board, capabilities: capabilities))
    }
}

@MainActor private final class PhoneTransport: RemotePhoneTransport {
    var onMessage: (@MainActor (RemoteMessage) async -> Void)?
    var onStatus: (@MainActor (Bool, Bool) -> Void)?
    var sent: [RemoteMessage] = []
    var stopped = false
    var onCommand: ((RemoteCommand) async -> Void)?
    var onReviewerSearch: ((RemoteReviewerSearch) async -> Void)?
    var onAgentContextRequest: ((UUID) async -> Void)?
    var onDecisionRequest: ((UUID, RemoteBusinessDecisionRequest) async -> Void)?
    var sendBarrier: CheckedContinuation<Void, any Error>?
    var suspendSend = false
    func waitForReviewerSearch() async throws -> RemoteReviewerSearch {
        let deadline = ContinuousClock.now + .seconds(2)
        while sent.last?.reviewerSearch == nil, ContinuousClock.now < deadline { await Task.yield() }
        return try #require(sent.last?.reviewerSearch)
    }
    func start() {}
    func stop() { stopped = true; onStatus?(false, false) }
    func send(_ message: RemoteMessage) async throws {
        sent.append(message)
        if let command = message.command { await onCommand?(command) }
        if let search = message.reviewerSearch { await onReviewerSearch?(search) }
        if let request = message.businessDecisionRequest, let challenge = message.challenge {
            await onDecisionRequest?(challenge, request)
        }
        if message.type == .agentContextRequest, let challenge = message.challenge { await onAgentContextRequest?(challenge) }
        if suspendSend { try await withCheckedThrowingContinuation { sendBarrier = $0 } }
    }
}
