import Foundation
import MergeTetherRemote
import SwiftUI
import Testing
@testable import MergeTether

@MainActor
struct CodeHostConnectionsTests {
    @Test(arguments: [false, true])
    func cleanSetupOffersSkipAndUpgradeKeepsGitLab(legacy: Bool) throws {
        let suite = "CodeHostUpgrade.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        if legacy { defaults.set(true, forKey: "onboardingCompleted") }
        let settings = SettingsManager(defaults: defaults)
        #expect(settings.gitLabEnabled == legacy)
        #expect(!settings.gitHubEnabled)
        #expect(OnboardingView.Step.services.isSkippable && OnboardingView.Step.signIn.isSkippable)
        let connections = CodeHostConnections(settings: settings, start: false)
        #expect(connections.enabled.count == (legacy ? 1 : 0))
        #expect(!connections.primary.showsRepositoryService)
        if !legacy {
            #expect(connections.primary.needsServiceSetup)
            let empty = RemoteConnectedBoard(connections.primary, filter: .gitHub)
                .project(session: UUID(), order: true, actions: true, reviews: true)
            #expect(empty.connectedServices == [] && empty.partial && empty.lanes.isEmpty)
            settings.gitLabEnabled = true
            settings.gitHubEnabled = true
            connections.skipSetup(keepAuthenticated: false)
            #expect(connections.enabled.isEmpty)
            #expect(OnboardingView.afterLogin(in: connections.primary) == .notifications)
            #expect(OnboardingView.afterLogin(in: connections.primary, goingBack: true) == .services)
            settings.onboardingCompleted = true
            #expect(settings.save())
        }
        let restored = SettingsManager(defaults: defaults)
        #expect(restored.gitLabEnabled == legacy && !restored.gitHubEnabled)
    }

    @Test func skipLoginRetainsOnlyAuthenticatedServicesAndOpensTheConnectionsTab() async throws {
        let suite = "CodeHostLogin.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        let github = InMemoryGitHub()
        defer { github.cleanup() }
        let service = try await github.connect()
        settings.gitLabEnabled = true
        settings.gitHubEnabled = true
        settings.gitHubHost = github.host
        settings.ghPath = service.glabPath
        let connections = CodeHostConnections(settings: settings, gitHub: service, start: false)
        #expect(connections.gitHub.signedIn)
        #expect(!OnboardingView.canContinueSetup(monitor: connections.primary, hostname: "edited.test"))
        connections.skipSetup(keepAuthenticated: true)
        #expect(connections.enabled.map(\.provider) == [.gitHub])
        #expect(OnboardingView.afterLogin(in: connections.primary) == .sources)
        #expect(connections.primary.needsBoardSources)
        let account = try #require(service.boardAccount)
        #expect(connections.applyBoardSources([account: .all]))
        #expect(!connections.primary.needsServiceSetup)
        #expect(!connections.primary.showsRepositoryService)
        #expect(OnboardingView.canContinueSetup(monitor: connections.primary, hostname: github.host.uppercased()))
        #expect(!OnboardingView.canContinueSetup(monitor: connections.primary, hostname: "edited.test"))
        #expect(!OnboardingView.canContinueSetup(monitor: connections.primary, hostname: "https://github.com"))
        let phone = RemoteConnectedBoard(connections.primary, filter: .gitLab)
            .project(session: UUID(), order: true, actions: true, reviews: true)
        let snapshot = try JSONDecoder().decode(RemoteBoard.self, from: JSONEncoder().encode(phone))
        #expect(snapshot.connectedServices == [.gitHub] && snapshot.serviceFilter == nil)
        #expect(connections.primary.loginCommand?.command == "gh auth login --hostname \(github.host)")
        let restored = SettingsManager(defaults: defaults)
        #expect(!restored.gitLabEnabled && restored.gitHubEnabled)
        #expect(restored.gitHubHost == github.host)
        await connections.setEnabled(false, for: .gitHub)
        #expect(connections.primary.needsServiceSetup)
        #expect(!SettingsManager(defaults: defaults).gitHubEnabled)
        let navigation = SettingsNavigation()
        var opened: SettingsNavigation.Tab?
        navigation.showIntegration { opened = navigation.selection }
        #expect(opened == .integration)
    }

