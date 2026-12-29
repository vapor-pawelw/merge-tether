import AppKit
import MergeTetherRemote
import SwiftUI
import Testing
@testable import MergeTether

@MainActor
struct NewReviewIntakeTests {
    private let host = "gitlab.example.test"
    private let todoJSON = #"[{"id":501,"action_name":"review_requested","target_type":"MergeRequest","target_url":"https://gitlab.example.test/group/repo/-/merge_requests/42","body":"Review please","state":"pending","created_at":"2026-11-06T10:00:00Z","project":{"id":1,"name_with_namespace":"Group / Repo","path_with_namespace":"group/repo"},"author":{"id":9,"username":"bob","name":"Bob"},"target":{"id":42,"iid":42,"title":"Add feature","state":"opened","author":{"id":9,"username":"bob","name":"Bob"}}}]"#
    private let mergeRequestJSON = #"{"id":4200,"project_id":1,"iid":42,"title":"Add feature","state":"opened","draft":false,"sha":"0123456789abcdef0123456789abcdef01234567","web_url":"https://gitlab.example.test/group/repo/-/merge_requests/42","source_branch":"feature","target_branch":"main","labels":[],"author":{"id":9,"username":"bob","name":"Bob"}}"#
    private var target: MRAutomationScope.Target { .init(host: host, username: "alice", projectID: 1, iid: 42) }

