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
        if !legacy {
            #expect(connections.primary.needsServiceSetup)
            let empty = RemoteConnectedBoard(connections.primary, filter: .gitHub)
                .project(session: UUID(), order: true, actions: true, reviews: true)
            #expect(empty.connectedServices == [] && empty.partial && empty.lanes.isEmpty)
            settings.gitLabEnabled = true
            settings.gitHubEnabled = true
            connections.skipSetup(keepAuthenticated: false)
            #expect(connections.enabled.isEmpty)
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
        #expect(!connections.primary.needsServiceSetup)
        #expect(OnboardingView.canContinueSetup(monitor: connections.primary, hostname: github.host.uppercased()))
        #expect(!OnboardingView.canContinueSetup(monitor: connections.primary, hostname: "edited.test"))
        #expect(!OnboardingView.canContinueSetup(monitor: connections.primary, hostname: "https://github.com"))
        let phone = RemoteConnectedBoard(connections.primary, filter: .gitLab)
            .project(session: UUID(), order: true, actions: true, reviews: true)
        let snapshot = try JSONDecoder().decode(RemoteBoard.self, from: JSONEncoder().encode(phone))
        #expect(snapshot.connectedServices == [.gitHub] && snapshot.serviceFilter == nil)
        #expect(connections.primary.signInCommand == "gh auth login --hostname \(github.host)")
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
        let left = MRAutomationScope.Target.mergeRequest(host: one.host, username: one.username, projectID: 7, iid: 13)
        let right = MRAutomationScope.Target.mergeRequest(host: two.host, username: two.username, projectID: 7, iid: 13)
        #expect(settings.accountReadyForWrites(left) && settings.accountReadyForWrites(right))
        let identities = RemoteConnectedBoard(connections.primary, filter: nil).identities
        let profile = settings.automation
        connections.filter(.gitLab)
        #expect(connections.visible.map(\.provider) == [.gitLab])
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
        let original = try await hub.fetchMergeRequest(projectID: api.project, iid: api.iid, host: api.host)
        let mr = try JSONDecoder().decode(ChangeRequest.self, from: JSONSerialization.data(withJSONObject: [
            "project_id": 7, "iid": 13, "author": ["id": 9, "username": "other", "name": "Other"],
            "title": "GitLab change", "web_url": "https://\(labHost)/org/example/-/merge_requests/13",
            "state": "opened", "draft": false, "sha": api.head, "source_branch": "feature", "target_branch": "main", "labels": []
        ]))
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
        #expect(lane.cards.first?.viewer(in: phone.account) == api.login)
        #expect(lane.cards.last?.viewer(in: phone.account) == "other")
        #expect(sessions.primary.agentQuestionContext().cards.map(\.url) == [api.url, mr.webURL])
        sessions.filter(.gitHub)
        #expect(sessions.primary.agentQuestionContext().cards.map(\.url) == [api.url])
        #expect(sessions.primary.connectedBoard.own.map(\.displayURL) == [api.url])
        #expect(!sessions.gitHub.moveBoardCard(right, to: left, accountRevision: revision))
        #expect(RemoteConnectedBoard(sessions.primary, filter: nil).monitors.count == 2)
        sessions.filter(nil)
        lab.currentUsername = "changed"
        lab.currentUsername = "other"
        let stale = BoardCardDrag(entry: drag, accountRevision: revision)
        #expect(stale.destination(beside: left, insertion: .after, in: sessions.primary.connectedBoard.manualOrderEntries) == nil)
    }
}