    @Test func filterDoesNotChangeSessionsPermissionsOrWorkRouting() async throws {
        let suite = "CodeHostFilter.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        let github = InMemoryGitHub()
        defer { github.cleanup() }
        let hub = try await github.connect()
        let lab = InMemoryGitLab().service(host: "lab.example.test", username: github.login)
        settings.gitLabEnabled = true
        settings.gitHubEnabled = true
        settings.gitHubHost = github.host
        settings.resolvedHost = lab.resolvedHost
        settings.glabPath = lab.glabPath
        settings.ghPath = hub.glabPath
        let connections = CodeHostConnections(settings: settings, gitLab: lab, gitHub: hub, start: false)
        let one = CodeHostAccount(host: "lab.example.test", username: github.login, userID: 9)
        let two = CodeHostAccount(host: github.host, username: github.login, userID: 9)
        #expect(lab.confirmAuthenticatedAccount(one, revision: lab.accountRevision))
        #expect(hub.confirmAuthenticatedAccount(two, revision: hub.accountRevision))
        lab.authStatus = .authenticated
        let labAccount = try #require(lab.boardAccount)
        let hubAccount = try #require(hub.boardAccount)
        #expect(connections.applyBoardSources([labAccount: .all]))
        #expect(!connections.primary.showsRepositoryService)
        #expect(connections.applyBoardSources([labAccount: .all, hubAccount: .all]))
        #expect(connections.primary.showsRepositoryService)
        let left = MRAutomationScope.Target.mergeRequest(host: one.host, username: one.username, projectID: 7, iid: 13)
        let right = MRAutomationScope.Target.mergeRequest(host: two.host, username: two.username, projectID: 7, iid: 13)
        #expect(settings.accountReadyForWrites(left) && settings.accountReadyForWrites(right))
        let identities = RemoteConnectedBoard(connections.primary, filter: nil).identities
        let profile = settings.automation
        connections.filter(.gitLab)
        #expect(connections.visible.map(\.provider) == [.gitLab])
        #expect(connections.primary.showsRepositoryService)
        #expect(connections.monitor(for: github.url) === connections.gitHub)
        #expect(connections.monitor(for: URL(string: "https://lab.example.test/org/example/pull/13")!) == nil)
        #expect(try settings.workerService(host: github.host, requestURL: github.url).provider == .gitHub)
        #expect(try settings.workerService(host: one.host, requestURL: nil).provider == .gitLab)
        #expect(throws: (any Error).self) { try settings.workerService(host: one.host, requestURL: github.url) }
        let otherHost = URL(string: "https://other.example.test/org/example/pull/13")!
        #expect(throws: (any Error).self) { try settings.workerService(host: github.host, requestURL: otherHost, supplied: hub) }
        #expect(!settings.bindAuthenticatedAccount(two, provider: .gitLab))
        let remote = RemoteConnectedBoard(connections.primary, filter: nil)
        #expect(remote.identities == identities)
        #expect(remote.owner(of: "mr:7:13") === connections.gitLab)
        #expect(remote.owner(of: "mr:7:13:gh") === connections.gitHub)
        #expect(CodeHost.gitHub.account(in: remote.account) == "reviewer@code.example.test")
        #expect(RemoteConnectedBoard(connections.primary, filter: .gitHub).owner(of: "mr:7:13") == nil)
        let persisted = SettingsManager(defaults: defaults)
        #expect(persisted.codeHostFilter == .gitLab && persisted.gitHubEnabled && persisted.gitLabEnabled)
        #expect(settings.automation == profile)
        await connections.setEnabled(false, for: .gitLab)
        #expect(settings.accountReadyForWrites(right) && !settings.accountReadyForWrites(left))
        #expect(connections.visible.map(\.provider) == [.gitHub])
        #expect(!connections.primary.showsRepositoryService)
        #expect(connections.gitHub.signedIn)
        #expect(settings.automation == profile)
    }

    @Test func invalidHostsAndRedirectedResourcesAreRejected() {
        for host in ["https://github.com", "host/other", "x:8443", "u@host", "git..test", "-host", "../host", ""] {
            #expect(CodeHost.gitHubHostname(host) == nil)
        }
        #expect(CodeHost.gitHubHostname(" GitHub.COM ") == "github.com")
        for path in ["https://me@github.com/org/a/pull/1", "https://host/org/a/pull/01", "https://host/org%2Fa/pull/1",
                     "https://host/a/b/pull/-1", "https://host/org/../pull/1"] {
            #expect(URL(string: path)?.gitHubPullRequest == nil)
        }
    }
}

