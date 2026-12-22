import Foundation
import MergeTetherRemote
import Testing
@testable import MergeTether

@MainActor
struct IncomingReviewFilterTests {
    private let host = "gitlab.example.test"
    private let username = "me"

    private func target(_ iid: Int, username: String = "me") -> MRAutomationScope.Target {
        .init(host: host, username: username, projectID: 1, iid: iid)
    }

    private func todoJSON(_ iid: Int, id: Int) -> String {
        #"[{"id":\#(id),"action_name":"review_requested","target_type":"MergeRequest","target_url":"https://gitlab.example.test/group/repo/-/merge_requests/\#(iid)","body":"Review","state":"pending","created_at":"2026-01-01T00:00:00Z","project":{"id":1,"name_with_namespace":"Group / Repo","path_with_namespace":"group/repo"},"author":{"id":9,"username":"request-bot","name":"Request bot"},"target":{"id":10,"iid":\#(iid),"title":"Example","state":"opened","draft":false}}]"#
    }

    private func todo(_ iid: Int, id: Int) throws -> Todo {
        try GlabService.decodeTodos(Data(todoJSON(iid, id: id).utf8))[0]
    }

    @Test func interruptedInboxCandidateSurvivesRestartAndIsReleasedToTheCorrectAccount() throws {
        let suite = "IncomingReviewFilter.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        let todo = try todo(2, id: 20)
        var ledger = settings.reviewAssignments
        ledger.observeInboxForFiltering([todo], host: host, username: username, enabled: true, excluding: [])
        #expect(ledger.incomingReviewFilter.suppresses(target(2)))
        #expect(settings.saveReviewAssignments(ledger))

        let restarted = SettingsManager(defaults: defaults)
        var recovered = restarted.reviewAssignments
        #expect(recovered.incomingReviewFilter.suppresses(target(2)))
        let released = recovered.incomingReviewFilter.releaseInterrupted()
        #expect(released)
        #expect(!recovered.incomingReviewFilter.suppresses(target(2)))
        #expect(recovered.incomingReviewFilter.notice(for: target(2)) == .interrupted)
        #expect(recovered.incomingReviewFilter.recoveredTodos(host: host, username: username).map(\.id) == [20])
        #expect(recovered.incomingReviewFilter.recoveredTodos(host: host, username: "someone-else").isEmpty)
    }

