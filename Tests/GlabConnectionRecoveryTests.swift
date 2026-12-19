import Foundation
import Testing
@testable import MergeTether

@MainActor
struct GlabConnectionRecoveryTests {
    private let host = "gitlab.example.test"
    private let todoJSON = #"[{"id":401,"action_name":"assigned","target_type":"Issue","target_url":"https://gitlab.example.test/group/repo/-/issues/42","body":"Unread issue","state":"pending","created_at":"2026-11-06T10:00:00Z","project":{"id":1,"name_with_namespace":"Group / Repo","path_with_namespace":"group/repo"},"author":{"id":9,"username":"reviewer","name":"Reviewer"},"target":{"id":42,"iid":42,"title":"Unread issue","state":"opened"}}]"#

    private var todoArguments: [String] {
        ["api", "--paginate", "/todos?per_page=100&state=pending", "--hostname", host]
    }

    private func isTodoRead(_ request: InMemoryGitLab.Request) -> Bool {
        request.method == "GET" && request.arguments == todoArguments
    }

    enum StartupFailure: String, Sendable {
        case status = "offline"
        case identity = "identity-offline"
        case signedOut = "signed-out"
    }

    private func fixture(initiallyOffline: Bool = false, managedStartup: StartupFailure? = nil,
                         _ body: (TodoMonitorService, InMemoryGitLab) async throws -> Void) async throws {
        let name = "GlabConnectionRecoveryTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        gitlab.handler = { request in
            if request.arguments == ["config", "get", "host"] { return InMemoryGitLab.output(host) }
            if request.arguments == ["auth", "status"] {
                if gitlab.has("offline") { return InMemoryGitLab.output(error: "dial tcp lookup \(host): i/o timeout", code: 1) }
                if gitlab.has("signed-out") { return InMemoryGitLab.output(error: "not authenticated", code: 1) }
                return InMemoryGitLab.output(error: "Logged in to \(host) as alice")
            }
            if isTodoRead(request) {
                if gitlab.has("pause-todos") {
                    gitlab.write("todos-started")
                    try await gitlab.waitFor("release-todos")
                }
                if gitlab.has("offline") { return InMemoryGitLab.output(error: "dial tcp lookup \(host): i/o timeout", code: 1) }
                if gitlab.has("unauthorized") { return InMemoryGitLab.output(error: "HTTP 401 Unauthorized", code: 1) }
                if gitlab.has("forbidden") { return InMemoryGitLab.output(error: "HTTP 403 Forbidden", code: 1) }
                return InMemoryGitLab.output(gitlab.has("empty") ? "[]" : todoJSON)
            }
            if request.arguments == ["api", "/user", "--hostname", host] {
                if gitlab.has("identity-offline") { return InMemoryGitLab.output(error: "network unavailable", code: 1) }
                if gitlab.has("new-account") { return InMemoryGitLab.output(#"{"id":8,"username":"alice"}"#) }
                return InMemoryGitLab.output(#"{"id":7,"username":"alice"}"#)
            }
            if request.arguments == ["api", "/merge_requests?scope=all&state=opened&reviewer_id=7&per_page=100", "--hostname", host, "--paginate"]
                || request.arguments == ["api", "/merge_requests?scope=created_by_me&state=opened&with_merge_status_recheck=true&per_page=100", "--hostname", host, "--paginate"] {
                if gitlab.has("fail-reviewing"), request.endpoint.contains("reviewer_id=") {
                    return InMemoryGitLab.output(error: "network unavailable", code: 1)
                }
                return InMemoryGitLab.output("[]")
            }
            return try gitlab.unexpected(request)
        }
        if initiallyOffline { gitlab.write("offline") }
        let glab = gitlab.service(host: host, username: "alice")
        if let managedStartup { gitlab.write(managedStartup.rawValue) }
        if initiallyOffline || managedStartup != nil { glab.currentUsername = nil }
        let settings = SettingsManager(defaults: defaults)
        settings.glabPath = glab.glabPath
        settings.resolvedHost = host
        settings.onboardingCompleted = managedStartup != nil
        if managedStartup != nil {
            settings.gitLabEnabled = true
            let account = BoardSourceAccount(provider: .gitLab, host: host, userID: 7, username: "alice")
            settings.boardSourcesByAccount[account.id] = .all
        }
        settings.automation.applyPreset(.manual, for: .codex)
        // Establish persisted startup policy before the monitor installs its change observer.
        settings.save()
        let notifications = NotificationService(authorization: { .denied }, post: { _ in })
        let connections = managedStartup.map { _ in
            CodeHostConnections(settings: settings, gitLab: glab, notifications: notifications, start: false)
        }
        defer { withExtendedLifetime(connections) {} }
        let monitor = connections?.gitLab ?? TodoMonitorService(settings: settings, glab: glab, notifications: notifications)
        defer { monitor.stopTimer() }
        await monitor.bootstrap()
        try await body(monitor, gitlab)
    }

    @Test(arguments: [StartupFailure.status, .identity], [false, true])
    func managedStartupRecoversOnAPollOrWakeWithoutReactivation(_ failure: StartupFailure, wake: Bool) async throws {
        try await fixture(managedStartup: failure) { monitor, gitlab in
            try #require(monitor.lastError?.isTransientReadFailure == true && monitor.glab.boardFilter.isEmpty)
            let startupReads = gitlab.requests.count
            await monitor.refreshNow()
            #expect(gitlab.requests.count > startupReads)
            #expect(gitlab.requests.allSatisfy { $0.arguments.first != "api" || $0.endpoint == "/user" })
            gitlab.remove(failure.rawValue)
            if wake { await monitor.refreshAfterSystemWake() }
            else { await monitor.refreshNow() }
            #expect(monitor.signedIn && monitor.lastError == nil)
            #expect(monitor.currentAccountTodos.map(\.id) == [401])
            #expect(gitlab.requests.filter(isTodoRead).count == 1)
        }
    }

    @Test func startupRecoveryUsesOnlyTheVerifiedAccountSelection() async throws {
        try await fixture(managedStartup: .status) { monitor, gitlab in
            gitlab.remove("offline")
            gitlab.write("new-account")
            await monitor.refreshAfterSystemWake()
            #expect(monitor.glab.boardAccount?.userID == 8)
            #expect(monitor.glab.boardFilter.isEmpty)
            let reads = gitlab.requests.count
            await monitor.refreshNow()
            await monitor.refreshAfterSystemWake()
            #expect(gitlab.requests.count == reads)
            #expect(gitlab.requests.allSatisfy { $0.arguments.first != "api" || $0.endpoint == "/user" })
        }
    }

    @Test(arguments: [true, false])
    func signedOutOrDisabledSessionsDoNotRetryInTheBackground(_ disable: Bool) async throws {
        try await fixture(managedStartup: disable ? .status : .signedOut) { monitor, gitlab in
            if disable {
                let connections = try #require(monitor.connections)
                await connections.setEnabled(false, for: .gitLab)
            }
            gitlab.remove("offline")
            gitlab.remove("signed-out")
            let reads = gitlab.requests.count
            await monitor.refreshNow()
            await monitor.refreshAfterSystemWake()
            #expect(gitlab.requests.count == reads)
            #expect(monitor.lastRefresh == nil)
        }
    }

    @Test func disablingTheServiceDuringIdentityRecoveryPreventsBoardReads() async throws {
        try await fixture(managedStartup: .status) { monitor, gitlab in
            let connections = try #require(monitor.connections)
            gitlab.remove("offline")
            gitlab.beforeCommand = { request in
                if request.endpoint == "/user" { await connections.setEnabled(false, for: .gitLab) }
            }
            await monitor.refreshAfterSystemWake()
            #expect(!monitor.sessionEnabled && monitor.glab.boardAccount == nil)
            let reads = gitlab.requests.count
            await monitor.refreshAfterSystemWake()
            #expect(gitlab.requests.count == reads)
            #expect(gitlab.requests.allSatisfy { $0.arguments.first != "api" || $0.endpoint == "/user" })
        }
    }

    @Test func gitHubConnectionFailureAtLaunchRetriesWithoutAnotherSignIn() async throws {
        let suite = "GitHubStartup.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let github = InMemoryGitHub()
        defer { github.cleanup() }
        github.host = "github.com"
        let online = try await github.connect()
        github.requested = []
        github.additionalEndpoint = { endpoint, _, _ in
            guard endpoint == "notifications?all=false&per_page=100" else { throw InMemoryGitHub.Failure.unexpected }
            return [[]]
        }
        github.offline = true
        let service = CodeHostService(provider: .gitHub) { tool, arguments, environment, timeout, authorization in
            guard authorization == nil else { throw InMemoryGitHub.Failure.unexpected }
            if github.offline {
                #expect(arguments == ["api", "--hostname", "github.com", "user"])
                return .init(stdout: Data(), stderr: "error connecting to api.github.com\ncheck your internet connection or https://githubstatus.com", exitCode: 1)
            }
            return try await online.runCommand(tool, arguments: arguments, environment: environment, timeout: timeout)
        }
        service.githubState.draftDirectory = github.directory
        let settings = SettingsManager(defaults: defaults)
        settings.ghPath = online.executableURL
        settings.gitHubHost = github.host
        settings.gitHubEnabled = true
        settings.onboardingCompleted = true
        settings.automation.applyPreset(.manual, for: .codex)
        let account = BoardSourceAccount(provider: .gitHub, host: github.host, userID: github.userID, username: github.login)
        settings.boardSourcesByAccount[account.id] = .all
        try #require(settings.save())
        let connections = CodeHostConnections(settings: settings, gitHub: service, start: false)
        let monitor = connections.gitHub
        defer { monitor.stopTimer() }
        await monitor.bootstrap()
        try #require(monitor.lastError?.isTransientReadFailure == true && monitor.lastRefresh == nil)
        github.offline = false
        await monitor.refreshNow()
        #expect(monitor.glab.boardAccount == account)
        #expect(monitor.lastError == nil && monitor.lastRefresh != nil)
        #expect(github.requested.filter { $0 == "notifications?all=false&per_page=100" }.count == 1)
        #expect(github.operations.isEmpty)
    }

    @Test(arguments: [false, true])
    func inboxShowsTheLastSuccessfulReadUntilRecoveryAndNeverAcrossAccounts(_ empty: Bool) async throws {
        try await fixture { monitor, gitlab in
            if empty { gitlab.write("empty") }
            await monitor.refreshManually()
            let lastSuccess = try #require(monitor.lastRefresh)
            let ids = empty ? [] : [401]
            try #require(monitor.currentAccountTodos.map(\.id) == ids)
            gitlab.write("pause-todos")
            let refresh = Task { await monitor.refreshNow() }
            try await gitlab.waitFor("todos-started")
            #expect(monitor.inboxRefreshState == .current)
            #expect(monitor.lastRefresh == lastSuccess)
            gitlab.write("offline")
            gitlab.write("release-todos")
            await refresh.value

            #expect(monitor.inboxRefreshState == .unavailable)
            #expect(monitor.lastRefresh == lastSuccess)
            #expect(monitor.currentAccountTodos.map(\.id) == ids)

            gitlab.remove("offline")
            gitlab.remove("pause-todos")
            await monitor.refreshManually()
            #expect(monitor.inboxRefreshState == .current)
            let recovered = try #require(monitor.lastRefresh)
            #expect(recovered >= lastSuccess)
            monitor.glab.currentUsername = "bob"
            #expect(monitor.lastRefresh == nil)
            #expect(monitor.visibleTodos.isEmpty && monitor.otherTodos.isEmpty)
            monitor.glab.currentUsername = "alice"
            #expect(monitor.lastRefresh == nil && monitor.inboxRefreshState == .syncing)
            #expect(monitor.visibleTodos.isEmpty && monitor.otherTodos.isEmpty)
        }
    }

    @Test func aFailedReviewCatalogReadFlagsTheInboxWhileTheBoardKeepsItsConfirmedCards() async throws {
        try await fixture { monitor, gitlab in
            monitor.settings.onboardingCompleted = true
            monitor.authoredMergeRequests.setVisible(true)
            defer { monitor.authoredMergeRequests.setVisible(false) }
            await monitor.refreshManually()
            try #require(monitor.boardRefreshState == .current && monitor.inboxRefreshState == .current)

            gitlab.write("fail-reviewing")
            await monitor.refreshManually()

            try #require(monitor.lastError == nil && monitor.attention.hasError)
            #expect(monitor.boardRefreshState == .current)
            #expect(monitor.inboxRefreshState == .unavailable)
            #expect(monitor.currentAccountTodos.map(\.id) == [401])
            gitlab.remove("fail-reviewing")
            await monitor.refreshManually()
            #expect(monitor.inboxRefreshState == .current)
        }
    }

    @Test func transientNetworkFailureKeepsTheAccountInboxAndNormalAutomaticRecoveryWithoutAuthProbes() async throws {
        try await fixture { monitor, gitlab in
            await monitor.refreshNow()
            try #require(monitor.currentAccountTodos.map(\.id) == [401])
            let revision = monitor.glab.accountRevision
            let authReads = gitlab.requests.filter { $0.arguments.first == "auth" }.count

            gitlab.write("offline")
            await monitor.refreshNow()
            let error = try #require(monitor.lastError)
            #expect(GlabErrorPresentation(error: error).action == .retry)
            #expect(monitor.currentAccountTodos.map(\.id) == [401] && monitor.inbox.todos.map(\.id) == [401])
            #expect(monitor.glab.currentUsername == "alice" && monitor.glab.accountRevision == revision)
            #expect(gitlab.requests.filter { $0.arguments.first == "auth" }.count == authReads)

            gitlab.remove("offline")
            await monitor.refreshNow()
            #expect(monitor.lastError == nil && monitor.currentAccountTodos.map(\.id) == [401])
            #expect(gitlab.requests.filter { $0.arguments.first == "auth" }.count == authReads)
            #expect(gitlab.requests.allSatisfy { $0.method == "GET" })
        }
    }

    @Test func firstCatalogRefreshOfflineSurfacesTheConnectionCauseThenRecoversWithoutSetup() async throws {
        try await fixture(initiallyOffline: true) { monitor, gitlab in
            #expect(monitor.lastError == nil)
            await monitor.refreshNow()
            let error = try #require(monitor.lastError)
            #expect(GlabErrorPresentation(error: error).kind == .connection)
            #expect(monitor.lastRefresh == nil)
            #expect(monitor.glab.currentUsername == nil && monitor.glab.authStatus == .unknown)
            gitlab.remove("offline")
            await monitor.refreshNow()
            #expect(monitor.lastError == nil && monitor.glab.currentUsername == "alice")
            #expect(monitor.currentAccountTodos.map(\.id) == [401])
        }
    }

    @Test func forbiddenReadsDoNotTriggerLoginAndKeepThePreviousInbox() async throws {
        try await fixture { monitor, gitlab in
            await monitor.refreshNow()
            try #require(monitor.currentAccountTodos.map(\.id) == [401])
            let authReads = gitlab.requests.filter { $0.arguments.first == "auth" }.count
            gitlab.write("forbidden")
            await monitor.refreshNow()
            await monitor.refreshNow()
            let error = try #require(monitor.lastError)
            #expect(GlabErrorPresentation(error: error).action == .integrationSettings)
            #expect(monitor.currentAccountTodos.map(\.id) == [401])
            #expect(gitlab.requests.filter { $0.arguments.first == "auth" }.count == authReads)
        }
    }

    @Test func anExplicitMissingLoginDoesNotAttemptAnotherUnauthenticatedInboxRead() async throws {
        try await fixture { monitor, gitlab in
            await monitor.refreshNow()
            try #require(monitor.currentAccountTodos.map(\.id) == [401])
            gitlab.write("unauthorized")
            await monitor.refreshNow()
            gitlab.write("signed-out")
            let todoReads = gitlab.requests.filter(isTodoRead).count
            await monitor.refreshNow()
            #expect(monitor.lastError == .notAuthenticated && monitor.glab.currentUsername == nil)
            #expect(gitlab.requests.filter(isTodoRead).count == todoReads)
            #expect(monitor.currentAccountTodos.isEmpty)
        }
    }

    @Test func cancelledRefreshKeepsTheLastConfirmedInboxAndDoesNotShowANewError() async throws {
        try await fixture { monitor, gitlab in
            await monitor.refreshNow()
            try #require(monitor.currentAccountTodos.map(\.id) == [401])
            gitlab.write("pause-todos")
            let pending = Task { await monitor.refreshNow() }
            try await gitlab.waitFor("todos-started")
            pending.cancel()
            gitlab.write("release-todos")
            await pending.value
            #expect(monitor.lastError == nil && monitor.currentAccountTodos.map(\.id) == [401])
        }
    }
}