extension CodeHostConnectionsTests {
    @Test func sameProjectAndRequestNumbersRemainIndependentOnBothBoards() async throws {
        let suite = "CodeHostBoard.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        settings.automation.applyPreset(.manual, for: .codex)
        let api = InMemoryGitHub()
        let gitlab = InMemoryGitLab()
        defer { api.cleanup(); gitlab.close() }
        api.authorID = api.userID
        let hub = try await api.connect()
        let labHost = "lab.example.test:8443"
        let lab = gitlab.service(host: labHost, username: "other")
        settings.gitLabEnabled = true
        settings.gitHubEnabled = true
        settings.gitHubHost = api.host
        settings.resolvedHost = labHost
        settings.glabPath = lab.glabPath
        settings.ghPath = hub.glabPath
        let sessions = CodeHostConnections(settings: settings, gitLab: lab, gitHub: hub, start: false)
        lab.authStatus = .authenticated
        #expect(lab.confirmAuthenticatedAccount(.init(host: labHost, username: "other", userID: 9), revision: lab.accountRevision))
        let labAccount = try #require(lab.boardAccount)
        let hubAccount = try #require(hub.boardAccount)
        #expect(sessions.applyBoardSources([labAccount: .all, hubAccount: .all]))
        let original = try await hub.fetchMergeRequest(projectID: api.project, iid: api.iid, host: api.host)
        func mergeRequest(draft: Bool) throws -> ChangeRequest {
            try JSONDecoder().decode(ChangeRequest.self, from: JSONSerialization.data(withJSONObject: [
                "project_id": 7, "iid": 13, "author": ["id": 9, "username": "other", "name": "Other"],
                "title": "GitLab change", "web_url": "https://\(labHost)/org/example/-/merge_requests/13",
                "state": "opened", "draft": draft, "sha": api.head, "source_branch": "feature", "target_branch": "main", "labels": []
            ]))
        }
        let mr = try mergeRequest(draft: false)
        let left = MRAutomationScope.Target.mergeRequest(host: labHost, username: "other", projectID: 7, iid: 13)
        let right = MRAutomationScope.Target.mergeRequest(host: api.host, username: api.login, projectID: 7, iid: 13)
        settings.mrLifecycleLedger.record(mr, for: left)
        settings.mrLifecycleLedger.record(original, for: right)
        let initial = sessions.primary.connectedBoard
        #expect(initial.own.map(\.displayURL) == [mr.webURL, api.url])
        #expect(sessions.monitor(for: mr.webURL) === sessions.gitLab)
        #expect(sessions.monitor(for: api.url) === sessions.gitHub)
        let drag = try #require(initial.manualOrderEntries.last)
        #expect(BoardCardDrag.neighbors(in: initial.manualOrderEntries)[right]?.up == left)
        let revision = hub.accountRevision
        #expect(sessions.gitHub.moveBoardCard(right, to: left, accountRevision: revision))
        #expect(sessions.primary.connectedBoard.own.map(\.displayURL) == [api.url, mr.webURL])
        let combined = RemoteConnectedBoard(sessions.primary, filter: nil)
        let phone = combined.project(session: UUID(), order: true, actions: true, reviews: true)
        let lane = try #require(phone.lanes.first { $0.id == .own })
        #expect(lane.cards.map(\.id) == ["mr:7:13:gh", "mr:7:13"])
        #expect(lane.cards.first?.orderGroup != nil && lane.cards.first?.orderGroup == lane.cards.last?.orderGroup)
        let first = try #require(lane.cards.first)
        let source = try #require(phone.orderSource(for: first))
        let move = RemoteBoardOrderMove(source: source, destinationID: "mr:7:13")
        #expect(phone.permitsOrderMove(move))
        #expect(lane.cards.first?.viewer(in: phone.account) == api.login)
        #expect(lane.cards.last?.viewer(in: phone.account) == "other")
        #expect(sessions.primary.agentQuestionContext().cards.map(\.url) == [api.url, mr.webURL])
        sessions.filter(.gitHub)
        #expect(sessions.primary.agentQuestionContext().cards.map(\.url) == [api.url])
        #expect(sessions.primary.connectedBoard.own.map(\.displayURL) == [api.url])
        #expect(!sessions.gitHub.moveBoardCard(right, to: left, accountRevision: revision))
        #expect(RemoteConnectedBoard(sessions.primary, filter: nil).monitors.count == 2)
        sessions.filter(nil)

        api.isDraft = true
        let draftPR = try await hub.fetchMergeRequest(projectID: api.project, iid: api.iid, host: api.host)
        settings.mrLifecycleLedger.record(draftPR, for: right)
        let mixed = combined.project(session: phone.hostSession, order: true, actions: true, reviews: true)
        let mixedLane = try #require(mixed.lanes.first { $0.id == .own })
        #expect(sessions.primary.connectedBoard.own.map(\.displayURL) == [mr.webURL, api.url])
        #expect(mixedLane.cards.map(\.id) == ["mr:7:13", "mr:7:13:gh"])
        #expect(mixedLane.cards.first?.orderGroup != mixedLane.cards.last?.orderGroup)
        let rows = RemoteLaneRows(cards: mixedLane.cards, groupsDrafts: mixedLane.groupsDrafts == true)
        #expect(rows.positions.map(\.heading) == [nil, .drafts])

        // The same pair can be reordered again, but a drag begun in the ready section has expired.
        settings.mrLifecycleLedger.record(try mergeRequest(draft: true), for: left)
        let drafts = combined.project(session: phone.hostSession, order: true, actions: true, reviews: true)
        let draftLane = try #require(drafts.lanes.first { $0.id == .own })
        #expect(draftLane.cards.map(\.id) == lane.cards.map(\.id))
        #expect(draftLane.cards.first?.orderGroup != nil && draftLane.cards.first?.orderGroup == draftLane.cards.last?.orderGroup)
        #expect(!drafts.permitsOrderMove(move))

        settings.mrLifecycleLedger.record(mr, for: left)
        settings.mrLifecycleLedger.record(original, for: right)
        lab.currentUsername = "changed"
        lab.currentUsername = "other"
        let stale = BoardCardDrag(entry: drag, accountRevision: revision)
        #expect(stale.destination(beside: left, insertion: .after, in: sessions.primary.connectedBoard.manualOrderEntries) == nil)
    }
}