    private func fixture(preset: AutomationPreset, addDirectly: Bool = true, state: String = "opened",
                         reviewers: String? = nil, exactReadFails: Bool = false, owned: Bool = false,
                         gitLab: InMemoryGitLab? = nil,
                         cancelPolicyJob: @escaping @MainActor (UUID, SettingsManager) -> Void = {
                             AssistantAutomationRunner.cancel($0, settings: $1, origin: .policy)
                         },
                         body: (TodoMonitorService, SettingsManager) async throws -> Void) async throws {
        let name = "NewReviewIntakeTests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = SettingsManager(defaults: defaults)
        settings.automation.applyPreset(preset, for: .codex)
        settings.addNewReviewsToReviewed = addDirectly
        settings.save()
        let gitlab = gitLab ?? InMemoryGitLab()
        defer { gitlab.close() }
        gitlab.write("todos", todoJSON)
        let pair = #""id":9,"username":"bob","name":"Bob""#
        let requestJSON = owned ? mergeRequestJSON.replacingOccurrences(of: pair, with: #""id":7,"username":"alice","name":"Alice""#)
            : mergeRequestJSON
        let live = requestJSON.replacingOccurrences(of: #""state":"opened""#, with: #""state":"\#(state)""#)
        gitlab.write("merge-request", reviewers.map { "\(live.dropLast()),\"reviewers\":\($0)}" } ?? live)
        gitlab.handler = { [mergeRequestJSON] request in
            if request.arguments.first == "config" { return InMemoryGitLab.output(host) }
            if request.arguments.first == "auth" { return InMemoryGitLab.output(error: "Logged in to \(host) as alice") }
            if request.arguments.contains(where: { $0.hasPrefix("/todos?") }) { return try gitlab.response("todos") }
            if owned, request.endpoint.hasPrefix("/merge_requests?"), request.endpoint.contains("author_id=7") {
                return InMemoryGitLab.output("[\(requestJSON)]")
            }
            if !addDirectly, request.endpoint.hasPrefix("/merge_requests?scope=all&state=opened&reviewer_id=7") {
                return InMemoryGitLab.output("[\(mergeRequestJSON)]")
            }
            if request.endpoint == "/user" { return InMemoryGitLab.output(#"{"id":7,"username":"alice"}"#) }
            if request.endpoint == "/projects/1/merge_requests/42" {
                if exactReadFails { return InMemoryGitLab.output(error: "Read failed", code: 1) }
                return try gitlab.response("merge-request")
            }
            if request.endpoint == "/projects/group%2Frepo" {
                return InMemoryGitLab.output(#"{"id":1,"path_with_namespace":"group/repo"}"#)
            }
            if request.method == "POST" { return InMemoryGitLab.output("{}") }
            return InMemoryGitLab.output("[]")
        }
        let glab = gitlab.service(host: host, username: "alice")
        settings.glabPath = glab.glabPath
        settings.resolvedHost = host
        settings.onboardingCompleted = false
        let monitor = TodoMonitorService(settings: settings, glab: glab,
            notifications: NotificationService(authorization: { .denied }, post: { _ in }), cancelPolicyJob: cancelPolicyJob)
        defer { monitor.stopTimer() }
        await monitor.bootstrap()
        if !addDirectly {
            // This fixture keeps onboarding off to avoid the periodic timer. Explicitly
            // load the assignment catalog before exercising the Inbox preference.
            await monitor.refreshNow()
            monitor.attention.refresh(host: host, username: "alice", todos: monitor.visibleTodos)
            await monitor.refreshManually()
            try #require(settings.reviewAssignments.entries(host: host, username: "alice")?.map(\.request.iid) == [42])
        }
        try await body(monitor, settings)
    }

    @Test func hidingAnOwnedRequestPausesItsRulesAndRestoresItFromItsOwnLane() async throws {
        let gitlab = InMemoryGitLab()
        try await fixture(preset: .trusted, reviewers: "[]", owned: true, gitLab: gitlab) { monitor, settings in
            gitlab.write("todos", "[]")
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: gitlab.data("merge-request"))
            settings.mrLifecycleLedger.record(request, for: target)
            settings.automation.scope[target] = .forceOn
            settings.save()
            let row = try #require(monitor.boardSnapshot.own.first { $0.id == request.mergeRequestID })
            let account = "alice@\(host)"
            let card = RemoteCard(id: "mr:1:42", title: request.title, project: "group/repo", url: request.webURL)
            let context = try #require(RemoteCardActionContext(card: card, board: monitor.boardSnapshot, monitor: monitor))
            #expect(await context.execute(.remove) == .changed)
            #expect(!monitor.hasWorkInterruptedByHide(row.displayItem))
            #expect(await context.execute(.remove, includesOwnHide: true) == .completed)
            #expect(monitor.boardSnapshot.own.isEmpty && monitor.hiddenReviewAssignments.isEmpty)
            #expect(monitor.hiddenOwnMergeRequests.map(\.target) == [target])
            #expect(monitor.hiddenReviewNotifications.isEmpty)
            #expect(settings.automation.scope[target] == .forceOn)
            #expect(!settings.effectiveAutomationScope.resolve(target).active)
            #expect(!settings.permitsBoardAutomation(request.webURL, target: target))

            monitor.attention.refresh(host: host, username: target.username, todos: [])
            await monitor.refreshManually()
            #expect(monitor.hiddenOwnMergeRequests.map(\.target) == [target])
            #expect(monitor.boardSnapshot.own.isEmpty)
            let session = UUID()
            let board = RemoteBoardAdapter.board(monitor: monitor, session: session, account: account,
                includesCardActions: true, includesReviewBoard: true, includesOwnHide: true)
            let hidden = try #require(board.hiddenOwn?.first)
            #expect(hidden.automation == nil && hidden.canLeaveReview == nil)
            #expect(board.hiddenReviews?.isEmpty == true)
            let saved = try #require(monitor.hiddenOwnMergeRequests.first)
            #expect(monitor.restoreReviewedMergeRequests([saved]))
            #expect(settings.effectiveAutomationScope.resolve(target).active)
            #expect(settings.permitsBoardAutomation(request.webURL, target: target))
            #expect(monitor.hiddenOwnMergeRequests.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func hidingDuringWorkRequiresConsentAndStopsOnlyTheSelectedRequest(owned: Bool) async throws {
        let gitlab = InMemoryGitLab()
        var stopped: Set<UUID> = []
        try await fixture(preset: .manual, owned: owned, gitLab: gitlab, cancelPolicyJob: { id, _ in
            stopped.insert(id)
        }) { monitor, settings in
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: gitlab.data("merge-request"))
            let item = MergeRequestAttentionMonitor.Item(id: request.mergeRequestID, title: request.title,
                url: request.webURL, mergeRequest: request)
            let jobs = [42, 43].map { iid in
                AssistantAutomationRunner.Handoff(id: UUID(), key: .init(assistant: .codex,
                    work: .init(host: host, projectID: 1, iid: iid), username: target.username, workspace: "", access: .gitLabRead),
                    title: "Work", prompt: "Work", createdAt: .now, allowsPush: false, execution: .init(state: .running))
            }
            settings.assistantHandoffs = jobs
            #expect(monitor.hasWorkInterruptedByHide(item))
            #expect(!monitor.hideBoardMergeRequest(item))
            #expect(stopped.isEmpty && settings.ignoredMergeRequests.isEmpty)

            #expect(monitor.hideBoardMergeRequest(item, confirmedInterruption: true))
            #expect(stopped == [jobs[0].id])
            #expect(settings.ignoredMergeRequests == [target])
            #expect(monitor.undoableReviewRemovals.first?.reviews.map(\.target) == [target])
        }
    }

    @Test(arguments: [AutomationPreset.manual, .safe])
    func newReviewWaitsInReviewingUntilTheUserStartsIt(preset: AutomationPreset) async throws {
        try await fixture(preset: preset) { monitor, settings in
            settings.automation.startNewReviewsAutomatically = false
            await monitor.refreshNow()
            #expect(settings.automation.scope.isManaged(target))
            #expect(settings.newReviewTargets.contains(target))
            #expect(settings.automation.scope[target] == .paused && settings.heldNewReviewTargets.contains(target))
            #expect(monitor.otherTodos.isEmpty && settings.mrActionIntents.isEmpty)
            monitor.releaseNewReview(target)
            #expect(settings.automation.scope[target] == .inherit && !settings.newReviewTargets.contains(target))
            #expect(settings.heldNewReviewTargets.isEmpty)
        }
    }

    @Test(arguments: [AutomationPreset.manual, .safe])
    func newReviewsOnlyGetASeparateMoveGroupWhenAutomationIsConfigured(preset: AutomationPreset) async throws {
        try await fixture(preset: preset) { monitor, settings in
            settings.automation.startNewReviewsAutomatically = false
            await monitor.refreshManually()
            try checkManualReviewSection(monitor: monitor, settings: settings, automationEnabled: preset != .manual)
        }
    }

    private func checkManualReviewSection(monitor: TodoMonitorService, settings: SettingsManager, automationEnabled: Bool) throws {
        let other = MRAutomationScope.Target(host: host, username: "alice", projectID: 1, iid: 43)
        var requests: [GitLabMergeRequest] = []
        for entry in [target, other] {
            let json = entry == target ? mergeRequestJSON : mergeRequestJSON
                .replacingOccurrences(of: #""iid":42"#, with: #""iid":43"#)
                .replacingOccurrences(of: "merge_requests/42", with: "merge_requests/43")
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(json.utf8))
            requests.append(request)
            settings.mrLifecycleLedger.record(request, for: entry)
            monitor.trackReviewCandidate(entry, projectPath: request.webURL.gitLabProjectPath, markNew: entry == target)
        }
        settings.reviewAssignments.observe(requests, host: host, username: "alice", at: .now)
        settings.reviewAssignments.markSeen(other)
        let rows = monitor.boardSnapshot.reviewed
        let entries = CommandCenterBoardView.laneEntries(rows, automationOffExpanded: false,
            activity: { monitor.boardActivityGroup(for: $0) }, hasHumanAction: { _ in false })
        let current = try #require(rows.first { $0.id.iid == 42 })
        let visible = entries.map(\.id)
        let header = CommandCenterBoardView.LaneEntry.ID.manualSection(.newRequests, startingAt: current.id)
        #expect(visible.contains(.card(current.id)))
        if automationEnabled {
            #expect(visible.first == header)
        } else {
            #expect(visible == rows.map { .card($0.id) })
        }
        let remote = RemoteBoardAdapter.board(monitor: monitor, session: UUID(), account: "alice@\(host)",
            includesBoardOrder: true, includesReviewBoard: true)
        let new = try #require(remote.cards.first { $0.id == "mr:1:42" })
        let paused = try #require(remote.cards.first { $0.id == "mr:1:43" })
        #expect(new.boardTraits?.isNew == true && new.boardTraits?.isInactive == false)
        #expect(paused.boardTraits?.isInactive == automationEnabled)
        #expect(new.orderGroup != nil && paused.orderGroup != nil)
        if automationEnabled {
            #expect(new.orderGroup != paused.orderGroup)
            #expect(remote.orderSource(for: new) == nil)
        } else {
            #expect(new.orderGroup == paused.orderGroup)
        }
    }

    @Test func profilesThatStartNewReviewsKeepTheMergeRequestActive() async throws {
        try await fixture(preset: .trusted) { monitor, settings in
            await monitor.refreshNow()
            #expect(settings.newReviewTargets.contains(target))
            #expect(settings.automation.scope[target] == .inherit && settings.heldNewReviewTargets.isEmpty)
        }
    }

    @Test func aNewAssignmentArrivingAfterInboxRoutingStartsWithoutWaitingForAnotherTimer() async throws {
        let gitlab = InMemoryGitLab()
        try await fixture(preset: .safe, reviewers: #"[{"id":7,"username":"alice","name":"Alice"}]"#, gitLab: gitlab) { monitor, settings in
            gitlab.write("todos", "[]")
            await monitor.refreshNow()
            let original = try #require(gitlab.handler)
            gitlab.handler = { call in
                if call.endpoint.contains("/reviewers") {
                    return InMemoryGitLab.output(#"[{"user":{"id":7,"username":"alice"},"state":"unreviewed"}]"#)
                }
                if call.endpoint.hasSuffix("/approvals") {
                    return InMemoryGitLab.output(#"{"approved_by":[],"approvals_required":1,"approvals_left":1}"#)
                }
                return try await original(call)
            }
            var launched: [UUID] = []
            monitor.mrTodoRouter = MergeRequestTodoRouter(settings: settings, glab: monitor.glab, canAutomate: { true },
                launcher: { intent, manual in
                    #expect(!manual && intent.target == target)
                    launched.append(intent.id)
                    return UUID()
                })
            var catalog = settings.reviewAssignments
            catalog.observe([], host: host, username: "alice", at: .now)
            let mr = try JSONDecoder().decode(GitLabMergeRequest.self, from: gitlab.data("merge-request"))
            catalog.observe([mr], host: host, username: "alice", at: .now)
            monitor.attention.onReviewAssignmentsObserved?(catalog, host, "alice")
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while launched.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            #expect(launched.count == 1)
            #expect(!gitlab.requests.contains { $0.method != "GET" })
        }
    }

    @Test func claimingAnAssignmentCannotAcknowledgeThePreviousAccountsReviewRequest() async throws {
        let gitlab = InMemoryGitLab()
        try await fixture(preset: .trusted, exactReadFails: true, gitLab: gitlab) { monitor, settings in
            await monitor.refreshNow()
            try #require(monitor.currentAccountTodos.map(\.id) == [501])
            let assignee = #"{"id":11,"username":"carol","name":"Carol"}"#
            let assigned = "\(mergeRequestJSON.dropLast()),\"assignees\":[\(assignee)]}"
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(assigned.utf8))
            gitlab.handler = { command in
                if command.endpoint == "/user" { return InMemoryGitLab.output(assignee) }
                if command.endpoint == "/projects/1/merge_requests/42" { return InMemoryGitLab.output(assigned) }
                return InMemoryGitLab.output("[]")
            }
            _ = try await monitor.glab.refreshAuthenticatedAccount()
            let claimed = MRAutomationScope.Target(host: host, username: "carol", projectID: 1, iid: 42)
            settings.ignoredMergeRequests.insert(claimed)
            try #require(monitor.currentAccountTodos.isEmpty && settings.automaticPublicWritesAllowed)

            #expect(await monitor.confirmAssignedOwnership(of: request))

            #expect(!settings.routedMRTodoReceipts.contains { $0.target == claimed })
            #expect(gitlab.requests.allSatisfy { $0.method != "POST" })
        }
    }

    @Test(arguments: [false, true], ["opened", "closed", "merged"])
    func leavingReviewUpdatesGitLabMembershipOnlyWhenConfirmed(gitLabAccepts: Bool, state: String) async throws {
        let name = "LeaveReview-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = SettingsManager(defaults: defaults)
        settings.automation.applyPreset(.manual, for: .codex)
        settings.addNewReviewsToReviewed = true
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        let other = #"{"id":11,"username":"charlie","name":"Charlie"}"#
        let me = #"{"id":7,"username":"alice","name":"Alice"}"#
        let live = mergeRequestJSON.replacingOccurrences(of: #""state":"opened""#, with: #""state":"\#(state)""#)
        let assigned = "\(live.dropLast()),\"reviewers\":[\(me),\(other)]}"
        let unassigned = "\(live.dropLast()),\"reviewers\":[\(other)]}"
        let assignedRequest = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(assigned.utf8))
        let hidden = !assignedRequest.isOpen
        if hidden {
            try #require(settings.hideReviewedMergeRequest(.init(
                target: target, title: assignedRequest.title, url: assignedRequest.webURL)))
        }
        gitlab.write("merge-request", assigned)
        gitlab.handler = { request in
            if request.arguments.first == "config" { return InMemoryGitLab.output(self.host) }
            if request.arguments.first == "auth" { return InMemoryGitLab.output(error: "Logged in to \(self.host) as alice") }
            if request.endpoint == "/user" { return InMemoryGitLab.output(me) }
            if request.endpoint == "/projects/1/merge_requests/42" { return try gitlab.response("merge-request") }
            if request.endpoint.hasPrefix("/merge_requests?scope=all&state=opened&reviewer_id=7") {
                return InMemoryGitLab.output(!hidden && gitlab.text("merge-request") == assigned ? "[\(assigned)]" : "[]")
            }
            if request.endpoint == "graphql" {
                #expect(request.arguments.contains("username=alice"))
                #expect(request.arguments.contains("mode=REMOVE"))
                guard gitLabAccepts else {
                    return InMemoryGitLab.output(#"{"errors":[{"message":"Permission denied"}]}"#)
                }
                gitlab.write("merge-request", unassigned)
                return InMemoryGitLab.output(#"{"data":{"mergeRequestSetReviewers":{"mergeRequest":{"iid":"42"},"errors":[]}}}"#)
            }
            return InMemoryGitLab.output("[]")
        }
        let glab = gitlab.service(host: host, username: "alice")
        settings.glabPath = glab.glabPath
        settings.resolvedHost = host
        let monitor = TodoMonitorService(settings: settings, glab: glab,
            notifications: NotificationService(authorization: { .denied }, post: { _ in }))
        defer { monitor.stopTimer() }
        await monitor.bootstrap()
        settings.onboardingCompleted = true
        await monitor.refreshManually()
        let board = monitor.boardSnapshot
        let request = try #require(hidden ? monitor.hiddenReviewAssignments.first?.request : board.reviewed.first?.displayRequest)
        let revision = glab.accountRevision

        let otherRemoval = ReviewerChange(.remove, reviewerID: 11, username: "charlie")
        #expect(await monitor.changeReviewers([otherRemoval], of: request, accountRevision: revision) == .changed)
        await #expect(throws: CancellationError.self) {
            try await glab.changeMergeRequestReviewers([otherRemoval], of: request,
                host: host, username: "alice", shouldProceed: { true })
        }
        #expect(gitlab.requests.allSatisfy { $0.endpoint != "graphql" })

        let outcome: RemoteCommandResult.Status
        if hidden {
            outcome = await monitor.leaveReview(request, accountRevision: revision)
        } else {
            let row = try #require(board.reviewed.first)
            var card = RemoteBoardAdapter.card(row.item, account: "alice@\(host)")
            let context = try #require(RemoteCardActionContext(card: card, board: board, monitor: monitor))
            context.project(&card)
            #expect(card.canRemoveFromBoard == true && card.canLeaveReview == true)
            outcome = await context.execute(.leaveReview)
        }
        #expect(outcome == (gitLabAccepts ? .completed : .uncertain))
        #expect(gitlab.requests.filter { $0.endpoint == "graphql" }.count == 1)
        #expect(monitor.boardSnapshot.reviewed.isEmpty == (hidden || gitLabAccepts))
        #expect(monitor.hiddenReviewAssignments.isEmpty == (!hidden || gitLabAccepts))
        #expect(settings.ignoredMergeRequests.contains(target) == (hidden && !gitLabAccepts))

        if gitLabAccepts {
            #expect(monitor.boardSnapshot.otherMergeRequests.isEmpty)
            let live = try await glab.fetchMergeRequest(projectID: 1, iid: 42, host: host)
            #expect(live.reviewers?.map(\.username) == ["charlie"])
            gitlab.write("merge-request", assigned)
            await monitor.refreshManually()
            if !hidden { #expect(monitor.boardSnapshot.reviewed.first?.id.iid == 42) }
            #expect(!settings.ignoredMergeRequests.contains(target))
        }
    }

    @Test(arguments: [false, true])
    func macCardClearsNewOnFirstClickAndOpensDetailsOnNextClick(confirmedAssignment: Bool) async throws {
        try await fixture(preset: .manual) { monitor, settings in
            settings.automation.startNewReviewsAutomatically = false
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(mergeRequestJSON.utf8))
            settings.newReviewTargets.remove(target)
            monitor.trackReviewCandidate(target, projectPath: request.webURL.gitLabProjectPath, markNew: !confirmedAssignment)
            if confirmedAssignment {
                settings.reviewAssignments.observe([], host: host, username: "alice", at: Date())
                settings.reviewAssignments.observe([request], host: host, username: "alice", at: Date())
            }

            let item = MergeRequestAttentionMonitor.Item(id: .init(projectID: request.projectID, iid: request.iid),
                title: request.title, url: request.webURL, mergeRequest: request)
            @MainActor func row() -> MergeRequestBoardSnapshot.Row {
                let assignedAt = settings.reviewAssignments.entries(host: host, username: "alice")?
                    .first { $0.request.iid == request.iid }?.newSince
                return .init(item: item, latestJob: nil, intents: [], newReviewAssignedAt: assignedAt)
            }

            var detailsOpened = 0
            let newRow = row()
            #expect((newRow.newReviewAssignedAt != nil) == confirmedAssignment)
            try #require(monitor.isNewReviewAssignment(newRow))
            let optionClick = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: .zero,
                modifierFlags: .option, timestamp: 0, windowNumber: 0, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 0))
            var openedURLs: [URL] = []
            let openURL = OpenURLAction { url in
                openedURLs.append(url)
                return .handled
            }
            let newCard = CommandCenterMRCard(row: newRow, monitor: monitor) { detailsOpened += 1 }
            BoardCardActivation.perform(gitLabURL: newRow.displayURL, event: optionClick,
                openURL: openURL, onActivate: newCard.activate)
            #expect(openedURLs == [request.webURL])
            #expect(detailsOpened == 0)
            try #require(monitor.isNewReviewAssignment(row()))

            BoardCardActivation.perform(gitLabURL: newRow.displayURL, event: nil,
                openURL: openURL, onActivate: newCard.activate)

            #expect(detailsOpened == 0)
            #expect(settings.heldNewReviewTargets.contains(target))
            let seenRow = row()
            #expect(!monitor.isNewReviewAssignment(seenRow))

            CommandCenterMRCard(row: seenRow, monitor: monitor) { detailsOpened += 1 }.activate()
            #expect(detailsOpened == 1)
        }
    }

    @Test(arguments: [false, true])
    func phoneSharesTheNewBadgeAndCanAcknowledgeTheSameAssignment(confirmedAssignment: Bool) async throws {
        try await fixture(preset: .manual) { monitor, settings in
            settings.automation.startNewReviewsAutomatically = false
            await monitor.refreshManually()
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(mergeRequestJSON.utf8))
            settings.mrLifecycleLedger.record(request, for: target)
            settings.newReviewTargets.remove(target)
            monitor.trackReviewCandidate(target, projectPath: request.webURL.gitLabProjectPath, markNew: !confirmedAssignment)
            settings.reviewAssignments.observe([], host: host, username: "alice", at: Date())
            settings.reviewAssignments.observe([request], host: host, username: "alice", at: Date())
            if !confirmedAssignment { settings.reviewAssignments.markSeen(target) }
            let session = UUID()
            let account = "alice@\(host)"
            @MainActor func phoneBoard(_ supportsReviewBoard: Bool = true) -> RemoteBoard {
                RemoteBoardAdapter.board(monitor: monitor, session: session, account: account,
                    includesReviewBoard: supportsReviewBoard)
            }
            let legacy = try #require(phoneBoard(false).cards.first { $0.id == "mr:1:42" })
            #expect(legacy.boardTraits == nil)
            #expect(legacy.actions.allSatisfy { $0.id != RemoteAction.reviewSeenID })
            let board = phoneBoard()
            let isCurrent = !board.partial
            try #require(isCurrent)
            let card = try #require(board.cards.first { $0.id == "mr:1:42" })
            #expect(card.boardTraits?.isNew == true)
            let seen = try #require(card.actions.first { $0.id == RemoteAction.reviewSeenID })
            #expect(RemoteBoardAdapter.acknowledgeReviewAssignment(card, action: seen, monitor: monitor, account: "other@\(host)") == .changed)
            #expect(phoneBoard().cards.first { $0.id == card.id }?.boardTraits?.isNew == true)
            #expect(RemoteBoardAdapter.acknowledgeReviewAssignment(card, action: seen, monitor: monitor, account: account) == .completed)
            #expect(!settings.newReviewTargets.contains(target))
            #expect(settings.heldNewReviewTargets.contains(target))
            #expect(phoneBoard().cards.first { $0.id == card.id }?.boardTraits?.isNew == false)
            #expect(RemoteBoardAdapter.acknowledgeReviewAssignment(card, action: seen, monitor: monitor, account: account) == .changed)
            if !confirmedAssignment {
                monitor.trackReviewCandidate(target, projectPath: request.webURL.gitLabProjectPath, markNew: true)
                #expect(phoneBoard().cards.first { $0.id == card.id }?.boardTraits?.isNew == true)
                #expect(RemoteBoardAdapter.acknowledgeReviewAssignment(card, action: seen, monitor: monitor, account: account) == .changed)
            }
        }
    }