    @Test func oneBatchClassifiesBothSourcesAndAllowsMissingOrUncertainDecisionsThrough() async throws {
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        gitlab.handler = { request in
            let iid = try #require(Int(request.endpoint.split(separator: "/").last ?? ""))
            return InMemoryGitLab.output(self.requestJSON(iid))
        }
        let settings = try filteringSettings()
        let glab = gitlab.service(host: host, username: username)
        var batches: [[Int]] = []
        var autoHidden: [HiddenReview] = []
        let filter = IncomingReviewFilterCoordinator(settings: settings, glab: glab,
            dependencies: .init(probe: { _ in .ready(URL(fileURLWithPath: "/fake-verifier")) }),
            health: .init(persists: false), batchDelay: .zero, classify: { evidence, configuration, _, _, _ in
                #expect(configuration.model == settings.automation.codexVerificationModel.rawValue)
                #expect(configuration.criteria == "Review relevant changes")
                batches.append(evidence.map(\.iid).sorted())
                let values = evidence.compactMap { item -> [String: Any]? in
                    switch item.iid {
                    case 2: ["id": item.id.uuidString, "decision": "normal", "disabledActions": [], "reason": "Relevant"]
                    case 3: ["id": item.id.uuidString, "decision": "hide", "disabledActions": [], "reason": "Outside scope"]
                    case 4: ["id": item.id.uuidString, "decision": "uncertain", "disabledActions": [], "reason": "Missing context"]
                    case 6: ["id": item.id.uuidString, "decision": "pause", "disabledActions": [], "reason": "Manual only"]
                    case 7: ["id": item.id.uuidString, "decision": "disable", "disabledActions": ["approval", "commentPublication"], "reason": "Private review"]
                    default: nil
                    }
                }
                let data = try JSONSerialization.data(withJSONObject: ["results": values])
                return try IncomingReviewFilterVerifier.decode(data, ids: Set(evidence.map(\.id)))
            })
        filter.onHidden = { autoHidden += $0 }
        defer { filter.stop() }

        var assignments = settings.reviewAssignments
        assignments.observe([], host: host, username: username, at: Date())
        filter.observeAssignments(assignments, host: host, username: username, excluding: [])
        filter.observeInbox(try [todo(2, id: 20), todo(4, id: 40), todo(5, id: 50)],
            host: host, username: username, excluding: [])
        let idFromInbox = settings.reviewAssignments.incomingReviewFilter.entries[target(2)]?.id
        assignments = settings.reviewAssignments
        assignments.observe(try [request(2), request(3), request(6), request(7)], host: host, username: username, at: Date())
        filter.observeAssignments(assignments, host: host, username: username, excluding: [])
        #expect(settings.reviewAssignments.incomingReviewFilter.entries[target(2)]?.id == idFromInbox)
        #expect((2...7).allSatisfy { settings.reviewAssignments.incomingReviewFilter.suppresses(target($0)) })

        try await until { settings.ignoredMergeRequests.contains(target(3)) }
        let final = settings.reviewAssignments.incomingReviewFilter
        #expect(batches == [[2, 3, 4, 5, 6, 7]])
        #expect(final.entries[target(2)]?.outcome == .passed)
        #expect(settings.ignoredMergeRequests == [target(3)])
        #expect(settings.automation.scope[target(6)] == .paused)
        #expect(settings.automation.scope[target(7)] == .inherit)
        #expect(settings.actionPreference(.approval, for: target(7)) == .off)
        #expect(settings.actionPreference(.commentPublication, for: target(7)) == .off)
        #expect(settings.actionPreference(.merge, for: target(7)) == .default)
        #expect(!settings.effectiveAutomationScope.resolve(target(3)).active)
        #expect(!settings.permitsBoardAutomation(try request(3).webURL, target: target(3)))
        #expect(settings.reviewAssignments.entries(host: host, username: username)?
            .first(where: { $0.request.iid == 3 })?.newSince == nil)
        #expect(autoHidden.map(\.target) == [target(3)])
        #expect(settings.filteredHiddenReviewDetails[target(3)]?.inboxNotification?.reason == "Outside scope")
        #expect(final.notice(for: target(4)) == .uncertain("Missing context"))
        #expect(final.notice(for: target(5)) == .uncertain(nil))
        #expect(gitlab.requests.allSatisfy { $0.method == "GET" })
        #expect(settings.restoreHiddenReviews([target(3)]))
        #expect(!settings.ignoredMergeRequests.contains(target(3)))
        #expect(settings.filteredHiddenReviewDetails.isEmpty)
    }

    @Test func restrictionsAreSavedBeforeReleaseAndRemainEditableOnVisibleReviewCards() async throws {
        let suite = "IncomingReviewFilter.Restrictions.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        gitlab.handler = { request in
            let iid = try #require(Int(request.endpoint.split(separator: "/").last ?? ""))
            return InMemoryGitLab.output(self.requestJSON(iid))
        }
        let settings = SettingsManager(defaults: defaults)
        settings.automation.applyPreset(.full, for: .codex)
        settings.resolvedHost = host
        let rules = "Wyłącz automatyzację dla MR-ów od @alice. Dla pozostałych wyłącz automatyczne zatwierdzanie i publikację."
        try #require(settings.saveIncomingReviewFilterSettings(.init(enabled: true, criteria: rules)))
        try #require(settings.save())
        let filter = coordinator(settings, gitlab) { evidence, configuration, _, _, _ in
            #expect(configuration.criteria == rules && !configuration.legacyHideOnly)
            #expect(evidence.count == 2)
            return Dictionary(uniqueKeysWithValues: evidence.map { item in
                (item.id, .init(id: item.id, decision: item.iid == 2 ? .pause : .disable,
                                disabledActions: item.iid == 2 ? [] : [.approval, .commentPublication], reason: "Rule matched"))
            })
        }
        defer { filter.stop() }
        var released = false
        filter.onReleased = {
            let reloaded = SettingsManager(defaults: defaults)
            #expect(reloaded.automation.scope[target(2)] == .paused)
            #expect(reloaded.actionPreference(.approval, for: target(3)) == .off)
            #expect(reloaded.actionPreference(.commentPublication, for: target(3)) == .off)
            released = true
        }
        var assignments = settings.reviewAssignments
        assignments.observe([], host: host, username: username, at: .now)
        filter.observeAssignments(assignments, host: host, username: username, excluding: [])
        let event = try todo(2, id: 20)
        filter.observeInbox([event], host: host, username: username, excluding: [])
        assignments = settings.reviewAssignments
        assignments.observe(try [request(2), request(3)], host: host, username: username, at: .now)
        filter.observeAssignments(assignments, host: host, username: username, excluding: [])
        try await until { released }

        let reloaded = SettingsManager(defaults: defaults)
        #expect(reloaded.incomingReviewFilterSettings.activeCriteria == rules)
        #expect(reloaded.ignoredMergeRequests.isEmpty && reloaded.heldNewReviewTargets.isEmpty)
        #expect(reloaded.routedMRTodoReceipts.isEmpty && reloaded.isReviewPausedByRule(target(2)))
        #expect(!reloaded.effectiveAutomationScope.resolve(target(2)).active)
        #expect(reloaded.effectiveAutomationScope.resolve(target(3)).active)
        #expect(!reloaded.publicationPolicy(for: target(3)).hasAutomaticPublication)
        #expect(!reloaded.permitsAutomaticAction(.approval, for: try request(3), target: target(3)))
        #expect(reloaded.autoMergePreference(for: target(3)) == .default)
        #expect(reloaded.automation.scope[target(2, username: "other")] == .inherit)
        #expect(reloaded.actionPreference(.approval, for: target(3, username: "other")) == .default)

        let monitor = TodoMonitorService(settings: reloaded, glab: gitlab.service(host: host, username: username))
        defer { monitor.stopTimer() }
        let reviewed = monitor.boardSnapshot.reviewed
        #expect(Set(reviewed.map(\.id.iid)) == [2, 3])
        let paused = try #require(reviewed.first { $0.id.iid == 2 })
        #expect(monitor.boardActivityGroup(for: paused) == .inactive)
        monitor.releaseNewReview(target(2))
        #expect(reloaded.automation.scope[target(2)] == .paused)
        let editor = MRAutomationScopeEditor(monitor: monitor, target: target(3))
        #expect(editor.displayedPreference(for: .approval) == .off)
        #expect(editor.displayedPreference(for: .commentPublication) == .off)
        #expect(editor.canChoose(.approval))
        reloaded.automation.scope.setManualChoice(.inherit, for: target(3))
        #expect(reloaded.actionPreference(.approval, for: target(3)) == .default)
        #expect(reloaded.actionPreference(.commentPublication, for: target(3)) == .default)
    }

    @Test(arguments: [true, false])
    func pausedReviewsStayVisibleWithoutAcknowledgingTheRemoteTodo(addDirectly: Bool) async throws {
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        gitlab.handler = { request in
            if request.arguments.first == "config" { return InMemoryGitLab.output(self.host) }
            if request.arguments.first == "auth" { return InMemoryGitLab.output(error: "Logged in to \(self.host) as me") }
            if request.arguments.contains(where: { $0.hasPrefix("/todos?") }) {
                return InMemoryGitLab.output(self.todoJSON(2, id: 20))
            }
            if request.endpoint == "/user" { return InMemoryGitLab.output(#"{"id":9,"username":"me"}"#) }
            if request.endpoint == "/projects/1/merge_requests/2" { return InMemoryGitLab.output(self.requestJSON(2)) }
            if request.endpoint.contains("reviewer_id=9") { return InMemoryGitLab.output("[\(self.requestJSON(2))]") }
            return InMemoryGitLab.output("[]")
        }
        let settings = try filteringSettings()
        settings.automation.applyPreset(.full, for: .codex)
        settings.addNewReviewsToReviewed = addDirectly
        let glab = gitlab.service(host: host, username: username)
        settings.glabPath = glab.glabPath
        settings.resolvedHost = host
        try #require(settings.save())
        let filter = coordinator(settings, gitlab) { evidence, _, _, _, _ in
            let item = try #require(evidence.first)
            return [item.id: .init(id: item.id, decision: .pause, disabledActions: [], reason: "Manual only")]
        }
        defer { filter.stop() }
        var assignments = settings.reviewAssignments
        assignments.observe([], host: host, username: username, at: .now)
        filter.observeAssignments(assignments, host: host, username: username, excluding: [])
        if addDirectly {
            filter.observeInbox(try [todo(2, id: 20)], host: host, username: username, excluding: [])
        } else {
            assignments.observe(try [request(2)], host: host, username: username, at: .now)
            filter.observeAssignments(assignments, host: host, username: username, excluding: [])
        }
        try await until { settings.isReviewPausedByRule(target(2)) }
        let monitor = TodoMonitorService(settings: settings, glab: glab)
        defer { monitor.stopTimer() }
        await monitor.bootstrap()
        await monitor.refreshNow()
        #expect(monitor.allTodos.map(\.id) == [20])
        #expect(monitor.boardSnapshot.proposals.map(\.target) == [target(2)])
        if addDirectly {
            assignments = settings.reviewAssignments
            assignments.observe(try [request(2)], host: host, username: username, at: .now)
            filter.observeAssignments(assignments, host: host, username: username, excluding: [])
        } else {
            let proposal = try #require(monitor.boardSnapshot.proposals.first)
            await monitor.addReviewCandidate(proposal)
        }
        #expect(monitor.boardSnapshot.reviewed.map(\.id.iid) == [2])
        #expect(monitor.boardSnapshot.proposals.isEmpty && monitor.otherTodos.isEmpty)
        #expect(settings.isReviewPausedByRule(target(2)))
        #expect(settings.routedMRTodoReceipts.isEmpty && settings.mrActionIntents.isEmpty)
        #expect(gitlab.requests.allSatisfy { $0.method == "GET" })
    }

    @Test func actionCombinationsNeverOptDraftsOrRepositoriesIn() async throws {
        let settings = try filteringSettings()
        settings.automation.scope[target(2).repository] = .paused
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        gitlab.handler = { _ in InMemoryGitLab.output(self.requestJSON(2)) }
        let filter = coordinator(settings, gitlab) { evidence, _, _, _, _ in
            let item = try #require(evidence.first)
            return [item.id: .init(id: item.id, decision: .disable,
                disabledActions: [.merge, .approval, .commentPublication], reason: "Review privately")]
        }
        defer { filter.stop() }
        filter.observeInbox(try [todo(2, id: 20)], host: host, username: username, excluding: [])
        try await until { !settings.reviewAssignments.incomingReviewFilter.suppresses(target(2)) }
        #expect(settings.automation.scope[target(2)] == .inherit)
        #expect(!settings.effectiveAutomationScope.resolve(target(2)).active)
        settings.automation.scope[target(2).repository] = .inherit
        #expect(settings.effectiveAutomationScope.resolve(target(2)).active)
        #expect(!settings.effectiveAutomationScope.resolve(target(2), isDraft: true).active)
        for action in MRAutomaticAction.allCases {
            #expect(settings.actionPreference(action, for: target(2)) == .off)
            #expect(settings.actionPreference(action, for: target(3)) == .default)
        }
    }

    @Test func aHideDecisionForStaleEvidenceAllowsTheUpdatedMergeRequestThrough() async throws {
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        var head = "abc"
        gitlab.handler = { _ in InMemoryGitLab.output(self.requestJSON(2, head: head)) }
        let settings = try filteringSettings()
        let filter = IncomingReviewFilterCoordinator(settings: settings,
            glab: gitlab.service(host: host, username: username),
            dependencies: .init(probe: { _ in .ready(URL(fileURLWithPath: "/fake-verifier")) }),
            health: .init(persists: false), batchDelay: .zero, classify: { evidence, _, _, _, _ in
                let entry = try #require(evidence.first)
                head = "new-head"
                return [entry.id: .init(id: entry.id, decision: .hide, disabledActions: [], reason: "Outside scope")]
            })
        defer { filter.stop() }
        filter.observeInbox(try [todo(2, id: 20)], host: host, username: username, excluding: [])
        try await until { !settings.reviewAssignments.incomingReviewFilter.suppresses(target(2)) }
        #expect(settings.reviewAssignments.incomingReviewFilter.notice(for: target(2)) == .uncertain(nil))
    }

    @Test func reviewerCountsAreDistinctFromAssigneesAndChangesInvalidateRestrictions() async throws {
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        let settings = try filteringSettings()
        var changed = false
        let reviewer = #"{"id":9,"username":"me","name":"Reviewer"}"#
        let other = #"{"id":10,"username":"other","name":"Other"}"#
        gitlab.handler = { request in
            let iid = try #require(Int(request.endpoint.split(separator: "/").last ?? ""))
            var json = self.requestJSON(iid)
            if iid == 2 || iid == 3 {
                let reviewers = changed ? reviewer : "\(reviewer),\(reviewer),\(other)"
                json = #"\#(json.dropLast()),"reviewers":[\#(reviewers)],"assignees":[\#(other)]}"#
            } else if iid == 4 {
                json = #"\#(json.dropLast()),"reviewers":[]}"#
            }
            return InMemoryGitLab.output(json)
        }
        let filter = coordinator(settings, gitlab) { evidence, _, _, _, _ in
            let values = Dictionary(uniqueKeysWithValues: evidence.map { ($0.iid, $0) })
            #expect(values[2]?.author.username == "alice")
            #expect(values[2]?.assignedReviewerCount == 2)
            #expect(values[2]?.assignees?.map(\.username) == ["other"])
            #expect(values[4]?.assignedReviewerCount == 0)
            #expect(values[5]?.assignedReviewerCount == nil)
            changed = true
            return Dictionary(uniqueKeysWithValues: evidence.filter { $0.assignedReviewerCount == 2 }.map { item in
                (item.id, .init(id: item.id, decision: item.iid == 2 ? .pause : .disable,
                    disabledActions: item.iid == 2 ? [] : [.approval], reason: "Many reviewers"))
            })
        }
        defer { filter.stop() }
        filter.observeInbox(try (2...5).map { try todo($0, id: $0 * 10) }, host: host, username: username, excluding: [])
        try await until { !settings.reviewAssignments.incomingReviewFilter.suppresses(target(2)) }
        for iid in [2, 3] {
            #expect(settings.reviewAssignments.incomingReviewFilter.notice(for: target(iid)) == .uncertain(nil))
            #expect(settings.automation.scope[target(iid)] == .inherit)
            #expect(settings.actionPreference(.approval, for: target(iid)) == .default)
        }
    }

    @Test func requestsInMineNeverReachTheAgentEvenWithAReviewTodo() async throws {
        let settings = try filteringSettings()
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        gitlab.handler = { request in
            let iid = try #require(Int(request.endpoint.split(separator: "/").last ?? ""))
            let json = self.requestJSON(iid)
            if iid == 2 {
                return InMemoryGitLab.output(json.replacingOccurrences(of: "alice", with: self.username))
            }
            return InMemoryGitLab.output(#"\#(json.dropLast()),"assignees":[{"id":9,"username":"me","name":"Me"}]}"#)
        }
        let filter = coordinator(settings, gitlab) { _, _, _, _, _ in
            Issue.record("Owned and assigned MRs are outside review rules")
            return [:]
        }
        defer { filter.stop() }
        filter.observeInbox(try [todo(2, id: 20), todo(3, id: 30)], host: host, username: username, excluding: [])
        try await until { !settings.reviewAssignments.incomingReviewFilter.suppresses(target(2)) }
        #expect(gitlab.requests.count == 2)
        #expect(settings.ignoredMergeRequests.isEmpty && settings.automation.scope.individualOverrides(host: host, username: username).isEmpty)
    }

    @Test func manualChoiceDuringClassificationTakesPrecedence() async throws {
        let settings = try filteringSettings()
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        gitlab.handler = { _ in InMemoryGitLab.output(self.requestJSON(2)) }
        let filter = coordinator(settings, gitlab) { evidence, _, _, _, _ in
            let request = try #require(evidence.first)
            settings.automation.scope.setManualChoice(.forceOn, for: target(2))
            try #require(settings.save())
            return [request.id: .init(id: request.id, decision: .pause, disabledActions: [], reason: "Manual only")]
        }
        defer { filter.stop() }
        filter.observeInbox(try [todo(2, id: 20)], host: host, username: username, excluding: [])
        try await until { !settings.reviewAssignments.incomingReviewFilter.suppresses(target(2)) }
        #expect(settings.automation.scope[target(2)] == .forceOn)
        #expect(settings.reviewAssignments.incomingReviewFilter.notice(for: target(2)) == .configurationChanged)
    }

    @Test(arguments: ["automation", "autoPublishOptOuts", "mergeRequestRecords"])
    func rejectedRestrictionSaveRollsBackTheBatchAndReportsFailure(_ rejected: String) async throws {
        let suite = "IncomingReviewFilter.WriteFailure.\(UUID())"
        let defaults = try #require(PersistenceFaultDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        settings.automation.applyPreset(.full, for: .codex)
        try #require(settings.save())
        try #require(settings.saveIncomingReviewFilterSettings(.init(enabled: true, criteria: "Disable actions")))
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        gitlab.handler = { request in
            let iid = try #require(Int(request.endpoint.split(separator: "/").last ?? ""))
            return InMemoryGitLab.output(self.requestJSON(iid))
        }
        let filter = coordinator(settings, gitlab) { evidence, _, _, _, _ in
            defaults.rejectedKey = rejected
            return Dictionary(uniqueKeysWithValues: evidence.map { item in
                (item.id, .init(id: item.id, decision: item.iid == 2 ? .pause : .disable,
                    disabledActions: item.iid == 2 ? [] : [.commentPublication, .approval], reason: "Private review"))
            })
        }
        defer { filter.stop() }
        filter.observeInbox(try [todo(2, id: 20), todo(3, id: 30)], host: host, username: username, excluding: [])
        try await until { !settings.reviewAssignments.incomingReviewFilter.suppresses(target(2)) }
        defaults.rejectedKey = nil
        for state in [settings, SettingsManager(defaults: defaults)] {
            #expect(state.reviewAssignments.incomingReviewFilter.notice(for: target(2)) == .storage)
            #expect(state.reviewAssignments.incomingReviewFilter.notice(for: target(3)) == .storage)
            #expect(state.automation.scope[target(2)] == .inherit && !state.automation.scope.isManaged(target(2)))
            #expect(state.routedMRTodoReceipts.isEmpty && state.ignoredMergeRequests.isEmpty)
            #expect(state.actionPreference(.commentPublication, for: target(3)) == .default)
            #expect(state.actionPreference(.approval, for: target(3)) == .default)
        }
    }

    @Test func missingAgentReleasesNewRequestsWhileAnAlreadyVisibleRequestStaysVisible() async throws {
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        let settings = try filteringSettings()
        let preferences = settings.incomingReviewFilterSettings
        #expect(settings.saveIncomingReviewFilterSettings(.init()))
        let filter = IncomingReviewFilterCoordinator(settings: settings,
            glab: gitlab.service(host: host, username: username),
            dependencies: .init(probe: { _ in .missingCLI }),
            health: .init(persists: false), batchDelay: .zero, classify: { _, _, _, _, _ in
                Issue.record("An unavailable verifier should not launch")
                return [:]
            })
        defer { filter.stop() }
        let existing = try todo(2, id: 20)
        filter.observeInbox([existing], host: host, username: username, excluding: [])
        #expect(settings.saveIncomingReviewFilterSettings(preferences))
        filter.observeInbox(try [existing, todo(3, id: 30)], host: host, username: username, excluding: [])
        #expect(!settings.reviewAssignments.incomingReviewFilter.suppresses(target(2)))
        try await until { !settings.reviewAssignments.incomingReviewFilter.suppresses(target(3)) }
        #expect(settings.reviewAssignments.incomingReviewFilter.notice(for: target(3)) == .unavailable)
        #expect(gitlab.requests.isEmpty)
    }

    @Test func agentAndManualHideShareOneRestorableStateAcrossRestart() throws {
        let suite = "IncomingReviewFilter.Hidden.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(try JSONEncoder().encode(Set([target(2)])), forKey: "ignoredMergeRequests")
        let settings = SettingsManager(defaults: defaults)
        let source = try request(3)
        let hidden = HiddenReview(target: target(3), title: source.title, url: source.webURL)
        #expect(settings.hideFilteredReviews([hidden]))
        let reloaded = SettingsManager(defaults: defaults)
        #expect(reloaded.ignoredMergeRequests == [target(2), target(3)])
        #expect(reloaded.filteredHiddenReviewDetails[target(3)]?.url == source.webURL)
        #expect(reloaded.restoreHiddenReviews([target(3)]))
        let restored = SettingsManager(defaults: defaults)
        #expect(restored.ignoredMergeRequests == [target(2)])
        #expect(restored.filteredHiddenReviewDetails.isEmpty)
    }

    @Test func legacyFilterPreferencesEnableInboxNoticesByDefault() throws {
        let preferences = try JSONDecoder().decode(IncomingReviewFilterSettings.self,
            from: Data(#"{"enabled":true,"criteria":"Review only migrations"}"#.utf8))
        #expect(preferences.showHiddenReviewsInInbox)
        #expect(preferences.activeCriteria == "Hide review requests according to this filter: “Review only migrations”")
        #expect(preferences.legacyHideOnly)
    }

    @Test(arguments: [true, false])
    func legacyRulesAreWrappedOnceAndStayHideOnlyUntilEdited(enabled: Bool) throws {
        let suite = "IncomingReviewFilter.Migration.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let text = "Keep only MRs labeled \"security\".\nHide drafts from @bot."
        let legacy: [String: Any] = ["enabled": enabled, "criteria": text, "showHiddenReviewsInInbox": false]
        defaults.set(try JSONSerialization.data(withJSONObject: legacy), forKey: "incomingReviewFilterSettings")
        let settings = SettingsManager(defaults: defaults)
        var migrated = settings.incomingReviewFilterSettings
        #expect(migrated.criteria == "Hide review requests according to this filter: “\(text)”")
        #expect(migrated.enabled == enabled && !migrated.showHiddenReviewsInInbox)
        #expect(migrated.activeCriteria == (enabled ? migrated.criteria : nil))
        migrated.enabled = true
        migrated.showHiddenReviewsInInbox = true
        try #require(settings.saveIncomingReviewFilterSettings(migrated))
        let reloaded = SettingsManager(defaults: defaults)
        #expect(reloaded.incomingReviewFilterSettings == migrated)
        #expect(reloaded.incomingReviewFilterSettings.legacyHideOnly)
        migrated.criteria += "\nWyłącz automatyczne zatwierdzanie dla MR-ów od @alex."
        try #require(reloaded.saveIncomingReviewFilterSettings(migrated))
        let edited = SettingsManager(defaults: defaults).incomingReviewFilterSettings
        #expect(!edited.legacyHideOnly)
        #expect(edited.criteria == migrated.criteria)
        let blank = try JSONDecoder().decode(IncomingReviewFilterSettings.self,
            from: Data(#"{"enabled":true,"criteria":"  \n "}"#.utf8))
        #expect(blank.activeCriteria == nil && blank.criteria.isEmpty && !blank.legacyHideOnly)
    }

    @Test func migratedFilterCannotModifyAutomationEvenIfTheAgentSuggestsIt() async throws {
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        gitlab.handler = { request in
            let iid = try #require(Int(request.endpoint.split(separator: "/").last ?? ""))
            return InMemoryGitLab.output(self.requestJSON(iid))
        }
        let settings = try filteringSettings()
        let legacy = try JSONDecoder().decode(IncomingReviewFilterSettings.self,
            from: Data(#"{"enabled":true,"criteria":"Only review security fixes"}"#.utf8))
        try #require(settings.saveIncomingReviewFilterSettings(legacy))
        let filter = coordinator(settings, gitlab) { evidence, configuration, _, _, _ in
            #expect(configuration.legacyHideOnly)
            return Dictionary(uniqueKeysWithValues: evidence.map { item in
                (item.id, .init(id: item.id, decision: item.iid == 2 ? .pause : .hide,
                                disabledActions: [], reason: "Not a security fix"))
            })
        }
        defer { filter.stop() }
        filter.observeInbox(try [todo(2, id: 20), todo(3, id: 30)], host: host, username: username, excluding: [])
        try await until { !settings.reviewAssignments.incomingReviewFilter.suppresses(target(2)) }
        #expect(settings.ignoredMergeRequests == [target(3)])
        #expect(settings.automation.scope[target(2)] == .inherit)
        #expect(settings.reviewAssignments.incomingReviewFilter.notice(for: target(2)) == .uncertain(nil))
    }

    @Test func phoneHiddenListSurvivesNoticeDismissalAndRejectsAnOlderHide() async throws {
        let suite = "IncomingReviewFilter.PhoneRestore.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        let manualData = requestJSON(2).dropLast()
            + #","reviewers":[{"id":9,"username":"me","name":"Reviewer"}]}"#
        let manual = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(manualData.utf8))
        let filtered = try request(3)
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        gitlab.handler = { request in
            if request.arguments.first == "config" { return InMemoryGitLab.output(self.host) }
            if request.arguments.first == "auth" {
                return InMemoryGitLab.output(error: "Logged in to \(self.host) as \(self.username)")
            }
            if request.arguments.first == "api" {
                switch request.endpoint {
                case "/user": return InMemoryGitLab.output(#"{"id":9,"username":"me"}"#)
                case "/projects/1/merge_requests/2": return InMemoryGitLab.output(String(manualData))
                case "/projects/1/merge_requests/2/approvals":
                    return InMemoryGitLab.output(#"{"project_id":1,"iid":2,"approvals_required":2,"approvals_left":1}"#)
                default: break
                }
            }
            return InMemoryGitLab.output("[]")
        }
        let glab = gitlab.service(host: host, username: username)
        settings.glabPath = glab.glabPath
        settings.resolvedHost = host
        let original = TodoMonitorService(settings: settings, glab: glab)
        defer { original.stopTimer() }
        await original.bootstrap()
        var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: manual.title, url: manual.webURL)
        item.mergeRequest = manual
        let snapshot = MergeRequestBoardSnapshot(own: [], reviewed: [item], todos: [], attention: [], handoffs: [],
            host: host, username: username)
        let context = try #require(RemoteCardActionContext(card: RemoteBoardAdapter.card(item, account: "\(username)@\(host)"),
            board: snapshot, monitor: original))
        #expect(await context.execute(.remove) == .completed)
        #expect(!settings.intakeFilterHolds(target(2)))
        #expect(settings.hideFilteredReviews([.init(target: target(3), title: filtered.title, url: filtered.webURL, request: filtered)]))
        let notice = try #require(settings.filteredHiddenReviewDetails[target(3)]?.inboxNotification)
        #expect(original.acknowledgeHiddenReviewNotifications([notice.id]))

        let reloaded = SettingsManager(defaults: defaults)
        let monitor = TodoMonitorService(settings: reloaded, glab: glab)
        defer { monitor.stopTimer() }
        await monitor.bootstrap()
        let account = "\(username)@\(host)"
        func board() -> RemoteBoard {
            RemoteBoardAdapter.board(monitor: monitor, session: UUID(), account: account, includesCardActions: true, includesReviewBoard: true)
        }
        let hidden = try #require(board().hiddenReviews)
        #expect(Set(hidden.map(\.mergeRequestIID)) == [2, 3])
        #expect(board().cards.allSatisfy { !$0.id.hasPrefix("completion:") })
        let card = try #require(hidden.first { $0.mergeRequestIID == 2 })
        #expect(card.presentation?.author == "Alice")
        #expect(card.presentation?.assignedReviewerCount == 1)
        #expect(card.canLeaveReview == true)
        #expect(card.detail.isEmpty && card.primaryCTA == nil)
        #expect(card.pinned == nil && card.automation == nil && card.canRemoveFromBoard == nil)
        #expect(Set(card.actions.map(\.kind)) == [.markDone, .editCard])
        let edit = try #require(card.actions.first { $0.kind == .editCard })
        let hiddenContext = try #require(RemoteCardActionContext(card: card, board: monitor.boardSnapshot, monitor: monitor))
        #expect(await hiddenContext.execute(.pin(true)) == .changed)
        #expect(await hiddenContext.execute(.remove) == .changed)
        #expect(await hiddenContext.execute(.refresh) == .completed)
        let refreshed = try #require(board().hiddenReviews?.first { $0.id == card.id })
        #expect(refreshed.approvals?.received == 1)
        #expect(refreshed.approvals?.required == 2)
        let restore = try #require(card.actions.first { $0.id == RemoteAction.restoreHiddenReviewID })
        #expect(RemoteBoardAdapter.restoreHiddenReview(card, action: restore, monitor: monitor, account: "another@\(host)") == .changed)
        #expect(RemoteBoardAdapter.restoreHiddenReview(card, action: restore, monitor: monitor, account: account) == .completed)
        #expect(monitor.hideBoardMergeRequest(item))
        #expect(RemoteBoardAdapter.restoreHiddenReview(card, action: restore, monitor: monitor, account: account) == .changed)
        let filteredCard = try #require(board().hiddenReviews?.first { $0.mergeRequestIID == 3 })
        #expect(filteredCard.canLeaveReview == nil)
        let hiddenAgain = try #require(board().hiddenReviews?.first { $0.mergeRequestIID == 2 })
        #expect(!hiddenAgain.actions.contains(edit))
        #expect(await hiddenContext.execute(.refresh) == .changed)
        let filteredRestore = try #require(filteredCard.actions.first { $0.id == RemoteAction.restoreHiddenReviewID })
        #expect(RemoteBoardAdapter.restoreHiddenReview(filteredCard, action: filteredRestore, monitor: monitor, account: account) == .completed)
        // Saved targets stay bound to the GitLab user ID until a restart reads /user again.
        let restarted = SettingsManager(defaults: defaults)
        #expect(restarted.bindAuthenticatedAccount(.init(host: host, username: "me", userID: 9)))
        #expect(restarted.ignoredMergeRequests == [target(2)])
    }

    @Test func inboxNoticeSurvivesRestartAndAcknowledgingItKeepsTheMergeRequestHidden() throws {
        let suite = "IncomingReviewFilter.Inbox.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        let source = try request(2)
        let review = HiddenReview(target: target(2), title: source.title, url: source.webURL)
        #expect(settings.hideFilteredReviews([review]))
        let reloaded = SettingsManager(defaults: defaults)
        let notification = try #require(reloaded.filteredHiddenReviewDetails[target(2)]?.inboxNotification)
        #expect(!reloaded.acknowledgeHiddenReviewNotifications([notification.id], host: host, username: "someone-else"))
        #expect(reloaded.acknowledgeHiddenReviewNotifications([notification.id], host: host, username: username))
        let afterAcknowledgement = SettingsManager(defaults: defaults)
        #expect(afterAcknowledgement.ignoredMergeRequests.contains(target(2)))
        #expect(afterAcknowledgement.filteredHiddenReviewDetails[target(2)]?.inboxNotification == nil)
    }

    @Test func legacyRestoreDeadlinesKeepExpiredHidesRestorableAcrossRestart() throws {
        struct LegacyHide: Encodable {
            let target: MRAutomationScope.Target
            let title: String
            let url: URL
            let restoreUntil: Date
            var manuallyHidden: Bool? = nil
        }
        struct LegacyHides: Encodable {
            let targets: Set<MRAutomationScope.Target>
            let details: [MRAutomationScope.Target: LegacyHide]
            let legacyRestoreUntil: Date
        }
        let suite = "IncomingReviewFilter.LegacyDeadlines.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let manual = try request(2), filtered = try request(3), finished = try request(5)
        let oldDeadline = Date().addingTimeInterval(-90 * 24 * 60 * 60)
        let legacy = LegacyHides(targets: [target(2), target(3), target(4), target(5)], details: [
            target(2): .init(target: target(2), title: manual.title, url: manual.webURL,
                restoreUntil: oldDeadline, manuallyHidden: true),
            target(3): .init(target: target(3), title: filtered.title, url: filtered.webURL, restoreUntil: oldDeadline),
            target(5): .init(target: target(5), title: finished.title, url: finished.webURL, restoreUntil: .distantPast)
        ], legacyRestoreUntil: oldDeadline)
        defaults.set(try JSONEncoder().encode(legacy), forKey: "ignoredMergeRequests")
        #expect(SettingsManager(defaults: defaults).save())

        let reloaded = SettingsManager(defaults: defaults)
        #expect(reloaded.ignoredMergeRequests == legacy.targets)
        #expect(reloaded.intakeFilterHolds(target(3)))
        #expect(!reloaded.canRestoreHiddenReview(target(5)))
        #expect(reloaded.restoreHiddenReviews(legacy.targets))
        #expect(reloaded.ignoredMergeRequests == [target(5)])
        reloaded.reconcileHiddenReview(target(5), request: finished, reviewerID: 7, hideID: nil)
        #expect(reloaded.restoreHiddenReviews([target(5)]))
        #expect(SettingsManager(defaults: defaults).ignoredMergeRequests.isEmpty)
    }

    @Test func legacyHidesWithoutTimestampsKeepTheirUnreadNotice() throws {
        let suite = "IncomingReviewFilter.LegacyHides.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date()
        let manual = try request(2), filtered = try request(3)
        var legacy = HiddenMergeRequests()
        legacy.targets = [target(2), target(3), target(4)]
        legacy.details[target(2)] = .init(target: target(2), title: manual.title, url: manual.webURL, manuallyHidden: true)
        let notice = HiddenReview.InboxNotification(id: UUID(), observedAt: now.addingTimeInterval(-90 * 24 * 60 * 60), reason: nil)
        legacy.details[target(3)] = .init(target: target(3), title: filtered.title, url: filtered.webURL, inboxNotification: notice)
        defaults.set(try JSONEncoder().encode(legacy), forKey: "ignoredMergeRequests")

        let upgraded = SettingsManager(defaults: defaults)
        #expect(upgraded.canRestoreHiddenReview(target(3)))
        #expect(upgraded.filteredHiddenReviewDetails[target(3)]?.inboxNotification == notice)
    }

    @Test func aReviewerReadForAnEarlierHideCannotRemoveANewerHide() throws {
        let settings = try filteringSettings()
        let source = try request(2)
        let key = target(2)
        let hidden = HiddenReview(target: key, title: source.title, url: source.webURL)
        try #require(settings.hideReviewedMergeRequest(hidden))
        let original = try #require(settings.hiddenReviewDetails[key]?.hideID)
        try #require(settings.restoreHiddenReviews([key]))
        try #require(settings.hideReviewedMergeRequest(hidden))
        let updated = try #require(settings.hiddenReviewDetails[key]?.hideID)
        try #require(original != updated)
        var payload = try #require(JSONSerialization.jsonObject(with: Data(requestJSON(2).utf8)) as? [String: Any])
        payload["reviewers"] = []
        let unassigned = try JSONDecoder().decode(GitLabMergeRequest.self, from: JSONSerialization.data(withJSONObject: payload))

        settings.reconcileHiddenReview(key, request: unassigned, reviewerID: 7, hideID: original)
        #expect(settings.hiddenReviewDetails[key]?.hideID == updated)
        settings.reconcileHiddenReview(key, request: unassigned, reviewerID: 7, hideID: updated)
        #expect(!settings.ignoredMergeRequests.contains(key))
    }

    @Test func optingOutSkipsOnlyFutureInboxNoticesAndRestoringRemovesExistingNotice() throws {
        let settings = try filteringSettings()
        let first = try request(2), second = try request(3)
        #expect(settings.hideFilteredReviews([.init(target: target(2), title: first.title, url: first.webURL)]))
        var preferences = settings.incomingReviewFilterSettings
        preferences.showHiddenReviewsInInbox = false
        #expect(settings.saveIncomingReviewFilterSettings(preferences))
        #expect(settings.hideFilteredReviews([.init(target: target(3), title: second.title, url: second.webURL)]))
        #expect(settings.filteredHiddenReviewDetails[target(2)]?.inboxNotification != nil)
        #expect(settings.ignoredMergeRequests.contains(target(3)))
        #expect(settings.filteredHiddenReviewDetails[target(3)]?.inboxNotification == nil)
        #expect(settings.restoreHiddenReviews([target(2)]))
        #expect(settings.filteredHiddenReviewDetails[target(2)] == nil)
        #expect(!settings.ignoredMergeRequests.contains(target(2)))
    }

    @Test(arguments: [true, false])
    func verifierSchemaLimitsDecisionsToTheConfiguredRules(legacyHideOnly: Bool) throws {
        let id = UUID()
        let schema = try IncomingReviewFilterVerifier.schema(ids: [id], legacyHideOnly: legacyHideOnly)
        let object = try #require(JSONSerialization.jsonObject(with: Data(schema.utf8)) as? NSDictionary)
        let row = try #require(object.value(forKeyPath: "properties.results.items") as? NSDictionary)
        #expect(row["required"] as? [String] == ["id", "decision", "disabledActions", "reason"])
        #expect(row.value(forKeyPath: "properties.id.enum") as? [String] == [id.uuidString])
        let decisions = try #require(row.value(forKeyPath: "properties.decision.enum") as? [String])
        let expected = legacyHideOnly ? ["normal", "hide", "uncertain"] : ["normal", "hide", "pause", "disable", "uncertain"]
        #expect(Set(decisions) == Set(expected))
        let actions = try #require(row.value(forKeyPath: "properties.disabledActions.items.enum") as? [String])
        #expect(Set(actions) == ["commentPublication", "approval", "merge"])
    }

    @Test func duplicateOrMalformedVerdictsDoNotAuthorizeChangesToTheirTargets() throws {
        let duplicate = UUID(), valid = UUID(), unknown = UUID(), missing = UUID()
        let empty = UUID(), conflicting = UUID(), unsupported = UUID(), repeated = UUID(), incomplete = UUID()
        let data = Data("""
        {"results":[
            {"id":"\(duplicate)","decision":"hide","disabledActions":[],"reason":"Outside scope"},
            {"id":"\(duplicate)","decision":"invalid"},
            {"id":"\(valid)","decision":"normal","disabledActions":[],"reason":"Relevant"},
            {"id":"\(unknown)","decision":"hide","disabledActions":[],"reason":"Outside scope"},
            {"id":"\(empty)","decision":"disable","disabledActions":[],"reason":"Missing actions"},
            {"id":"\(conflicting)","decision":"pause","disabledActions":["approval"],"reason":"Contradiction"},
            {"id":"\(unsupported)","decision":"disable","disabledActions":["approval","push"],"reason":"Unknown action"},
            {"id":"\(repeated)","decision":"disable","disabledActions":["merge","merge"],"reason":"Duplicate action"},
            {"id":"\(incomplete)","decision":"pause","reason":"No list"}
        ]}
        """.utf8)
        let results = try IncomingReviewFilterVerifier.decode(data,
            ids: [duplicate, valid, missing, empty, conflicting, unsupported, repeated, incomplete])
        #expect(Set(results.keys) == [valid])
        #expect(results[valid]?.decision == .normal)
    }

    private func coordinator(_ settings: SettingsManager, _ gitlab: InMemoryGitLab,
                             classify: @escaping IncomingReviewFilterCoordinator.Classify) -> IncomingReviewFilterCoordinator {
        IncomingReviewFilterCoordinator(settings: settings, glab: gitlab.service(host: host, username: username),
            dependencies: .init(probe: { _ in .ready(URL(fileURLWithPath: "/fake-verifier")) }),
            health: .init(persists: false), batchDelay: .zero, classify: classify)
    }

    private func filteringSettings() throws -> SettingsManager {
        let defaults = try #require(UserDefaults(suiteName: "IncomingReviewFilterTests.\(UUID())"))
        let settings = SettingsManager(defaults: defaults)
        settings.automation.selectedAssistant = .codex
        #expect(settings.saveIncomingReviewFilterSettings(.init(enabled: true, criteria: "Review relevant changes")))
        return settings
    }

    private func request(_ iid: Int) throws -> GitLabMergeRequest {
        try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(requestJSON(iid).utf8))
    }

    private func requestJSON(_ iid: Int, head: String = "abc") -> String {
        #"{"project_id":1,"iid":\#(iid),"author":{"id":7,"username":"alice","name":"Alice"},"title":"Example","web_url":"https://gitlab.example.test/group/repo/-/merge_requests/\#(iid)","state":"opened","draft":false,"sha":"\#(head)","source_branch":"feature","target_branch":"main","labels":[]}"#
    }

    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("The filter did not settle within one second")
    }
}