extension CodeHostConnectionsTests {
    @Test func enterpriseIsOptInAndHiddenInputNeverOverridesGitHubDotCom() {
        var selection = GitHubHostSelection(savedHost: "GitHub.COM")
        #expect(!selection.usesEnterprise && selection.domain.isEmpty)
        #expect(selection.hostname == "github.com")
        selection.usesEnterprise = true
        for input in ["", " ", "https://git.example.test", "company/path", "GitHub.com", "-invalid"] {
            selection.domain = input
            #expect(selection.hostname == nil)
        }
        selection.domain = " TEAM.ghe.com "
        #expect(selection.hostname == "team.ghe.com")
        selection.usesEnterprise = false
        #expect(selection.hostname == "github.com")
        selection.usesEnterprise = true
        #expect(selection.hostname == "team.ghe.com")
        selection.domain = "https://wrong.example"
        selection.usesEnterprise = false
        #expect(selection.hostname == "github.com")
    }

    @Test func savedEnterpriseReopensSelectedAndSwitchesOnlyOnApply() async throws {
        let suite = "CodeHostDomain.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let github = InMemoryGitHub()
        defer { github.cleanup() }
        let hub = try await github.connect()
        let settings = SettingsManager(defaults: defaults)
        settings.ghPath = hub.executableURL
        let connections = CodeHostConnections(settings: settings, gitHub: hub, start: false)
        var selection = GitHubHostSelection(savedHost: settings.gitHubHost)
        #expect(!selection.usesEnterprise)
        selection.usesEnterprise = true
        selection.domain = github.host.uppercased()
        await connections.setEnabled(true, for: .gitHub, hostname: selection.hostname)
        let saved = SettingsManager(defaults: defaults)
        selection = GitHubHostSelection(savedHost: saved.gitHubHost)
        #expect(selection.usesEnterprise && selection.domain == github.host)
        #expect(connections.gitHub.signedIn)
        #expect(connections.gitHub.loginCommand?.command == "gh auth login --hostname \(github.host)")
        selection.domain = ""
        #expect(!OnboardingView.canContinueSetup(monitor: connections.primary, hostname: selection.hostname))
        selection.usesEnterprise = false
        #expect(!OnboardingView.canContinueSetup(monitor: connections.primary, hostname: selection.hostname))
        #expect(settings.gitHubHost == github.host && hub.resolvedHost == github.host)
        github.host = "github.com"
        await connections.setEnabled(true, for: .gitHub, hostname: selection.hostname)
        #expect(connections.gitHub.signedIn && hub.resolvedHost == "github.com")
        #expect(connections.gitHub.loginCommand?.command == "gh auth login --hostname github.com")
        #expect(OnboardingView.canContinueSetup(monitor: connections.primary, hostname: selection.hostname))
        let restored = SettingsManager(defaults: defaults)
        #expect(!GitHubHostSelection(savedHost: restored.gitHubHost).usesEnterprise)
        settings.gitLabEnabled = true
        settings.resolvedHost = "lab.example.test"
        #expect(settings.validGitHubHost(" LAB.example.test ") == nil)
        await connections.setEnabled(true, for: .gitHub, hostname: "lab.example.test")
        #expect(settings.gitHubHost == "github.com" && connections.gitHub.signedIn)
    }