    @Test func hiddenReviewAssignmentsCacheTracksSettingsAndAccountChanges() async throws {
        try await fixture(preset: .manual) { monitor, settings in
            await monitor.refreshNow()
            let first = MRAutomationScope.Target(host: host, username: "alice", projectID: 2, iid: 5)
            let second = target
            func review(_ target: MRAutomationScope.Target, path: String) throws -> HiddenReview {
                .init(target: target, title: "MR \(target.iid ?? 0)",
                      url: try #require(URL(string: "https://\(host)/\(path)/-/merge_requests/\(target.iid ?? 0)")))
            }
            try #require(settings.hideReviewedMergeRequest(review(second, path: "group/repo")))
            try #require(settings.hideReviewedMergeRequest(review(first, path: "group/alpha")))
            #expect(monitor.hiddenReviewAssignments.map(\.target) == [first, second])
            #expect(monitor.hiddenReviewAssignments.map(\.target) == [first, second])

            #expect(settings.restoreHiddenReviews([first]))
            #expect(monitor.hiddenReviewAssignments.map(\.target) == [second])

            monitor.glab.currentUsername = "carol"
            #expect(monitor.hiddenReviewAssignments.isEmpty)
        }
    }

    @Test func knownFinishedHiddenReviewsStayHiddenWithoutRestore() async throws {
        try await fixture(preset: .manual) { monitor, settings in
            await monitor.refreshNow()
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(mergeRequestJSON.utf8))
            try #require(settings.hideReviewedMergeRequest(.init(target: target, title: request.title, url: request.webURL)))
            settings.mrLifecycleLedger.record(request, for: target)
            #expect(monitor.hiddenReviewAssignments.map(\.target) == [target])

            let closedJSON = mergeRequestJSON.replacingOccurrences(of: #""state":"opened""#, with: #""state":"closed""#)
            let closed = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(closedJSON.utf8))
            settings.mrLifecycleLedger.record(closed, for: target)
            #expect(monitor.hiddenReviewAssignments.map(\.target) == [target])
            let hidden = try #require(monitor.hiddenReviewAssignments.first)
            #expect(!monitor.restoreReviewedMergeRequests([hidden]))
        }
    }

