import Foundation
import Testing
@testable import MergeTether

@MainActor
struct MRCatalogStalenessTests {
    private let host = "gitlab.example.org"

    @Test func readyMergeActionMustRemainInInboxWhenOwnViewIsReadOnly() {
        var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 1), title: "Ready",
            url: URL(string: "https://gitlab.example.org/g/p/-/merge_requests/1")!)
        item.manualMergeAvailable = true
        #expect(item.needsAttention)
    }

    @Test func switchingAccountInvalidatesCatalogFreshnessBeforeAnotherPoll() async throws {
        let h = try harness()
        defer { h.cleanUp() }
        try await h.poll()
        #expect(h.monitor.hasCurrentOwnListing)
        h.glab.currentUsername = "another-user"
        #expect(!h.monitor.hasCurrentOwnListing)
    }

    @Test(arguments: ["fail-auth", "fail-owned", "fail-delegated", "fail-reviewing", "fail-explicit"])
    func initialCatalogWaitsForAllSourcesThenStaysSyncedAfterASoftFailure(_ failedSource: String) async throws {
        let h = try harness()
        defer { h.cleanUp() }
        let explicit = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: 3)
        h.settings.automation.scope[explicit] = .active
        #expect(!h.monitor.hasSyncedCurrentCatalog)
        try h.write(failedSource, "yes")

        try await h.poll()

        #expect(h.monitor.hasError && !h.monitor.hasSyncedCurrentCatalog)
        h.gitlab.remove(failedSource)
        try await h.poll()
        #expect(h.monitor.hasSyncedCurrentCatalog)
        #expect(Set(h.monitor.currentOpenItems.map(\.id.iid)) == [1, 2, 3])
        try h.write(failedSource, "yes")
        try await h.poll()
        #expect(h.monitor.hasError && h.monitor.hasSyncedCurrentCatalog)
        #expect(Set(h.monitor.currentOpenItems.map(\.id.iid)) == [1, 2, 3])
    }

    @Test(arguments: [true, false])
    func accountRoundTripCannotResurrectReadinessWithoutAnotherSync(_ switchHost: Bool) async throws {
        let h = try harness()
        defer { h.cleanUp() }
        let authored = h.authoredMonitor()
        try await h.poll()
        try await h.pollAuthored(authored)
        try #require(h.monitor.hasSyncedCurrentCatalog && authored.hasSyncedCurrentCatalog)
        if switchHost {
            h.glab.resolvedHost = "other.example.org"
            h.glab.resolvedHost = host
        } else {
            h.glab.currentUsername = "other"
            h.glab.currentUsername = "me"
        }
        #expect(!h.monitor.hasSyncedCurrentCatalog)
        #expect(!authored.hasSyncedCurrentCatalog)
        try await h.poll()
        try await h.pollAuthored(authored)
        #expect(h.monitor.hasSyncedCurrentCatalog && authored.hasSyncedCurrentCatalog)
        h.glab.currentUsername = "me"
        h.glab.resolvedHost = host
        #expect(h.monitor.hasSyncedCurrentCatalog && authored.hasSyncedCurrentCatalog)
    }

    @Test func anEmptyCatalogIsACompletedSync() async throws {
        let h = try harness()
        defer { h.cleanUp() }
        try h.write("owned.json", "[]")
        try h.write("reviewing.json", "[]")
        try await h.poll()
        #expect(h.monitor.hasSyncedCurrentCatalog && h.monitor.currentOpenItems.isEmpty)
    }

    @Test func discussionFailureStillCompletesInitialCatalogSync() async throws {
        let h = try harness()
        defer { h.cleanUp() }
        try h.write("fail-discussions", "yes")
        try await h.poll()
        #expect(h.monitor.hasError && h.monitor.hasSyncedCurrentCatalog)
    }

    @Test func accountSwitchDoesNotInheritThePreviousAccountsStickySync() async throws {
        let h = try harness()
        defer { h.cleanUp() }
        try await h.poll()
        #expect(h.monitor.hasSyncedCurrentCatalog)
        h.glab.currentUsername = "other"
        #expect(!h.monitor.hasSyncedCurrentCatalog)
        try h.write("user.json", #"{"id":8,"username":"other"}"#)
        try h.write("fail-owned", "yes")
        try await h.poll(username: "other")
        #expect(!h.monitor.hasSyncedCurrentCatalog)
        h.glab.currentUsername = "me"
        #expect(!h.monitor.hasSyncedCurrentCatalog)
    }

    @Test(arguments: [false, true])
    func anObsoleteInFlightCatalogCannotMarkAnotherAccountSynced(_ returnsToOriginal: Bool) async throws {
        let h = try harness()
        defer { h.cleanUp() }
        try h.write("pause-owned", "yes")
        h.monitor.refresh(host: host, username: "me", todos: [])
        try await h.waitForFile("owned-started")
        h.glab.currentUsername = "other"
        if returnsToOriginal { h.glab.currentUsername = "me" }
        try h.write("release-owned", "yes")
        let deadline = ContinuousClock.now + .seconds(5)
        while h.monitor.isLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(!h.monitor.isLoading)
        #expect(!h.monitor.hasSyncedCurrentCatalog)
    }

    @Test(arguments: [false, true])
    func anAccountRefreshRequestedDuringAnOlderPollRunsWithoutAnotherUserRefresh(_ returnsToOriginal: Bool) async throws {
        let h = try harness()
        defer { h.cleanUp() }
        try h.write("pause-owned", "yes")
        h.monitor.refresh(host: host, username: "me", todos: [])
        try await h.waitForFile("owned-started")
        try await h.waitForFile("user-read")
        h.glab.currentUsername = "other"
        try h.write("user.json", #"{"id":8,"username":"other"}"#)
        h.monitor.refresh(host: host, username: "other", todos: [])
        if returnsToOriginal {
            h.glab.currentUsername = "me"
            try h.write("user.json", #"{"id":3,"username":"me"}"#)
            h.monitor.refresh(host: host, username: "me", todos: [])
        }
        try h.write("release-owned", "yes")
        let deadline = ContinuousClock.now + .seconds(5)
        while h.monitor.isLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(!h.monitor.isLoading)
        #expect(h.monitor.hasSyncedCurrentCatalog)
    }

    @Test(arguments: [false, true])
    func anAuthoredRefreshRequestedDuringAnOlderPollRunsWithoutAnotherUserRefresh(_ returnsToOriginal: Bool) async throws {
        let h = try harness()
        defer { h.cleanUp() }
        let monitor = h.authoredMonitor()
        try h.write("pause-owned", "yes")
        monitor.setVisible(true)
        try await h.waitForFile("owned-started")
        try await h.waitForFile("user-read")
        h.glab.currentUsername = "other"
        try h.write("user.json", #"{"id":8,"username":"other"}"#)
        monitor.refreshIfNeeded()
        if returnsToOriginal {
            h.glab.currentUsername = "me"
            try h.write("user.json", #"{"id":3,"username":"me"}"#)
            monitor.refreshIfNeeded()
        }
        try h.write("release-owned", "yes")
        let deadline = ContinuousClock.now + .seconds(5)
        while monitor.isLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(!monitor.isLoading)
        #expect(monitor.hasSyncedCurrentCatalog)
    }

    @Test(arguments: ["fail-auth", "fail-owned", "fail-delegated"])
    func authoredCatalogSyncIsStickyOnlyAfterASuccessfulCurrentListing(_ failedSource: String) async throws {
        let h = try harness()
        defer { h.cleanUp() }
        let monitor = h.authoredMonitor()
        #expect(!monitor.hasSyncedCurrentCatalog)
        try h.write(failedSource, "yes")
        try await h.pollAuthored(monitor)
        #expect(monitor.hasError && !monitor.hasSyncedCurrentCatalog)
        h.gitlab.remove(failedSource)
        try await h.pollAuthored(monitor)
        #expect(monitor.hasSyncedCurrentCatalog && monitor.requests.count == 1)
        try h.write(failedSource, "yes")
        try await h.pollAuthored(monitor)
        #expect(monitor.hasError && monitor.hasSyncedCurrentCatalog && monitor.requests.count == 1)
        h.glab.currentUsername = "other"
        #expect(!monitor.hasSyncedCurrentCatalog)
        try h.write("user.json", #"{"id":8,"username":"other"}"#)
        try await h.pollAuthored(monitor)
        #expect(!monitor.hasSyncedCurrentCatalog && monitor.requests.isEmpty)
        h.glab.currentUsername = "me"
        #expect(!monitor.hasSyncedCurrentCatalog)
    }

    @Test func aFailedAssigneeReadKeepsTheLastCompleteCatalogUntilGitLabConfirmsRemoval() async throws {
        let h = try harness()
        defer { h.cleanUp() }
        let monitor = h.authoredMonitor()
        let delegated = request(1, owned: false).replacingOccurrences(of: #""labels":[]"#,
            with: #""assignees":[{"id":3,"username":"me","name":"Me"}],"labels":[]"#)
        try h.write("owned.json", "[]")
        try h.write("delegated.json", "[\(delegated)]")
        try h.write("detail.json", delegated)
        try await h.pollAuthored(monitor)
        try #require(monitor.requests.map { $0.request.iid } == [1])
        let lastCompleteRead = monitor.catalogReadStartedAt

        try h.write("fail-delegated", "yes")
        try await h.pollAuthored(monitor)

        #expect(monitor.hasError && monitor.hasSyncedCurrentCatalog)
        #expect(monitor.requests.map { $0.request.iid } == [1])
        #expect(monitor.catalogReadStartedAt == lastCompleteRead)
        h.gitlab.remove("fail-delegated")
        try h.write("delegated.json", "[]")
        try await h.pollAuthored(monitor)
        #expect(!monitor.hasError && monitor.requests.isEmpty)
    }

    @Test func emptyAuthoredCatalogCompletesItsInitialSync() async throws {
        let h = try harness()
        defer { h.cleanUp() }
        try h.write("owned.json", "[]")
        let monitor = h.authoredMonitor()
        try await h.pollAuthored(monitor)
        #expect(monitor.hasSyncedCurrentCatalog && monitor.requests.isEmpty)
    }

    @Test(arguments: [false, true])
    func obsoleteInFlightAuthoredListingCannotCompleteAnotherAccountsInitialSync(_ returnsToOriginal: Bool) async throws {
        let h = try harness()
        defer { h.cleanUp() }
        let monitor = h.authoredMonitor()
        try h.write("pause-owned", "yes")
        monitor.setVisible(true)
        try await h.waitForFile("owned-started")
        h.glab.resolvedHost = "another.example.org"
        if returnsToOriginal { h.glab.resolvedHost = host }
        try h.write("release-owned", "yes")
        let deadline = ContinuousClock.now + .seconds(5)
        while monitor.isLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(!monitor.isLoading)
        #expect(!monitor.hasSyncedCurrentCatalog)
    }

    @Test func authoredEvidenceDatePrecedesTheListingReadIncludingSummaryFallback() async throws {
        let h = try harness()
        defer { h.cleanUp() }
        let monitor = h.authoredMonitor()
        try h.write("pause-owned", "yes")
        monitor.setVisible(true)
        try await h.waitForFile("owned-started")
        let listingWasAlreadyReadingAt = Date()
        try h.write("release-owned", "yes")
        let deadline = ContinuousClock.now + .seconds(5)
        while monitor.isLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(!monitor.isLoading && monitor.hasSyncedCurrentCatalog)
        // The harness deliberately has no detail endpoint for !1, so the listed
        // summary itself is also a possible source of pipeline evidence.
        #expect(monitor.requests.map { $0.request.iid } == [1])
        let lowerBound = try #require(monitor.catalogReadStartedAt)
        let refreshedAt = try #require(monitor.lastRefresh)
        #expect(lowerBound <= listingWasAlreadyReadingAt)
        #expect(refreshedAt >= listingWasAlreadyReadingAt)
    }

    @Test(arguments: ["authored", "missing", "recovery"], ["draft", "merged"])
    func aDetailReadStartedAfterAnotherReadyObservationWinsTheLifecycleRace(_ path: String, _ state: String) async throws {
        let h = try harness()
        defer { h.cleanUp() }
        let iid = path == "missing" ? 3 : 1
        let target = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: iid)
        let ready = request(iid, owned: path != "missing")
        let changed = state == "draft"
            ? ready.replacingOccurrences(of: #""draft":false"#, with: #""draft":true"#)
            : request(iid, owned: path != "missing", state: "merged")
        if path == "missing" {
            h.settings.automation.scope[target] = .active
            try h.write("explicit.json", changed)
        } else {
            try h.write("detail.json", changed)
        }
        if path == "recovery" {
            try h.write("drafts.json", #"[{"id":71,"author_id":3,"note":"Pending private reply"}]"#)
        }
        try h.write("pause-owned", "yes")
        let authored = h.authoredMonitor()
        authored.onObservedMergeRequests = { requests, observedAt in
            for request in requests where request.iid == iid {
                h.settings.mrLifecycleLedger.record(request, for: target, now: observedAt)
            }
        }
        if path == "authored" { authored.setVisible(true) }
        else { h.monitor.refresh(host: host, username: "me", todos: []) }
        try await h.waitForFile("owned-started")
        // This independent list observation is later than the first list read,
        // but earlier than the detail GET that will begin after release.
        let otherReady = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(ready.utf8))
        h.settings.mrLifecycleLedger.record(otherReady, for: target, now: Date())
        try h.write("release-owned", "yes")
        let deadline = ContinuousClock.now + .seconds(5)
        while (path == "authored" ? authored.isLoading : h.monitor.isLoading), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(!(path == "authored" ? authored.isLoading : h.monitor.isLoading))
        let latest = try #require(h.settings.mrLifecycleLedger.request(for: target))
        if state == "draft" { #expect(latest.draft == true) }
        else { #expect(latest.state == .merged) }
        #expect(h.settings.mrLifecycleLedger.takeTransitions(host: host, username: "me").map(\.kind.rawValue) == [state])
    }

    @Test func anOlderDetailAlreadyInFlightCannotUndoANewerDraftObservation() async throws {
        let h = try harness()
        defer { h.cleanUp() }
        let target = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: 1)
        let ready = request(1, owned: true)
        try h.write("detail.json", ready)
        try h.write("pause-detail", "yes")
        let authored = h.authoredMonitor()
        authored.onObservedMergeRequests = { requests, observedAt in
            for request in requests where request.iid == 1 {
                h.settings.mrLifecycleLedger.record(request, for: target, now: observedAt)
            }
        }
        authored.setVisible(true)
        try await h.waitForFile("detail-started")
        let newerDraft = try JSONDecoder().decode(GitLabMergeRequest.self,
            from: Data(ready.replacingOccurrences(of: #""draft":false"#, with: #""draft":true"#).utf8))
        h.settings.mrLifecycleLedger.record(newerDraft, for: target, now: Date())
        try h.write("release-detail", "yes")
        let deadline = ContinuousClock.now + .seconds(5)
        while authored.isLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(!authored.isLoading)
        #expect(h.settings.mrLifecycleLedger.request(for: target)?.draft == true)
        #expect(h.settings.mrLifecycleLedger.takeTransitions(host: host, username: "me").map(\.kind) == [.draft])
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

        func poll(username: String = "me") async throws {
            monitor.refresh(host: "gitlab.example.org", username: username, todos: [])
            let deadline = ContinuousClock.now + .seconds(5)
            while monitor.isLoading, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(!monitor.isLoading)
        }

        func waitForFile(_ name: String) async throws {
            try await gitlab.waitFor(name)
        }

        func authoredMonitor() -> AuthoredMergeRequestMonitor {
            settings.onboardingCompleted = true
            settings.notificationsEnabled = false
            return AuthoredMergeRequestMonitor(settings: settings, glab: glab,
                canAutomate: { _ in false })
        }

        func pollAuthored(_ monitor: AuthoredMergeRequestMonitor) async throws {
            monitor.setVisible(true)
            let deadline = ContinuousClock.now + .seconds(5)
            while monitor.isLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            try #require(!monitor.isLoading)
        }

        func cleanUp() {
            gitlab.close()
            try? FileManager.default.removeItem(at: folder)
            defaults.removePersistentDomain(forName: suite)
        }

        func recordReview(username: String = "me", host: String = "gitlab.example.org") {
            let key = AssistantAutomationRunner.JobKey(assistant: .codex,
                work: .init(host: host, projectID: 1, iid: 3), username: username,
                workspace: "", access: .gitLabRead)
            settings.assistantHandoffs.append(.init(id: UUID(), key: key, title: "Review", prompt: "Review",
                createdAt: Date(), allowsPush: false, execution: .init(state: .succeeded), workflow: .review))
        }

        func exactFetchCount() throws -> Int {
            let calls = gitlab.text("calls")
            return calls.split(separator: "\n").filter { $0 == "/projects/1/merge_requests/3" }.count
        }
    }

    private func request(_ iid: Int, owned: Bool, state: String = "opened", title: String = "Fix") -> String {
        """
        {"project_id":1,"iid":\(iid),"author":{"id":\(owned ? 3 : 9),"username":"\(owned ? "me" : "alice")","name":"Author"},
         "title":"\(title)","web_url":"https://gitlab.example.org/g/p/-/merge_requests/\(iid)",
         "state":"\(state)","draft":false,"sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
         "source_project_id":1,"source_branch":"fix","target_project_id":1,"target_branch":"main",
         "detailed_merge_status":"mergeable","has_conflicts":false,"labels":[],"blocking_discussions_resolved":true}
        """
    }

    private func harness() throws -> Harness {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = "MRCatalogStalenessTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let settings = SettingsManager(defaults: defaults)
        let gitlab = InMemoryGitLab()
        let glab = gitlab.service(host: host, username: "me")
        gitlab.handler = { request in
            let path = request.endpoint
            gitlab.append("calls", path + "\n")
            switch path {
            case "/user":
                if gitlab.has("fail-auth") { return InMemoryGitLab.output(code: 2) }
                let result = try gitlab.response("user.json")
                gitlab.write("user-read")
                return result
            case let path where path.hasPrefix("/merge_requests?scope=created_by_me"):
                try await gitlab.pause(ifPresent: "pause-owned", entered: "owned-started", until: "release-owned")
                return gitlab.has("fail-owned") ? InMemoryGitLab.output(code: 2) : try gitlab.response("owned.json")
            case let path where path.hasPrefix("/merge_requests?scope=all&state=opened&assignee_id="):
                return gitlab.has("fail-delegated") ? InMemoryGitLab.output(code: 2) : try gitlab.response("delegated.json")
            case let path where path.hasPrefix("/merge_requests?scope=all"):
                return gitlab.has("fail-reviewing") ? InMemoryGitLab.output(code: 2) : try gitlab.response("reviewing.json")
            case "/projects/1/merge_requests/3":
                return gitlab.has("fail-explicit") ? InMemoryGitLab.output(code: 2) : try gitlab.response("explicit.json")
            case "/projects/1/merge_requests/1":
                try await gitlab.pause(ifPresent: "pause-detail", entered: "detail-started", until: "release-detail")
                return try gitlab.response("detail.json")
            case let path where path.hasPrefix("/projects/1/merge_requests/1/discussions"):
                return gitlab.has("fail-discussions") ? InMemoryGitLab.output(code: 2) : try gitlab.response("discussions.json")
            case let path where path.hasPrefix("/projects/1/merge_requests/1/draft_notes"):
                return InMemoryGitLab.output(gitlab.has("drafts.json") ? gitlab.text("drafts.json") : "[]")
            case let path where path.contains("/draft_notes") || path.contains("/discussions"):
                return InMemoryGitLab.output("[]")
            case let path where path.hasSuffix("/approvals") || path.hasSuffix("/approval_state"):
                // The catalog fixture deliberately has no optional approval evidence.
                return InMemoryGitLab.output(code: 100)
            case let path where path.contains("/reviewers?"): return InMemoryGitLab.output(code: 100)
            case "/projects/1": return InMemoryGitLab.output(code: 100)
            case let path where path.contains("/blocks?") || path.hasPrefix("/projects/1/merge_requests?"):
                return InMemoryGitLab.output(code: 100)
            default: return try gitlab.unexpected(request)
            }
        }
        let monitor = MergeRequestAttentionMonitor(glab: glab, settings: settings,
            verdictDirectory: folder.appending(path: "verdicts"),
            aiAssessmentDirectory: folder.appending(path: "ai-assessments"), followUpDirectory: folder)
        let result = Harness(folder: folder, defaults: defaults, suite: suite, settings: settings, glab: glab, gitlab: gitlab, monitor: monitor)
        try result.write("user.json", #"{"id":3,"username":"me"}"#)
        try result.write("owned.json", "[\(request(1, owned: true))]")
        try result.write("delegated.json", "[]")
        try result.write("reviewing.json", "[\(request(2, owned: false))]")
        try result.write("explicit.json", request(3, owned: false))
        try result.write("discussions.json", "[]")
        return result
    }

    @Test func aSparseReviewerListingOnlyStartsWorkAfterTheExactRequestConfirmsMembership() async throws {
        let h = try harness(); defer { h.cleanUp() }
        try h.write("owned.json", "[]")
        try h.write("reviewing.json", "[]")
        try await h.poll()
        let sparse = request(3, owned: false)
        try h.write("reviewing.json", "[\(sparse)]")
        try await h.poll()
        let target = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: 3)
        #expect(h.settings.reviewAssignments.initialReview(for: target)?.reviewerID == 3)

        h.settings.automation.applyPreset(.safe, for: .codex)
        h.settings.save()
        let original = try #require(h.gitlab.handler)
        h.gitlab.handler = { call in
            if call.endpoint.contains("/reviewers?") {
                return InMemoryGitLab.output(#"[{"user":{"id":3,"username":"me"},"state":"unreviewed"}]"#)
            }
            if call.endpoint.hasSuffix("/approvals") {
                return InMemoryGitLab.output(#"{"approved_by":[],"approvals_required":1,"approvals_left":1}"#)
            }
            return try await original(call)
        }
        var admissions = 0
        let router = MergeRequestTodoRouter(settings: h.settings, glab: h.glab, canAutomate: { true },
            launcher: { intent, _ in
                #expect(intent.reviewAssignment?.reviewerID == 3)
                admissions += 1
                return UUID()
            })
        _ = await router.process([], host: host, username: "me", managed: [])
        #expect(admissions == 0 && h.settings.mrActionIntents.isEmpty)
        try h.write("explicit.json", sparse.replacingOccurrences(of: #""labels":[]"#,
            with: #""reviewers":[{"id":3,"username":"me","name":"Me"}],"labels":[]"#))
        _ = await router.process([], host: host, username: "me", managed: [])
        #expect(admissions == 1)
    }

    @Test(arguments: [true, false])
    func oneFailedSourceRetainsItsCatalogWhileTheOtherUpdates(ownedFails: Bool) async throws {
        let h = try harness()
        defer { h.cleanUp() }
        #expect(!h.monitor.hasCurrentOwnListing)
        try await h.poll()
        #expect(h.monitor.hasCurrentOwnListing)
        #expect(Set(h.monitor.currentOpenItems.map(\.id.iid)) == [1, 2])
        let failure = ownedFails ? "fail-owned" : "fail-reviewing"
        try h.write(failure, "")
        let freshID = ownedFails ? 2 : 1
        try h.write(ownedFails ? "reviewing.json" : "owned.json",
                    "[\(request(freshID, owned: !ownedFails, title: "Fresh title"))]")
        try await h.poll()
        #expect(h.monitor.hasError)
        #expect(h.monitor.hasCurrentOwnListing == !ownedFails)
        #expect(Set(h.monitor.currentOpenItems.map(\.id.iid)) == [1, 2])
        #expect(h.monitor.currentOpenItems.first { $0.id.iid == freshID }?.title == "Fresh title")

        h.gitlab.remove(failure)
        try h.write(ownedFails ? "owned.json" : "reviewing.json", "[]")
        try await h.poll()
        // An own MR missing from a recovered open listing needs an exact state
        // read. This fixture deliberately has no endpoint for MR 1, so the
        // previous clickable snapshot stays visible with that read failure.
        #expect(h.monitor.hasError == ownedFails)
        #expect(h.monitor.hasCurrentOwnListing)
        #expect(Set(h.monitor.currentOpenItems.map(\.id.iid)) == (ownedFails ? [1, 2] : [freshID]))
        #expect(h.monitor.currentOpenItems.first { $0.id.iid == freshID }?.title == "Fresh title")
        if ownedFails {
            let retained = try #require(h.monitor.currentOpenItems.first { $0.id.iid == 1 })
            #expect(retained.mergeRequest?.state == .opened)
            #expect(retained.url.absoluteString == "https://gitlab.example.org/g/p/-/merge_requests/1")
            let calls = h.gitlab.text("calls")
            #expect(calls.split(separator: "\n").contains("/projects/1/merge_requests/1"))
            #expect(h.settings.mrLifecycleLedger.takeTransitions(host: host, username: "me").isEmpty)
        }
    }

    @Test(arguments: ["closed", "merged"])
    func explicitFetchFailureRetainsCatalogUntilAnAuthoritativeClosedState(state: String) async throws {
        let h = try harness()
        defer { h.cleanUp() }
        try h.write("owned.json", "[]")
        try h.write("reviewing.json", "[]")
        let target = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: 3)
        h.settings.automation.scope[target] = .active
        try await h.poll()
        #expect(h.monitor.currentOpenItems.map(\.id.iid) == [3])
        try h.write("fail-explicit", "")
        try await h.poll()
        #expect(h.monitor.hasError)
        #expect(h.monitor.currentOpenItems.map(\.id.iid) == [3])
        h.gitlab.remove("fail-explicit")
        try h.write("explicit.json", request(3, owned: false, state: state))
        try await h.poll()
        #expect(!h.monitor.hasError)
        #expect(h.monitor.currentOpenItems.isEmpty)
        #expect(h.settings.mrLifecycleLedger.request(for: target)?.state == .init(rawValue: state))
        #expect(h.settings.automation.scope[target] == .active)
        #expect(h.settings.automation.scope.isManaged(target))
        let restartedSettings = SettingsManager(defaults: h.defaults)
        #expect(restartedSettings.mrLifecycleLedger.retainedRequests(host: host, username: "me").isEmpty)
        #expect(restartedSettings.mrLifecycleLedger.unreadCompletions(host: host, username: "me",
            showMerged: true, showClosed: true).first?.kind.rawValue == state)
    }

    @Test(arguments: ["authored", "assigned", "transferred"])
    func anExactReadAfterAListOmissionUsesCurrentOwnershipForFeedback(_ ownership: String) async throws {
        let h = try harness()
        defer { h.cleanUp() }
        let target = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: 1)
        h.settings.automation.scope[target] = .active
        try await h.poll()
        try #require(h.monitor.currentOpenItems.first { $0.id.iid == 1 }?.isAuthored == true)

        try h.write("owned.json", "[]")
        var detail = request(1, owned: ownership != "assigned")
        if ownership != "authored" {
            let assignee = ownership == "assigned" ? #"{"id":3,"username":"me","name":"Me"}"# :
                #"{"id":8,"username":"other","name":"Other"}"#
            detail = detail.replacingOccurrences(of: #""labels":[]"#, with: #""assignees":[\#(assignee)],"labels":[]"#)
        }
        try h.write("detail.json", detail)
        try h.write("discussions.json", #"[{"id":"review","notes":[{"id":10,"author":{"id":7,"username":"reviewer"},"system":false,"resolvable":true,"resolved":false,"body":"Please handle this case."}]}]"#)

        try await h.poll()

        let item = try #require(h.monitor.currentOpenItems.first { $0.id.iid == 1 })
        #expect(item.isAuthored == (ownership != "transferred"))
        #expect(item.feedback.compactMap(\.id) == (ownership == "transferred" ? [] : [10]))
        #expect(h.settings.mrLifecycleLedger.takeTransitions(host: host, username: "me").isEmpty)
    }

    @Test func aMissingManagedOwnListingRequiresAFreshStateReadAndDoesNotInferClosureOnFailure() async throws {
        let h = try harness()
        defer { h.cleanUp() }
        try await h.poll()
        #expect(h.monitor.currentOpenItems.contains { $0.id.iid == 1 })
        try h.write("owned.json", "[]")
        try await h.poll()
        // The exact endpoint is deliberately unavailable in this fixture.
        #expect(h.monitor.hasError)
        #expect(h.monitor.currentOpenItems.contains { $0.id.iid == 1 && $0.mergeRequest?.state == .opened })
        #expect(h.settings.mrLifecycleLedger.takeTransitions(host: host, username: "me").isEmpty)
    }

    @Test func accountChangeNeverRetainsAnotherUsersCatalog() async throws {
        let h = try harness()
        defer { h.cleanUp() }
        try await h.poll()
        #expect(h.monitor.currentOpenItems.count == 2)
        h.glab.currentUsername = "other"
        #expect(h.monitor.currentOpenItems.isEmpty)
        try h.write("user.json", #"{"id":8,"username":"other"}"#)
        try h.write("fail-owned", "")
        try h.write("fail-reviewing", "")
        try await h.poll(username: "other")
        #expect(h.monitor.hasError)
        #expect(!h.monitor.hasCurrentOwnListing)
        #expect(h.monitor.currentOpenItems.isEmpty)
    }

    @Test(arguments: ["cleared", "otherBlocker", "stillBlocked", "detailUnavailable", "openThread", "changedHead"])
    func exactMergeStatusReconcilesAListDiscussionBlock(_ outcome: String) async throws {
        let h = try harness()
        defer { h.cleanUp() }
        let clear = request(1, owned: true)
        let blocked = clear.replacingOccurrences(of: "\"mergeable\"", with: "\"discussions_not_resolved\"")
            .replacingOccurrences(of: "\"blocking_discussions_resolved\":true", with: "\"blocking_discussions_resolved\":false")
        try h.write("owned.json", "[\(blocked)]")
        switch outcome {
        case "stillBlocked": try h.write("detail.json", blocked)
        case "otherBlocker": try h.write("detail.json", clear.replacingOccurrences(of: "mergeable", with: "not_approved"))
        case "changedHead":
            try h.write("detail.json", clear.replacingOccurrences(of: String(repeating: "a", count: 40),
                                                                  with: String(repeating: "b", count: 40)))
        case "detailUnavailable": break
        default: try h.write("detail.json", clear)
        }
        if outcome == "openThread" {
            try h.write("discussions.json", #"[{"id":"open","notes":[{"id":10,"author":{"id":9,"username":"alice"},"system":false,"resolvable":true,"resolved":false}]}]"#)
        }

        try await h.poll()

        let item = try #require(h.monitor.currentOpenItems.first { $0.id.iid == 1 })
        let discussionCleared = outcome == "cleared" || outcome == "otherBlocker"
        #expect(item.needsDiscussion == !discussionCleared)
        #expect(item.mergeRequest?.blockingDiscussionsResolved == discussionCleared)
        if outcome == "cleared" {
            #expect(item.mergeRequest?.detailedMergeStatus == .mergeable)
            #expect(h.monitor.currentItems.first { $0.id.iid == 1 }?.needsDiscussion != true)
        }
        if outcome == "openThread" {
            #expect(item.feedback.compactMap(\.id) == [10])
        }
        if outcome == "otherBlocker" {
            #expect(item.mergeRequest?.detailedMergeStatus == .notApproved)
        }
    }

    @Test func automationHidesReviewerThreadButPreservesIndependentAuthorThread() async throws {
        let h = try harness()
        defer { h.cleanUp() }
        h.settings.automation.selectedAssistant = .codex
        h.settings.automation.packageDecision = .enabled
        h.settings.automation.workflowRules[.newDiscussion].mode = .assistant
        try h.write("reviewing.json", "[]")
        let reviewerThread = #"{"id":"review","notes":[{"id":10,"author":{"id":9,"username":"alice"},"system":false,"resolvable":true,"resolved":false},{"id":11,"author":{"id":3,"username":"me"},"system":false,"resolvable":true,"resolved":false}]}"#
        let authorThread = #"{"id":"author","notes":[{"id":20,"author":{"id":3,"username":"me"},"system":false,"resolvable":true,"resolved":false}]}"#
        try h.write("discussions.json", "[\(reviewerThread),\(authorThread)]")
        try await h.poll()
        var item = try #require(h.monitor.currentOpenItems.first { $0.id.iid == 1 })
        #expect(item.needsDiscussion && item.hasOtherUnresolvedDiscussions)
        #expect(item.feedback.compactMap(\.id) == [10])
        let target = MRAutomationScope.Target(host: host, username: "me", projectID: 1, iid: 1)
        var visible = item.requiringUserAttention(automation: h.settings.automation, target: target)
        #expect(visible.needsDiscussion && visible.feedback.isEmpty)
        let todo = Todo(id: 1, actionName: .reviewSubmitted, targetType: .mergeRequest,
            targetURL: item.url, body: "Review", createdAt: Date(), state: "pending",
            project: .init(id: 1, nameWithNamespace: "Group / Project", pathWithNamespace: "g/p"),
            author: .init(id: 9, username: "alice", name: "Alice", avatarURL: nil),
            target: .init(id: 1, iid: 1, title: "Fix", state: "opened", draft: false, workInProgress: false))
        let inbox = InboxSnapshot(todos: [todo], attention: [item.presentingVerifiedAuthorFeedback()], host: host, username: "me")
        #expect(inbox.attention.first?.hasOtherUnresolvedDiscussions == true)
        #expect(inbox.attention.first?.needsDiscussion == true)

        // The author's reply in a reviewer's thread does not create another blocker.
        try h.write("discussions.json", "[\(reviewerThread)]")
        try await h.poll()
        item = try #require(h.monitor.currentOpenItems.first { $0.id.iid == 1 })
        #expect(item.needsDiscussion && !item.hasOtherUnresolvedDiscussions)
        visible = item.requiringUserAttention(automation: h.settings.automation, target: target)
        #expect(!visible.needsDiscussion && visible.feedback.isEmpty)

        // Failed discussion verification retains the aggregate blocker conservatively.
        try h.write("owned.json", "[\(request(1, owned: true).replacingOccurrences(of: "\"blocking_discussions_resolved\":true", with: "\"blocking_discussions_resolved\":false"))]")
        try h.write("fail-discussions", "")
        try await h.poll()
        item = try #require(h.monitor.currentOpenItems.first { $0.id.iid == 1 })
        #expect(h.monitor.hasError && item.needsDiscussion && item.hasOtherUnresolvedDiscussions)
    }

    @Test func managedRecordedReviewRemainsDiscoverableWithoutReviewerAssignment() async throws {
        let h = try harness()
        defer { h.cleanUp() }
        h.recordReview()
        try await h.poll()
        #expect(Set(h.monitor.currentOpenItems.map(\.id.iid)) == [1, 2, 3])
        #expect(h.monitor.currentItems.isEmpty)
        #expect(try h.exactFetchCount() == 1)

        try h.write("fail-explicit", "")
        try await h.poll()
        #expect(h.monitor.hasError)
        #expect(Set(h.monitor.currentOpenItems.map(\.id.iid)) == [1, 2, 3])

        h.settings.automation.scope.mode = .selected
        try await h.poll()
        #expect(h.monitor.hasError)
        #expect(Set(h.monitor.currentOpenItems.map(\.id.iid)) == [1, 2, 3])
        #expect(try h.exactFetchCount() == 3)
    }

    @Test func mergedRecordedReviewIsNotFetchedEveryPollAndReopeningIsRediscovered() async throws {
        let h = try harness()
        defer { h.cleanUp() }
        h.recordReview()
        try h.write("explicit.json", request(3, owned: false, state: "merged"))
        try await h.poll()
        try await h.poll()
        #expect(Set(h.monitor.currentOpenItems.map(\.id.iid)) == [1, 2])
        #expect(try h.exactFetchCount() == 1)

        try h.write("reviewing.json", "[\(request(3, owned: false))]")
        try await h.poll()
        #expect(Set(h.monitor.currentOpenItems.map(\.id.iid)) == [1, 3])
        try h.write("reviewing.json", "[]")
        try h.write("explicit.json", request(3, owned: false))
        try await h.poll()
        #expect(Set(h.monitor.currentOpenItems.map(\.id.iid)) == [1, 3])
        #expect(try h.exactFetchCount() == 2)
    }

    @Test func recordedReviewsFromOtherAccountsOrHostsDoNotEnterCatalog() async throws {
        let h = try harness()
        defer { h.cleanUp() }
        h.recordReview(username: "other")
        h.recordReview(host: "another.example.org")
        try await h.poll()
        #expect(Set(h.monitor.currentOpenItems.map(\.id.iid)) == [1, 2])
        #expect(try h.exactFetchCount() == 0)
    }
}