    @Test func enablingChecksBothAccountsAndReturningFromTerminalOnlyProbesPendingLogins() async throws {
        let suite = "CodeHostLoginReturn.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        let github = InMemoryGitHub()
        defer { github.cleanup() }
        let hub = try await github.connect()
        settings.ghPath = hub.executableURL
        github.signedIn = false
        github.requested = []
        let gitlab = InMemoryGitLab()
        let lab = gitlab.service(host: "lab.example.test", username: "old")
        settings.glabPath = lab.executableURL
        gitlab.handler = { request in
            switch request.command {
            case "config get host": return InMemoryGitLab.output("lab.example.test")
            case "api /user --hostname lab.example.test": return try InMemoryGitLab.json(["username": "reader", "id": 9])
            case "auth status":
                return gitlab.has("authenticated") ? InMemoryGitLab.output(error: "Logged in to lab.example.test as reader")
                    : InMemoryGitLab.output(error: "no GitLab instances have been authenticated with glab. Run glab auth login.", code: 1)
            default: return try gitlab.unexpected(request)
            }
        }
        defer { gitlab.handler = nil }
        let connections = CodeHostConnections(settings: settings, gitLab: lab, gitHub: hub, start: false)
        await connections.recheckAccessOnActivation()
        #expect(github.requested.isEmpty && gitlab.requests.isEmpty)
        #expect(connections.gitHub.loginCommand == nil && connections.gitLab.loginCommand == nil)
        await connections.setEnabled(true, for: .gitHub, hostname: github.host)
        await connections.setEnabled(true, for: .gitLab)
        #expect(github.requested == ["user"])
        #expect(gitlab.requests.map(\.command) == ["config get host", "auth status"])
        #expect(connections.gitHub.awaitingSignIn && connections.gitLab.awaitingSignIn)
        #expect(hub.authStatus == .notAuthenticated && lab.authStatus == .notAuthenticated)
        #expect(connections.gitHub.pendingLoginCommand?.command == "gh auth login --hostname \(github.host)")
        #expect(connections.gitLab.pendingLoginCommand?.command == "glab auth login")
        github.signedIn = true
        await connections.recheckAccessOnActivation()
        #expect(connections.gitHub.signedIn && !connections.gitLab.signedIn)
        #expect(connections.gitHub.pendingLoginCommand == nil && connections.gitLab.pendingLoginCommand != nil)
        #expect(github.requested == ["user", "user"])
        gitlab.write("authenticated")
        await connections.recheckAccessOnActivation()
        #expect(connections.gitLab.signedIn && lab.currentUsername == "reader")
        #expect(github.requested == ["user", "user"])
        let count = gitlab.requests.count
        await connections.recheckAccessOnActivation()
        #expect(github.requested.count == 2 && gitlab.requests.count == count)
        github.signedIn = false
        await connections.gitHub.checkConnection()
        #expect(!connections.gitHub.signedIn && connections.gitHub.awaitingSignIn)
        await connections.setEnabled(false, for: .gitHub)
        await connections.recheckAccessOnActivation()
        #expect(github.requested.count == 3 && gitlab.requests.count == count)
    }