    @Test(arguments: ["merged", "closed"])
    func assignedFinishedHiddenReviewsSurviveRefreshAndManualAddReportsTheirState(_ state: String) async throws {
        try await fixture(preset: .manual, state: state, reviewers: #"[{"id":7,"username":"alice","name":"Alice"}]"#) { monitor, settings in
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(mergeRequestJSON.utf8))
            let hidden = HiddenReview(target: target, title: request.title, url: request.webURL)
            try #require(settings.hideFilteredReviews([hidden]))
            let savedHide = try #require(settings.hiddenReviewDetails[target])
            #expect(monitor.hiddenReviewAssignments.map(\.target) == [target])
            #expect(monitor.hiddenReviewNotifications.map(\.target) == [target])

            monitor.attention.refresh(host: host, username: target.username, todos: [])
            await monitor.refreshManually()
            let current = try #require(monitor.hiddenReviewAssignments.first)
            #expect(current.target == target)
            #expect(current.request?.state.rawValue == state)
            #expect(!monitor.canRestoreHiddenReview(current))
            #expect(monitor.hiddenReviewNotifications.isEmpty)
            #expect(!monitor.restoreReviewedMergeRequests([savedHide]))
            #expect(settings.ignoredMergeRequests.contains(target))

            let phone = RemoteBoardAdapter.board(monitor: monitor, session: UUID(), account: "alice@\(host)",
                includesReviewBoard: true)
            let phoneCard = try #require(phone.hiddenReviews?.first)
            #expect(phoneCard.url == request.webURL)
            #expect(phoneCard.actions.isEmpty)

            for (address, projectID) in [(request.webURL.absoluteString, Int?.none), ("!42", 1)] {
                do {
                    _ = try await monitor.addManagedMergeRequest(from: address, projectID: projectID)
                    Issue.record("A finished merge request must not be added")
                } catch {
                    #expect((error as? MergeRequestFinishedState)?.rawValue == state)
                }
            }
            #expect(settings.ignoredMergeRequests.contains(target))
        }
    }

    @Test(arguments: [false, true])
    func toolbarAddRequiresReviewerAssignmentBeforeTracking(useNumber: Bool) async throws {
        let gitlab = InMemoryGitLab()
        try await fixture(preset: .manual, reviewers: "[]", gitLab: gitlab) { monitor, settings in
            let address = useNumber ? "!42" : "https://\(host)/group/repo/-/merge_requests/42"
            let requestCount = gitlab.requests.count
            await #expect(throws: TodoMonitorService.ReviewerAssignmentConfirmation.self) {
                try await monitor.addManagedMergeRequest(from: address, projectID: useNumber ? 1 : nil)
            }
            #expect(gitlab.requests.dropFirst(requestCount).allSatisfy {
                $0.method == "GET" && $0.endpoint != "graphql" && !$0.endpoint.hasPrefix("/todos?")
            })
            #expect(!settings.automation.scope.isManaged(target))
            #expect(settings.mrLifecycleLedger.request(for: target) == nil)
            #expect(monitor.boardSnapshot.reviewed.isEmpty)
        }
    }

    @Test func toolbarAddShowsAnAssignedMergeRequestImmediately() async throws {
        let reviewer = #"[{"id":7,"username":"alice","name":"Alice"}]"#
        let gitlab = InMemoryGitLab()
        try await fixture(preset: .manual, reviewers: reviewer, gitLab: gitlab) { monitor, settings in
            let olderReadStartedAt = Date()
            settings.reviewAssignments.observe([], host: host, username: target.username, at: olderReadStartedAt)
            let requestCount = gitlab.requests.count
            let request = try await monitor.addManagedMergeRequest(from: "!42", projectID: 1)

            #expect(settings.automation.scope.isManaged(target))
            #expect(monitor.boardSnapshot.reviewed.map(\.id) == [request.mergeRequestID])
            #expect(gitlab.requests.dropFirst(requestCount).allSatisfy {
                $0.endpoint == "/user" || $0.endpoint == "/projects/1/merge_requests/42"
            })

            settings.reviewAssignments.observe([], host: host, username: target.username, at: olderReadStartedAt)
            #expect(monitor.boardSnapshot.reviewed.map(\.id) == [request.mergeRequestID])
            settings.reviewAssignments.observe([], host: host, username: target.username, at: .distantFuture)
            #expect(monitor.boardSnapshot.reviewed.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func toolbarAddWaitsForGitLabToConfirmSelfAssignment(assignedByGitLab: Bool) async throws {
        let other = #"{"id":11,"username":"charlie","name":"Charlie"}"#
        let alice = #"{"id":7,"username":"alice","name":"Alice"}"#
        let gitlab = InMemoryGitLab()
        try await fixture(preset: .manual, reviewers: "[\(other)]", gitLab: gitlab) { monitor, settings in
            let baseline = try #require(gitlab.handler)
            gitlab.handler = { call in
                guard call.endpoint == "graphql" else { return try await baseline(call) }
                #expect(call.arguments.contains("mode=APPEND"))
                #expect(call.arguments.contains("username=alice"))
                #expect(call.arguments.contains("projectPath=group/repo"))
                #expect(call.arguments.contains("iid=42"))
                if assignedByGitLab {
                    gitlab.write("merge-request", "\(mergeRequestJSON.dropLast()),\"reviewers\":[\(other),\(alice)]}")
                }
                return InMemoryGitLab.output(#"{"data":{"mergeRequestSetReviewers":{"mergeRequest":{"iid":"42"},"errors":[]}}}"#)
            }
            let confirmation = try await toolbarReviewerConfirmation(monitor)

            if assignedByGitLab {
                let request = try await monitor.assignSelfAndAddMergeRequest(confirmation)
                #expect(request.reviewers?.map(\.id) == [11, 7])
                #expect(settings.automation.scope.isManaged(target))
                #expect(monitor.boardSnapshot.reviewed.map(\.id) == [request.mergeRequestID])
                _ = try await monitor.assignSelfAndAddMergeRequest(confirmation)
            } else {
                await #expect(throws: GlabError.self) { try await monitor.assignSelfAndAddMergeRequest(confirmation) }
                #expect(!settings.automation.scope.isManaged(target))
                #expect(monitor.boardSnapshot.reviewed.isEmpty)
            }
            #expect(gitlab.requests.filter { $0.endpoint == "graphql" }.count == 1)
        }
    }

    @Test(arguments: ["noListing", "newSource", "existingAssignment", "newAssignment"])
    func addingAnAssignedRequestBeforeTheNextPollKeepsOnlyNewAssignmentsEligible(_ scenario: String) async throws {
        let gitlab = InMemoryGitLab()
        try await fixture(preset: .manual, reviewers: #"[{"id":7,"username":"alice","name":"Alice"}]"#,
                          gitLab: gitlab) { monitor, settings in
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: gitlab.data("merge-request"))
            if scenario != "noListing" {
                settings.reviewAssignments.observe(scenario == "existingAssignment" ? [request] : [],
                    host: host, username: target.username, at: .now, boardFilter: scenario == "newSource" ? .none : .all)
            }
            _ = try await monitor.addManagedMergeRequest(from: "!42", projectID: 1)
            settings.reviewAssignments.observe([request], host: host, username: target.username, at: .now)
            let saved = try JSONDecoder().decode(ReviewAssignmentLedger.self, from: JSONEncoder().encode(settings.reviewAssignments))
            #expect(saved.initialReview(for: target)?.reviewerID == (scenario == "newAssignment" ? 7 : nil))
            #expect(settings.mrActionIntents.isEmpty)
        }
    }

    @Test(arguments: [true, false], [true, false])
    func joiningAReviewFromTheToolbarStartsOnceWithoutAPendingTodo(automatic: Bool, hasListing: Bool) async throws {
        let gitlab = InMemoryGitLab()
        try await fixture(preset: .trusted, reviewers: "[]", gitLab: gitlab) { monitor, settings in
            gitlab.write("todos", "[]")
            settings.automation.startNewReviewsAutomatically = automatic
            if hasListing {
                settings.reviewAssignments.observe([], host: host, username: target.username, at: .now)
                await monitor.refreshNow()
            }
            let original = try #require(gitlab.handler)
            gitlab.handler = { call in
                if call.endpoint == "graphql" {
                    gitlab.write("merge-request", "\(mergeRequestJSON.dropLast())," +
                        #""reviewers":[{"id":7,"username":"alice","name":"Alice"}],"merge_when_pipeline_succeeds":true}"#)
                    return InMemoryGitLab.output(#"{"data":{"mergeRequestSetReviewers":{"mergeRequest":{"iid":"42"},"errors":[]}}}"#)
                }
                if call.endpoint.hasPrefix("/merge_requests?scope=all&state=opened&reviewer_id=7") {
                    return InMemoryGitLab.output("[\(gitlab.text("merge-request"))]")
                }
                if call.endpoint.contains("/reviewers") {
                    return InMemoryGitLab.output(#"[{"user":{"id":7,"username":"alice"},"state":"unreviewed"}]"#)
                }
                if call.endpoint.hasSuffix("/approvals") {
                    return InMemoryGitLab.output(#"{"approved_by":[],"approvals_required":2,"approvals_left":2}"#)
                }
                return try await original(call)
            }
            var launches: [MRTodoIntent] = []
            monitor.mrTodoRouter = MergeRequestTodoRouter(settings: settings, glab: monitor.glab, canAutomate: { true },
                launcher: { intent, manual in
                    #expect(!manual)
                    launches.append(intent)
                    return UUID()
                })

            let confirmation = try await toolbarReviewerConfirmation(monitor)
            let confirmed = try await monitor.assignSelfAndAddMergeRequest(confirmation)
            let assignment = try #require(settings.reviewAssignments.initialReview(for: target))
            if automatic {
                let deadline = ContinuousClock.now.advanced(by: .seconds(2))
                while launches.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
                #expect(launches.count == 1)
            }
            _ = try await monitor.addManagedMergeRequest(from: "!42", projectID: 1)
            settings.reviewAssignments.observe([confirmed], host: host, username: target.username, at: .now)
            #expect(settings.reviewAssignments.initialReview(for: target) == assignment)
            await monitor.refreshNow()
            await monitor.refreshNow()

            #expect(launches.count == (automatic ? 1 : 0))
            if automatic {
                let intent = try #require(launches.first)
                #expect(intent.kind == .review && intent.target == target && intent.headSHA == confirmed.sha)
                #expect(intent.reviewAssignment?.reviewerID == 7 && intent.sourceEvents.isEmpty)
            }
            #expect(settings.routedMRTodoReceipts.isEmpty)
        }
    }

    @Test func toolbarAssignmentConsentExpiresWhenTheAccountChanges() async throws {
        let gitlab = InMemoryGitLab()
        try await fixture(preset: .manual, reviewers: "[]", gitLab: gitlab) { monitor, settings in
            let confirmation = try await toolbarReviewerConfirmation(monitor)
            monitor.glab.currentUsername = "bob"

            await #expect(throws: CancellationError.self) { try await monitor.assignSelfAndAddMergeRequest(confirmation) }
            #expect(!gitlab.requests.contains { $0.endpoint == "graphql" })
            #expect(!settings.automation.scope.isManaged(target))
        }
    }

    @Test func toolbarAddsAnOwnMergeRequestWithoutReviewerAssignment() async throws {
        let gitlab = InMemoryGitLab()
        try await fixture(preset: .manual, gitLab: gitlab) { monitor, settings in
            let own = mergeRequestJSON.replacingOccurrences(
                of: #""id":9,"username":"bob","name":"Bob""#,
                with: #""id":7,"username":"alice","name":"Alice""#)
            gitlab.write("merge-request", own)

            let request = try await monitor.addManagedMergeRequest(from: "!42", projectID: 1)

            #expect(settings.automation.scope.isManaged(target))
            #expect(monitor.boardSnapshot.own.map(\.id) == [request.mergeRequestID])
            #expect(!gitlab.requests.contains { $0.endpoint == "graphql" })
        }
    }

    private func toolbarReviewerConfirmation(_ monitor: TodoMonitorService) async throws -> TodoMonitorService.ReviewerAssignmentConfirmation {
        do {
            _ = try await monitor.addManagedMergeRequest(from: "!42", projectID: 1)
        } catch let confirmation as TodoMonitorService.ReviewerAssignmentConfirmation {
            return confirmation
        }
        throw GlabError.unknown("Expected reviewer assignment confirmation")
    }

    @Test func anOpenHideIsStillExplicitlyRestorableWhenTheAssignmentListOmitsIt() async throws {
        try await fixture(preset: .manual) { monitor, settings in
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(mergeRequestJSON.utf8))
            let hidden = HiddenReview(target: target, title: request.title, url: request.webURL)
            try #require(settings.hideReviewedMergeRequest(hidden))
            monitor.attention.refresh(host: host, username: target.username, todos: [])
            await monitor.refreshManually()
            let current = try #require(monitor.hiddenReviewAssignments.first)
            #expect(monitor.restoreReviewedMergeRequests([current]))
            #expect(!settings.ignoredMergeRequests.contains(target))
        }
    }

    @Test(arguments: ["opened", "closed", "merged"])
    func anExactReadWithoutTheAssignedReviewerRemovesTheHide(_ state: String) async throws {
        try await fixture(preset: .manual, state: state, reviewers: "[]") { monitor, settings in
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(mergeRequestJSON.utf8))
            try #require(settings.hideFilteredReviews([.init(target: target, title: request.title, url: request.webURL)]))
            monitor.attention.refresh(host: host, username: target.username, todos: [])
            await monitor.refreshManually()

            #expect(monitor.hiddenReviewAssignments.isEmpty)
            #expect(monitor.hiddenReviewNotifications.isEmpty)
            #expect(!settings.ignoredMergeRequests.contains(target))
        }
    }

    @Test(arguments: [false, true])
    func aMissingAssignmentRowWithoutReviewerEvidenceKeepsTheHide(exactReadFails: Bool) async throws {
        try await fixture(preset: .manual, state: "closed", exactReadFails: exactReadFails) { monitor, settings in
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(mergeRequestJSON.utf8))
            try #require(settings.hideReviewedMergeRequest(.init(target: target, title: request.title, url: request.webURL)))
            monitor.attention.refresh(host: host, username: target.username, todos: [])
            await monitor.refreshManually()

            #expect(monitor.hiddenReviewAssignments.map(\.target) == [target])
            #expect(settings.ignoredMergeRequests.contains(target))
        }
    }

    @Test func disablingDirectAddingKeepsTheCandidateInTheInbox() async throws {
        try await fixture(preset: .trusted, addDirectly: false) { monitor, settings in
            await monitor.refreshNow()
            #expect(!settings.automation.scope.isManaged(target) && settings.newReviewTargets.isEmpty)
            #expect(monitor.boardSnapshot.reviewed.isEmpty)
            #expect(monitor.boardSnapshot.proposals.map(\.target) == [target])
        }
    }

    @Test func addingFromTheInboxTracksWithoutNewMarkOrWork() async throws {
        try await fixture(preset: .manual, addDirectly: false) { monitor, settings in
            await monitor.refreshNow()
            let proposal = try #require(monitor.boardSnapshot.proposals.first)
            await monitor.addReviewCandidate(proposal)
            #expect(settings.automation.scope.isManaged(target) && settings.newReviewTargets.isEmpty)
            #expect(settings.automation.scope[target] == .paused && settings.mrActionIntents.isEmpty)
            #expect(monitor.boardSnapshot.reviewed.map(\.id.iid) == [42])
        }
    }

    @Test(arguments: [AutomationPreset.manual, .safe, .trusted])
    func inboxOffersAddAndHandleOnlyWhenAutomationWouldTakeTheReviewOver(preset: AutomationPreset) async throws {
        try await fixture(preset: preset, addDirectly: false) { monitor, settings in
            #expect(monitor.automationHandlesNewReview(projectPath: "group/repo") == (preset != .manual))
            settings.automation.startNewReviewsAutomatically = false
            #expect(!monitor.automationHandlesNewReview(projectPath: "group/repo"))
        }
    }

    @Test(arguments: [AutomationPreset.safe, .trusted, .full])
    func profilesStartNewReviewsAutomaticallyExceptManual(preset: AutomationPreset) throws {
        var configuration = AutomationSettings()
        configuration.applyPreset(preset, for: .codex)
        #expect(configuration.startNewReviewsAutomatically && configuration.matchingPreset == preset)
        configuration.startNewReviewsAutomatically = false
        #expect(configuration.matchingPreset == nil)
        configuration.applyPreset(.manual, for: .codex)
        #expect(!configuration.startNewReviewsAutomatically)
    }

    @Test func legacySettingsInheritTheProfileDefault() throws {
        let enabled = try JSONDecoder().decode(AutomationSettings.self,
            from: Data(#"{"packageDecision":"enabled","baselinePreset":"safe"}"#.utf8))
        let disabled = try JSONDecoder().decode(AutomationSettings.self,
            from: Data(#"{"packageDecision":"disabled","baselinePreset":"manual"}"#.utf8))
        #expect(enabled.startNewReviewsAutomatically && !disabled.startNewReviewsAutomatically)
        let confirmation = try JSONDecoder().decode(AutomationSettings.self,
            from: Data(#"{"packageDecision":"enabled","requireReviewStartConfirmation":true}"#.utf8))
        #expect(!confirmation.startNewReviewsAutomatically)
        let saved = try JSONEncoder().encode(confirmation)
        let settings = try #require(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        #expect(settings["startNewReviewsAutomatically"] as? Bool == false)
        #expect(settings["requireReviewStartConfirmation"] == nil)
        let roundTrip = try JSONDecoder().decode(AutomationSettings.self, from: saved)
        #expect(roundTrip.requireReviewStartConfirmation)

        let profile = AutomationProfileSnapshot(confirmation)
        let profileJSON = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(profile)) as? [String: Any])
        #expect(profileJSON["startNewReviews"] as? Bool == false)
        #expect(profileJSON["reviewStartConfirmation"] == nil)

        var legacyProfile = profileJSON
        legacyProfile.removeValue(forKey: "startNewReviews")
        legacyProfile["reviewStartConfirmation"] = true
        let storedProfile = try JSONDecoder().decode(AutomationProfileSnapshot.self,
            from: JSONSerialization.data(withJSONObject: legacyProfile))
        var restored = enabled
        storedProfile.normalizingReviewStart().apply(to: &restored)
        #expect(!restored.startNewReviewsAutomatically)
    }
}