    @Test func aRecheckClearsRemovedExecutablesAndCannotResurrectDisconnectedSessions() async throws {
        let suite = "CodeHostCLI.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let github = InMemoryGitHub()
        defer { github.cleanup() }
        let hub = try await github.connect()
        let settings = SettingsManager(defaults: defaults)
        let tool = try #require(hub.executableURL)
        settings.ghPath = tool
        settings.gitHubEnabled = true
        settings.gitHubHost = github.host
        let connections = CodeHostConnections(settings: settings, gitHub: hub, start: false)
        let owner = connections.gitHub
        #expect(owner.signedIn)
        await owner.checkConnection { _, _ in nil }
        #expect(!owner.signedIn && hub.currentUsername == nil && owner.lastError == .cliNotInstalled)
        #expect(owner.loginCommand == nil && SettingsManager(defaults: defaults).ghPath == nil)
        await owner.checkConnection { _, _ in tool }
        #expect(owner.signedIn && owner.lastError == nil)
        #expect(SettingsManager(defaults: defaults).ghPath == tool)
        let before = github.requested.count
        await owner.checkConnection { _, _ in
            await owner.checkConnection { _, _ in
                Issue.record("Concurrent check should be ignored")
                return tool
            }
            await connections.setEnabled(false, for: .gitHub)
            return tool
        }
        #expect(!owner.isCheckingConnection && !owner.signedIn && hub.executableURL == nil)
        #expect(github.requested.count == before)
    }
}

extension CodeHostConnectionsTests {
    @Test func transportProblemsDoNotSuggestSigningInAgain() async throws {
        let suite = "CodeHostOffline.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let github = InMemoryGitHub()
        defer { github.cleanup() }
        let hub = try await github.connect()
        let settings = SettingsManager(defaults: defaults)
        settings.ghPath = hub.executableURL
        settings.gitHubHost = github.host
        hub.disconnect()
        github.offline = true
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        let lab = gitlab.service(host: "lab.example.test", username: "reader")
        settings.glabPath = lab.executableURL
        lab.disconnect()
        gitlab.handler = { request in
            if request.arguments.first == "config" { return InMemoryGitLab.output("lab.example.test") }
            return InMemoryGitLab.output(error: "network is unreachable", code: 1)
        }
        let connections = CodeHostConnections(settings: settings, gitLab: lab, gitHub: hub, start: false)
        for provider in CodeHost.allCases {
            await connections.setEnabled(true, for: provider)
            let session = connections.monitor(provider)
            #expect(session.glab.executableURL != nil)
            #expect(session.glab.authStatus == .unknown)
            #expect(session.pendingLoginCommand == nil)
        }
    }
}

extension CodeHostConnectionsTests {
    @Test func settingsChecksOnceWhenSignedOutAndLoadsOnlyAfterChoosingSources() async throws {
        let suite = "CodeHostSettingsLogin.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let github = InMemoryGitHub()
        defer { github.cleanup() }
        let hub = try await github.connect()
        let settings = SettingsManager(defaults: defaults)
        settings.ghPath = hub.executableURL
        settings.onboardingCompleted = true
        settings.automation.applyPreset(.manual, for: .codex)
        github.signedIn = false
        github.requested = []
        github.additionalEndpoint = { endpoint, arguments, _ in
            guard endpoint == "notifications?all=false&per_page=100", arguments.contains("--slurp") else {
                throw InMemoryGitHub.Failure.unexpected
            }
            return [[]]
        }
        let connections = CodeHostConnections(settings: settings, gitHub: hub, start: false)
        let session = connections.gitHub
        defer { session.stopTimer() }
        await connections.setEnabled(true, for: .gitHub, hostname: github.host)
        #expect(session.lastError == .notAuthenticated && session.awaitingSignIn)
        #expect(github.requested == ["user"])
        #expect(session.lastRefresh == nil)
        github.signedIn = true
        await connections.recheckAccessOnActivation()
        #expect(session.signedIn && session.pendingLoginCommand == nil)
        #expect(session.lastError == nil)
        #expect(session.needsBoardSources)
        let account = try #require(hub.boardAccount)
        var draft = BoardSourcesDraft()
        draft.set(.all, for: account)
        await connections.refresh()
        await session.refreshNow()
        session.authoredMergeRequests.setVisible(true)
        #expect(session.lastRefresh == nil)
        #expect(github.requested == ["user", "user"])
        let applied = draft.apply(to: session)
        #expect(applied)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while session.lastRefresh == nil && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(session.lastRefresh != nil)
        #expect(github.requested.contains { $0.hasPrefix("notifications?") })
        let reads = github.requested.count
        #expect(connections.applyBoardSources([account: .none]))
        await session.refreshNow()
        #expect(github.requested.count == reads)
        #expect(session.needsBoardSources && connections.boardServices.isEmpty)
    }
}
