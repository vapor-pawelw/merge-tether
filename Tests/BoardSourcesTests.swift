import Foundation
import MergeTetherRemote
import Testing
@testable import MergeTether

@MainActor
struct BoardSourcesTests {
    private let suite = "BoardSources.\(UUID().uuidString)"
    private let host = "lab.example.test"
    private let lab = InMemoryGitLab()
    private let hub = InMemoryGitHub()

    private func cleanup() {
        lab.close()
        hub.additionalEndpoint = nil
        hub.onRead = nil
        hub.organizationAccessResponse = nil
        hub.cleanup()
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    private func setup(defaults: UserDefaults? = nil, notifications: NotificationService = .init(
        authorization: { .denied }, post: { _ in Issue.record("Unexpected notification") }
    )) async throws -> CodeHostConnections {
        let settings = SettingsManager(defaults: try #require(defaults ?? UserDefaults(suiteName: suite)))
        let gitHub = try await hub.connect()
        let gitLab = lab.service(host: host, username: hub.login)
        settings.gitLabEnabled = true
        settings.gitHubEnabled = true
        settings.gitHubHost = hub.host
        settings.resolvedHost = host
        settings.ghPath = gitHub.executableURL
        settings.glabPath = gitLab.executableURL
        settings.automation.applyPreset(.manual, for: .codex)
        let connections = CodeHostConnections(settings: settings, gitLab: gitLab, gitHub: gitHub,
            notifications: notifications, start: false)
        gitLab.authStatus = .authenticated
        try #require(gitLab.confirmAuthenticatedAccount(.init(host: host, username: hub.login, userID: hub.userID),
                                                       revision: gitLab.accountRevision))
        hub.requested = []
        return connections
    }

    @Test func everythingIsExclusiveAndIndividualSelectionsUseExactNamespaces() {
        var selection = BoardSources.none
        #expect(selection.filter(for: "reader").isEmpty)
        selection.setPersonal(true)
        selection.setGroup("Work", isOn: true)
        let filter = selection.filter(for: "Reader")
        #expect(filter.includes(path: "reader/private"))
        #expect(filter.includes(path: "WORK/subgroup/repo"))
        #expect(!filter.includes(path: "work-archive/repo"))
        #expect(!filter.includes(path: "other/reader/project"))
        #expect(!filter.includes(path: "work"))
        #expect(!filter.includes(path: "work/../other/project"))
        selection = .all
        #expect(!selection.personal && selection.groups.isEmpty)
        #expect(selection.filter(for: "reader").includes(path: "outside/repo"))
        selection.setGroup("work", isOn: true)
        #expect(!selection.personal && selection.groups == ["work"])
        selection.setGroup("WORK", isOn: false)
        #expect(selection == .none)
        selection = .all
        selection.setPersonal(true)
        #expect(selection.personal && selection.groups.isEmpty)
        #expect(!selection.filter(for: "reader").includes(path: "outside/repo"))
        #expect(BoardRepositoryFilter.topLevelGroups(["", "/bad", "..", "bad name", "bad?query", "Org/api", "Org/web"]) == ["Org"])
    }

    @Test(arguments: [true, false])
    func upgradePreservesEverythingOnlyForPreviouslyConnectedAccounts(githubWasConnected: Bool) async throws {
        defer { cleanup() }
        let defaults = try #require(UserDefaults(suiteName: suite))
        let connections = try await setup(defaults: defaults)
        let gh = try #require(connections.gitHub.glab.boardAccount)
        let gl = try #require(connections.gitLab.glab.boardAccount)
        let settings = connections.settings
        try #require(settings.bindAuthenticatedAccount(.init(host: gh.host, username: gh.username, userID: gh.userID), provider: .gitHub))
        settings.onboardingCompleted = true
        settings.gitHubEnabled = githubWasConnected
        try #require(settings.save())
        // The pre-selection release persisted authenticated IDs and switches.
        defaults.removeObject(forKey: "boardSourcesByAccount")
        let upgraded = SettingsManager(defaults: defaults)
        #expect(defaults.object(forKey: "boardSourcesByAccount") == nil)
        #expect(upgraded.boardSources(for: gl) == .all)
        #expect(upgraded.boardSources(for: gh) == (githubWasConnected ? .all : .none))
        let otherLogin = BoardSourceAccount(provider: gl.provider, host: gl.host, userID: 133, username: gl.username)
        let otherHost = BoardSourceAccount(provider: gh.provider, host: "github.com", userID: gh.userID, username: gh.username)
        #expect(upgraded.boardSources(for: otherLogin) == .none)
        #expect(upgraded.boardSources(for: otherHost) == .none)
        upgraded.gitHubEnabled = true
        try #require(upgraded.save())
        let restarted = SettingsManager(defaults: defaults)
        #expect(restarted.boardSources(for: gl) == .all)
        #expect(restarted.boardSources(for: gh) == (githubWasConnected ? .all : .none))
        restarted.boardSourcesByAccount[gl.id] = BoardSources.none
        try #require(restarted.save())
        #expect(SettingsManager(defaults: defaults).boardSources(for: gl) == .none)
    }

    @Test func anUnselectedAccountStaysEmptyAfterCompletingSetupAndRestarting() async throws {
        defer { cleanup() }
        let connections = try await setup()
        let account = try #require(connections.gitLab.glab.boardAccount)
        connections.settings.onboardingCompleted = true
        try #require(connections.settings.save())
        let restarted = SettingsManager(defaults: try #require(UserDefaults(suiteName: suite)))
        #expect(restarted.boardSources(for: account) == .none)
    }

    @Test func paginatedMembershipsDoNotLoadTheBoardAndDraftsCommitTogether() async throws {
        defer { cleanup() }
        let connections = try await setup()
        let monitor = connections.primary
        let gitHub = connections.gitHub.glab
        let gitLab = connections.gitLab.glab
        let gh = try #require(gitHub.boardAccount)
        let gl = try #require(gitLab.boardAccount)
        #expect(connections.boardServices.isEmpty && monitor.needsBoardSources)
        #expect(OnboardingView.afterLogin(in: monitor) == .sources)
        hub.additionalEndpoint = { endpoint, args, _ in
            guard endpoint == "user/orgs?per_page=100", args.contains("--paginate"), args.contains("--slurp") else {
                throw InMemoryGitHub.Failure.unexpected
            }
            return [[["login": "Zeta"], ["login": "Org"]], [["login": "Alpha"], ["login": "Org"]]]
        }
        lab.handler = { request in
            switch request.endpoint {
            case "/groups?all_available=false&per_page=100":
                #expect(request.arguments.contains("--paginate"))
                #expect(request.arguments.contains(self.host))
                return InMemoryGitLab.output(#"[{"full_path":"Engineering/ios"},{"full_path":"Research"}][{"full_path":"Engineering/web"}]"#)
            case "/user": return try InMemoryGitLab.json(["id": self.hub.userID, "username": self.hub.login])
            default: return try self.lab.unexpected(request)
            }
        }
        #expect(try await gitHub.boardGroups(for: gh) == ["Alpha", "Org", "Zeta"])
        #expect(try await gitLab.boardGroups(for: gl) == ["Engineering", "Research"])
        var draft = BoardSourcesDraft()
        #expect(!draft.hasChanges(in: monitor) && !draft.hasSelection(in: monitor))
        draft.set(.selected(personal: true, groups: ["org"]), for: gh)
        draft.set(.selected(personal: false, groups: ["engineering"]), for: gl)
        #expect(draft.hasChanges(in: monitor) && draft.hasSelection(in: monitor))
        await connections.refresh()
        #expect(try await gitHub.fetchAuthoredMergeRequests(host: gh.host).isEmpty)
        #expect(try await gitLab.fetchReviewAssignedMergeRequests(userID: gl.userID, host: gl.host).isEmpty)
        #expect(try await gitHub.fetchTodos(host: gh.host).get().isEmpty)
        #expect(try await gitLab.fetchTodos(host: gl.host).get().isEmpty)
        #expect(connections.visible.isEmpty)
        #expect(monitor.connectedBoard.own.isEmpty)
        #expect(connections.settings.boardSourcesByAccount.isEmpty)
        let applied = draft.apply(to: monitor)
        #expect(applied)
        #expect(!draft.hasChanges(in: monitor) && !monitor.needsServiceSetup)
        #expect(connections.visible.count == 2)
        // The rest of setup still runs before the first automatic read.
        #expect(hub.requested == ["user/orgs?per_page=100", "user"])
        #expect(lab.requests.map(\.endpoint) == ["/groups?all_available=false&per_page=100", "/user"])
        let restored = SettingsManager(defaults: try #require(UserDefaults(suiteName: suite)))
        #expect(restored.boardSources(for: gh) == .selected(personal: true, groups: ["org"]))
        #expect(restored.boardSources(for: gl) == .selected(personal: false, groups: ["engineering"]))
        let renamed = BoardSourceAccount(provider: gh.provider, host: gh.host, userID: gh.userID, username: "new-name")
        #expect(restored.boardSources(for: renamed).filter(for: renamed.username).includes(path: "new-name/my-repo"))
        for unrelated in [
            BoardSourceAccount(provider: .gitLab, host: gh.host, userID: gh.userID, username: gh.username),
            .init(provider: gh.provider, host: "github.com", userID: gh.userID, username: gh.username),
            .init(provider: gh.provider, host: gh.host, userID: gh.userID + 1, username: gh.username)
        ] {
            #expect(restored.boardSources(for: unrelated) == .none)
        }
    }

    @Test func githubSearchAndNotificationDetailsStayInsideTheSelection() async throws {
        defer { cleanup() }
        let connections = try await setup()
        let service = connections.gitHub.glab
        let account = try #require(service.boardAccount)
        hub.additionalEndpoint = { endpoint, _, _ in
            guard endpoint == "notifications?all=false&per_page=100" else { throw InMemoryGitHub.Failure.unexpected }
            return [[self.notification(id: 1, path: "org/example"), self.notification(id: 2, path: "outside/other")]]
        }
        #expect(connections.applyBoardSources([account: .selected(personal: true, groups: [])]))
        #expect(try await service.fetchAuthoredMergeRequests(host: account.host).isEmpty)
        #expect(hub.searches == ["is:pr is:open author:@me user:reviewer"])
        #expect(try await service.fetchTodos(host: account.host).get().isEmpty)
        #expect(!hub.requested.contains { $0.hasPrefix("repos/") })
        #expect(connections.applyBoardSources([account: .selected(personal: true, groups: ["org"])]))
        let requests = try await service.fetchReviewAssignedMergeRequests(userID: account.userID, host: account.host)
        #expect(requests.map(\.webURL) == [hub.url])
        #expect(hub.searches.suffix(2) == ["is:pr is:open review-requested:@me org:org", "is:pr is:open review-requested:@me user:reviewer"])
        let todos = try await service.fetchTodos(host: account.host).get()
        #expect(todos.map(\.id) == [1])
        #expect(!hub.requested.contains { $0.contains("outside/other") })
        #expect(connections.applyBoardSources([account: .all]))
        _ = try await service.fetchAuthoredMergeRequests(host: account.host)
        #expect(hub.searches.last == "is:pr is:open author:@me")
    }

    @Test func gitHubInboxKeepsCurrentPRsAndNotificationsWhenDraftDetailsFail() async throws {
        defer { cleanup() }
        let connections = try await setup()
        let monitor = connections.gitHub
        defer {
            monitor.authoredMergeRequests.setVisible(false)
            monitor.stopTimer()
            hub.transformPull = nil
            hub.pullListingResponse = nil
        }
        let account = try #require(monitor.glab.boardAccount)
        try #require(connections.applyBoardSources([account: .all]))
        connections.settings.onboardingCompleted = true
        hub.additionalEndpoint = { endpoint, _, _ in
            guard endpoint == "notifications?all=false&per_page=100" else { throw InMemoryGitHub.Failure.unexpected }
            var notification = self.notification(id: 1, path: "org/example")
            notification["repository"] = ["id": self.hub.project, "node_id": "repo", "full_name": "org/example"]
            return [[notification]]
        }
        hub.summary = "Previously loaded draft"
        monitor.authoredMergeRequests.setVisible(true)
        await monitor.refreshManually()

        try #require(monitor.inboxRefreshState == .current)
        let previousDrafts = try #require(monitor.attention.items.first { $0.url == hub.url }?.drafts)
        try #require(previousDrafts.count == 1)
        let notifications = monitor.currentAccountTodos
        try #require(notifications.map(\.id) == [1])
        var review = hub.review(80)
        review["comments"] = ["totalCount": 1]
        let inconsistentReviews = hub.connection([review])
        hub.transformPull = { pull in
            pull["title"] = "Updated pull request title"
            pull["reviews"] = inconsistentReviews
        }

        await monitor.refreshManually()

        try #require(monitor.lastRefresh != nil && monitor.lastError == nil && monitor.attention.hasSyncedCurrentCatalog)
        #expect(monitor.boardRefreshState == .current)
        #expect(monitor.inboxRefreshState == .partial)
        #expect(monitor.connectedBoard.inboxState == .partial)
        #expect(monitor.currentAccountTodos == notifications)
        let item = try #require(monitor.attention.items.first { $0.url == hub.url })
        #expect(item.title == "Updated pull request title")
        #expect(item.drafts == previousDrafts)
        #expect(item.automaticDraftIDs.isEmpty)
        let report = monitor.gitHubRefreshReport()
        #expect(report.contains("Read private review drafts — Pending review and thread comment counts differ (1)"))
        #expect(report.contains("Organization access: not checked for Everything"))
        #expect(!report.contains(hub.url.absoluteString))
        #expect(!report.contains(hub.summary))
        #expect(report.contains("No active or failed reads recorded for this session."))

        hub.pullListingResponse = { _ in throw InMemoryGitHub.Failure.offline }
        await monitor.refreshManually()
        #expect(monitor.inboxRefreshState == .unavailable)
        #expect(monitor.currentAccountTodos == notifications)

        hub.pullListingResponse = nil
        hub.transformPull = nil
        await monitor.refreshManually()

        #expect(!monitor.attention.hasError)
        #expect(monitor.inboxRefreshState == .current)
        let recovered = monitor.gitHubRefreshReport()
        #expect(recovered.contains("PR catalog and details at"))
        #expect(recovered.contains("No failures"))
        #expect(!recovered.contains("Read private review drafts"))
    }

    @Test(arguments: [true, false])
    func blockedGitHubOrganizationKeepsInboxAndRechecksOnActivation(requiresSSO: Bool) async throws {
        defer { cleanup() }
        let connections = try await setup()
        let monitor = connections.gitHub
        defer {
            monitor.authoredMergeRequests.setVisible(false)
            monitor.stopTimer()
        }
        let account = try #require(monitor.glab.boardAccount)
        try #require(connections.applyBoardSources([account: .selected(personal: true, groups: ["org"])]))
        connections.settings.onboardingCompleted = true
        var notificationID = 1
        hub.additionalEndpoint = { endpoint, _, _ in
            guard endpoint == "notifications?all=false&per_page=100" else { throw InMemoryGitHub.Failure.unexpected }
            var row = self.notification(id: notificationID, path: "org/example")
            row["repository"] = ["id": self.hub.project, "node_id": "repo", "full_name": "org/example"]
            row["reason"] = "review_requested"
            return [[row]]
        }
        monitor.authoredMergeRequests.setVisible(true)
        await monitor.refreshManually()
        try #require(monitor.inboxRefreshState == .current)
        let previous = monitor.currentAccountTodos
        try #require(previous.map(\.id) == [1])

        // Force a fresh probe without waiting for the short shared-read window.
        monitor.glab.githubState.organizationAccessCheckedAt = nil
        var probes = 0
        var validEvidence = true
        hub.organizationAccessResponse = { organization in
            #expect(organization == "org")
            probes += 1
            if !validEvidence { return Data() }
            let failure: InMemoryGitHub.JSON = ["type": "FORBIDDEN", "path": ["organization"], "extensions": [
                "saml_failure": requiresSSO, "ip_allow_list_failure": !requiresSSO
            ], "message": "Do not copy this private GitHub response"]
            let data = try JSONSerialization.data(withJSONObject: ["data": ["viewer": self.hub.actor,
                "organization": NSNull()], "errors": [failure]])
            return ProcessRunner.Output(stdout: data, stderr: "gh: error", exitCode: 1)
        }
        await monitor.refreshManually()
        let block = try #require(monitor.glab.gitHubOrganizationAccessBlock)
        #expect(block.reason == (requiresSSO ? .sso : .ipAllowList))
        #expect(block.organization == "org")
        #expect(block.signInURL?.absoluteString == (requiresSSO ? "https://\(hub.host)/org" : nil))
        #expect(monitor.signedIn && monitor.inboxRefreshState == .unavailable)
        #expect(monitor.currentAccountTodos == previous)
        #expect(probes == 1)
        let report = monitor.gitHubRefreshReport()
        #expect(report.contains(requiresSSO ? "requires SAML SSO" : "IP allow list denied access"))
        #expect(report.contains("Organization access: refresh at "))
        #expect(report.contains("checked=1/1, verified=0"))
        #expect(report.contains(requiresSSO ? "GraphQL FORBIDDEN (saml_failure=true)" : "GraphQL FORBIDDEN (ip_allow_list_failure=true)"))
        #expect(!report.contains(requiresSSO ? "ip_allow_list_failure" : "saml_failure"))
        #expect(!report.contains("Do not copy this private GitHub response"))

        validEvidence = false
        await connections.recheckAccessOnActivation()
        #expect(probes == 2)
        #expect(monitor.glab.gitHubOrganizationAccessBlock == block)
        #expect(monitor.currentAccountTodos == previous)
        let unconfirmed = monitor.gitHubRefreshReport()
        #expect(unconfirmed.contains("Organization access: recheck at "))
        #expect(unconfirmed.contains("Unconfirmed — Invalid GraphQL response"))
        #expect(unconfirmed.contains("active block:"))
        #expect(!unconfirmed.contains("GraphQL FORBIDDEN"))

        hub.organizationAccessResponse = nil
        notificationID = 2
        await connections.recheckAccessOnActivation()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while monitor.isRefreshingInbox && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(monitor.glab.gitHubOrganizationAccessBlock == nil)
        #expect(monitor.inboxRefreshState == .current)
        #expect(monitor.currentAccountTodos.map(\.id) == [2])
        let recovered = monitor.gitHubRefreshReport()
        #expect(recovered.contains("Organization access: recheck at "))
        #expect(recovered.contains("checked=1/1, verified=1"))
        #expect(!recovered.contains("active block:"))
        #expect(!recovered.contains("Unconfirmed"))
        #expect(hub.operations.isEmpty)
    }

    @Test func organizationDiagnosticsDoNotInferRestrictionsOrExposePrivateResponses() async throws {
        defer { cleanup() }
        let connections = try await setup()
        let monitor = connections.gitHub
        let account = try #require(monitor.glab.boardAccount)
        try #require(connections.applyBoardSources([account: .selected(personal: true, groups: ["confidential-team", "other-team"])]))
        let adapter = GitHubProvider(service: monitor.glab)
        var wrongViewer = false
        hub.organizationAccessResponse = { organization in
            if organization == "other-team" {
                return ProcessRunner.Output(stdout: Data(), stderr: "gh: private-token (HTTP 503)", exitCode: 1)
            }
            let viewer: InMemoryGitHub.JSON = wrongViewer ? ["databaseId": 105, "login": "private-login"] : self.hub.actor
            let failure: InMemoryGitHub.JSON = ["type": "FORBIDDEN", "path": ["organization"],
                "extensions": ["saml_failure": wrongViewer, "ip_allow_list_failure": false],
                "message": "private IP and organization"]
            let data = try JSONSerialization.data(withJSONObject: ["data": ["viewer": viewer], "errors": [failure]])
            return ProcessRunner.Output(stdout: data, stderr: "Access-Control-Expose-Headers: X-GitHub-SSO", exitCode: 1)
        }
        try await adapter.checkBoardOrganizationAccess(host: account.host)
        let report = monitor.gitHubRefreshReport()
        #expect(report.contains("checked=2/2, verified=0"))
        #expect(report.contains("Unconfirmed — GraphQL FORBIDDEN without a recognized restriction"))
        #expect(report.contains("Unconfirmed — gh exited with code 1, HTTP 503"))
        #expect(!report.contains("SSO") && !report.contains("private") && !report.contains("confidential-team"))
        #expect(monitor.glab.gitHubOrganizationAccessBlock == nil)

        wrongViewer = true
        try await adapter.checkBoardOrganizationAccess(host: account.host, force: true)
        let mismatched = monitor.gitHubRefreshReport()
        #expect(mismatched.contains("Unconfirmed — Sign-in or account verification failed"))
        #expect(!mismatched.contains("saml_failure") && !mismatched.contains("private-login"))
        #expect(monitor.glab.gitHubOrganizationAccessBlock == nil)
        try #require(connections.applyBoardSources([account: .selected(personal: true, groups: [])]))
        let changed = monitor.gitHubRefreshReport()
        #expect(changed.contains("Organization access: no organizations selected"))
        #expect(!changed.contains("Unconfirmed") && !changed.contains("HTTP 503"))
    }

    @Test func reviewRequestedInAnExcludedOrganizationDoesNotReachTheBoardNotificationsOrAutomation() async throws {
        defer { cleanup() }
        var delivered = 0
        var evaluated = false
        let notifications = NotificationService(authorization: {
            evaluated = true
            return .authorized
        }, post: { _ in delivered += 1 })
        let connections = try await setup(notifications: notifications)
        let monitor = connections.gitHub
        defer {
            monitor.authoredMergeRequests.setVisible(false)
            monitor.stopTimer()
        }
        let account = try #require(monitor.glab.boardAccount)
        let settings = connections.settings
        settings.automation.applyPreset(.trusted, for: .codex)
        settings.onboardingCompleted = true
        settings.notificationsEnabled = true
        hub.additionalEndpoint = { endpoint, _, _ in
            guard endpoint == "notifications?all=false&per_page=100" else { throw InMemoryGitHub.Failure.unexpected }
            return [[self.notification(id: 7, path: "org/example")]]
        }
        // The fixture returns an org/example PR even for a personal search.
        // Both that listing and its review_requested event must be ignored.
        try #require(connections.applyBoardSources([account: .selected(personal: true, groups: [])]))
        monitor.authoredMergeRequests.setVisible(true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while (monitor.isRefreshingInbox || monitor.boardRefreshState == .syncing || !evaluated) && .now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(monitor.boardRefreshState == .current)
        #expect(hub.requested.contains("notifications?all=false&per_page=100"))
        #expect(hub.searches.contains("is:pr is:open review-requested:@me user:reviewer"))
        #expect(hub.requested.allSatisfy { ["user", "graphql", "notifications?all=false&per_page=100"].contains($0) })
        #expect(monitor.currentAccountTodos.isEmpty && monitor.inboxItems.isEmpty)
        #expect(monitor.connectedBoard.reviewed.isEmpty && monitor.connectedBoard.otherMergeRequests.isEmpty)
        #expect(monitor.userAttention.count == 0 && monitor.autoHandledEventBanner == nil)
        #expect(settings.mrActionIntents.isEmpty && settings.assistantHandoffs.isEmpty)
        #expect(settings.reviewAssignments.entries(host: account.host, username: account.username)?.isEmpty == true)
        #expect(hub.operations.isEmpty && evaluated && delivered == 0)
    }

    private func notification(id: Int, path: String) -> InMemoryGitHub.JSON {
        let root = "https://\(hub.host)/api/v3/repos/\(path)/pulls"
        return ["id": String(id), "unread": true, "updated_at": hub.date, "reason": id == 1 ? "review_requested" : "mention",
            "subject": ["type": "PullRequest", "title": "Feature", "url": "\(root)/13",
                        "latest_comment_url": "\(root)/comments/43"],
            "repository": ["id": id, "node_id": "repo\(id)", "full_name": path] as InMemoryGitHub.JSON]
    }

    private func mergeRequest(_ id: Int, _ path: String) -> [String: Any] {
        ["project_id": id, "iid": 13, "author": ["id": hub.userID, "username": hub.login, "name": "Reader"],
         "title": "Change \(id)", "web_url": "https://\(host)/\(path)/-/merge_requests/13",
         "state": "opened", "draft": false, "sha": hub.head, "source_branch": "feature", "target_branch": "main", "labels": []]
    }

    private func todo(_ id: Int, _ path: String) -> [String: Any] {
        ["id": id, "action_name": "review_requested", "target_type": "MergeRequest",
         "target_url": "https://\(host)/\(path)/-/merge_requests/13", "body": "Review", "state": "pending",
         "created_at": "2026-01-01T00:00:00Z", "project": ["id": id, "name_with_namespace": path, "path_with_namespace": path],
         "author": ["id": 25, "username": "writer", "name": "Writer"],
         "target": ["id": 10, "iid": 13, "title": "Change", "state": "opened", "draft": false]]
    }

    @Test func gitlabProjectlessAndOutOfScopeTodosKeepTheirIDsWithoutBlockingTheInbox() async throws {
        defer { cleanup() }
        let connections = try await setup()
        let service = connections.gitLab.glab
        let account = try #require(service.boardAccount)
        let first = try JSONSerialization.data(withJSONObject: [todo(1, "engineering/client")])
        let sha = String(repeating: "a", count: 40)
        var commit = todo(2, "outside/project")
        commit["target_type"] = "Commit"
        commit["action_name"] = "mentioned"
        commit["target_url"] = "https://\(host)/outside/project/-/commit/\(sha)"
        commit["target"] = ["id": sha, "title": "Check change"]
        var epic = todo(3, "engineering/client")
        epic.removeValue(forKey: "project")
        epic["group"] = ["id": 55, "full_path": "engineering"] as [String: Any]
        epic["target_type"] = "Epic"
        epic["action_name"] = "mentioned"
        epic["target_url"] = "https://\(host)/groups/engineering/-/epics/13"
        var key = epic
        key.removeValue(forKey: "group")
        key["id"] = 4
        key["target_type"] = "Key"
        key["action_name"] = "ssh_key_expired"
        key["target_url"] = "https://\(host)/-/user_settings/ssh_keys/7"
        key["target"] = ["id": 7]
        let next = try JSONSerialization.data(withJSONObject: [commit, epic, key, todo(5, "engineering/app")])
        lab.handler = { request in
            guard request.command.contains("/todos?"), request.method == "GET" else { return try self.lab.unexpected(request) }
            return .init(stdout: first + next, stderr: "", exitCode: 0)
        }
        try #require(connections.applyBoardSources([account: .selected(personal: false, groups: ["engineering"])]))
        let selected = try await service.api.fetchInbox(host: host).get()
        #expect(selected.todos.map(\.id) == [1, 5])
        #expect(selected.excludedIDs == [2, 3, 4])
        try #require(connections.applyBoardSources([account: .all]))
        let all = try await service.api.fetchInbox(host: host).get()
        #expect(all.todos.map(\.id) == [1, 2, 5])
        #expect(all.excludedIDs == [3, 4])
    }

    @Test func gitlabRestrictsGroupQueriesAndFiltersPersonalListingsAndTodos() async throws {
        defer { cleanup() }
        let connections = try await setup()
        let service = connections.gitLab.glab
        let account = try #require(service.boardAccount)
        let paths = ["engineering/mobile/client", "reviewer/personal", "engineering-old/admin"]
        lab.handler = { request in
            if request.command.contains("/todos?") {
                return try InMemoryGitLab.json(paths.enumerated().map { self.todo($0.offset + 1, $0.element) })
            }
            guard request.endpoint.contains("/merge_requests?") else { return try self.lab.unexpected(request) }
            return try InMemoryGitLab.json(paths.enumerated().map { self.mergeRequest($0.offset + 1, $0.element) })
        }
        #expect(connections.applyBoardSources([account: .selected(personal: false, groups: ["engineering"])]))
        let groups = try await service.fetchAuthoredMergeRequests(host: host)
        #expect(groups.map(\.projectID) == [1])
        #expect(lab.requests.last?.endpoint.hasPrefix("/groups/engineering/merge_requests?scope=created_by_me") == true)
        let reviews = try await service.fetchReviewAssignedMergeRequests(userID: account.userID, host: host)
        #expect(reviews.map(\.projectID) == [1])
        #expect(lab.requests.last?.endpoint.hasPrefix("/groups/engineering/merge_requests?scope=all") == true)
        #expect(try await service.fetchTodos(host: host).get().map(\.id) == [1])
        #expect(connections.applyBoardSources([account: .selected(personal: false, groups: ["engineering", "engineering-old"])]))
        #expect(try await service.fetchAuthoredMergeRequests(host: host).map(\.projectID) == [1, 3])
        #expect(lab.requests.suffix(2).map { $0.endpoint.components(separatedBy: "?")[0] } ==
            ["/groups/engineering/merge_requests", "/groups/engineering-old/merge_requests"])
        #expect(connections.applyBoardSources([account: .selected(personal: true, groups: ["engineering"])]))
        #expect(try await service.fetchAuthoredMergeRequests(host: host).map(\.projectID) == [1, 2])
        #expect(lab.requests.last?.endpoint.hasPrefix("/merge_requests?scope=created_by_me") == true)
        #expect(try await service.fetchTodos(host: host).get().map(\.id) == [1, 2])
    }

    @Test func anOfflineRefreshKeepsSelectedInboxItemsAndHiddenEventsDoNotLoseActionReceipts() async throws {
        defer { cleanup() }
        let connections = try await setup()
        let monitor = connections.gitLab
        let account = try #require(monitor.glab.boardAccount)
        func issue(_ id: Int, _ path: String) -> [String: Any] {
            var value = todo(id, path)
            value["target_type"] = "Issue"
            value["target_url"] = "https://\(host)/\(path)/-/issues/13"
            value["action_name"] = "assigned"
            return value
        }
        let events = [issue(1, "work/project"), issue(2, "outside/project")]
        lab.handler = { request in
            if request.endpoint == "/user" {
                return try InMemoryGitLab.json(["username": account.username, "id": account.userID])
            }
            if request.command.contains("/todos?") {
                if self.lab.has("offline") { return InMemoryGitLab.output(error: "HTTP 503", code: 1) }
                return try InMemoryGitLab.json(events)
            }
            return try self.lab.unexpected(request)
        }
        try #require(connections.applyBoardSources([account: .all]))
        await monitor.refreshNow()
        #expect(Set(monitor.currentAccountTodos.map(\.id)) == [1, 2])
        let receipt = TodoAutomationReceipt(host: host, username: hub.login, todoID: 2)
        connections.settings.automationReceipts.insert(receipt)
        try #require(connections.applyBoardSources([account: .selected(personal: false, groups: ["work"])]))
        #expect(monitor.currentAccountTodos.map(\.id) == [1])
        lab.write("offline")
        await monitor.refreshNow()
        #expect(monitor.lastError != nil && monitor.lastRefresh != nil)
        #expect(monitor.visibleTodos.map(\.id) == [1])
        lab.remove("offline")
        await monitor.refreshNow()
        await monitor.refreshNow()
        #expect(monitor.lastError == nil && monitor.currentAccountTodos.map(\.id) == [1])
        #expect(connections.settings.automationReceipts.contains(receipt))
        try #require(connections.applyBoardSources([account: .none]))
        #expect(monitor.allTodos.isEmpty && monitor.currentAccountTodos.isEmpty)
    }

    @Test func narrowingSourcesImmediatelyHidesSavedCardsLocallyAndOnThePhoneWithoutDeletingThem() async throws {
        defer { cleanup() }
        let connections = try await setup()
        let settings = connections.settings
        let monitor = connections.gitLab
        let account = try #require(monitor.glab.boardAccount)
        let gh = try #require(connections.gitHub.glab.boardAccount)
        let paths = ["engineering/mobile/client", "reviewer/personal", "engineering-old/admin"]
        for (index, path) in paths.enumerated() {
            let request = try JSONDecoder().decode(ChangeRequest.self,
                from: JSONSerialization.data(withJSONObject: mergeRequest(index + 1, path)))
            let target = MRAutomationScope.Target.mergeRequest(host: host, username: hub.login, projectID: index + 1, iid: 13)
            settings.mrLifecycleLedger.record(request, for: target)
        }
        let previous = RemoteConnectedBoard(monitor, filter: nil)
        #expect(monitor.connectedBoard.own.isEmpty && previous.monitors.isEmpty)
        #expect(connections.applyBoardSources([account: .all, gh: .all]))
        connections.filter(.gitHub)
        #expect(monitor.boardSnapshot.own.count == 3)
        let revisions = RemoteConnectedBoard(monitor, filter: nil).identities
        let selected = BoardSources.selected(personal: false, groups: ["engineering"])
        #expect(connections.applyBoardSources([account: selected, gh: .none]))
        #expect(settings.codeHostFilter == nil)
        #expect(monitor.connectedBoard.own.map(\.id.projectID) == [1])
        #expect(monitor.boardSnapshot.own.map(\.id.projectID) == [1])
        let updated = RemoteConnectedBoard(monitor, filter: .gitHub)
        #expect(updated.identities != revisions && updated.filter == nil)
        let board = updated.project(session: UUID(), order: true, actions: true, reviews: true)
        #expect(board.connectedServices == [.gitLab])
        #expect(board.lanes.flatMap(\.cards).count == 1)
        let allowed = URL(string: "https://\(host)/engineering/mobile/client/-/merge_requests/13")!
        let excluded = URL(string: "https://\(host)/engineering-old/admin/-/merge_requests/13")!
        #expect(connections.monitor(for: allowed) === monitor)
        #expect(connections.monitor(for: excluded) == nil)
        #expect(monitor.glab.includesBoardTarget(.mergeRequest(host: host, username: hub.login, projectID: 1, iid: 13)))
        #expect(!monitor.glab.includesBoardTarget(.mergeRequest(host: host, username: hub.login, projectID: 3, iid: 13)))
        let revision = monitor.glab.accountRevision
        #expect(connections.applyBoardSources([account: selected]))
        #expect(monitor.glab.accountRevision == revision)
        #expect(connections.applyBoardSources([account: .none]))
        #expect(monitor.needsBoardSources && monitor.connectedBoard.own.isEmpty && monitor.boardSnapshot.own.isEmpty)
        #expect(RemoteConnectedBoard(monitor, filter: nil).project(session: UUID(), order: true, actions: true, reviews: true).lanes.isEmpty)
        #expect(connections.applyBoardSources([account: .all]))
        #expect(monitor.boardSnapshot.own.count == 3)
        #expect(lab.requests.isEmpty && hub.requested.isEmpty)
    }

    @Test func interruptedListingCannotReplaceNewScopeAndAnAccountSwitchCannotApplyOldEdits() async throws {
        defer { cleanup() }
        let connections = try await setup()
        let service = connections.gitLab.glab
        let account = try #require(service.boardAccount)
        let gh = try #require(connections.gitHub.glab.boardAccount)
        let original = BoardSources.selected(personal: false, groups: ["engineering"])
        #expect(connections.applyBoardSources([account: original]))
        lab.handler = { request in
            guard request.endpoint.hasPrefix("/groups/engineering/") else { return try self.lab.unexpected(request) }
            self.lab.write("reading")
            try await self.lab.waitFor("resume")
            return try InMemoryGitLab.json([self.mergeRequest(3, "engineering/mobile/client")])
        }
        let pending = Task { try await service.fetchAuthoredMergeRequests(host: host) }
        try await lab.waitFor("reading")
        #expect(connections.applyBoardSources([account: .none]))
        lab.write("resume")
        do {
            _ = try await pending.value
            Issue.record("A stale catalog read was accepted")
        } catch { }
        service.currentUsername = "other"
        try #require(service.confirmAuthenticatedAccount(.init(host: host, username: "other", userID: 25),
                                                        revision: service.accountRevision))
        #expect(!connections.applyBoardSources([account: .all, gh: .all]))
        #expect(connections.settings.boardSources(for: gh) == .none)
        #expect(connections.settings.boardSources(for: account) == .none)
        #expect(connections.boardServices.isEmpty)
    }

    @Test func applyingWhileGroupsLoadRetriesOnlyForTheSameAccount() async throws {
        defer { cleanup() }
        let connections = try await setup()
        let service = connections.gitLab.glab
        let account = try #require(service.boardAccount)
        var reads = 0
        lab.handler = { request in
            switch request.endpoint {
            case "/groups?all_available=false&per_page=100":
                reads += 1
                if reads == 1 {
                    self.lab.write("reading")
                    try await self.lab.waitFor("resume")
                    return try InMemoryGitLab.json([["full_path": "old"]])
                }
                return try InMemoryGitLab.json([["full_path": "current"]])
            case "/user": return try InMemoryGitLab.json(["id": account.userID, "username": account.username])
            default: return try self.lab.unexpected(request)
            }
        }
        let pending = Task { try await service.boardGroups(for: account) }
        try await lab.waitFor("reading")
        #expect(connections.applyBoardSources([account: .all]))
        lab.write("resume")
        #expect(try await pending.value == ["current"])
        #expect(reads == 2)
    }

    @Test func membershipFailureOrLoginChangeNeverEnablesEverything() async throws {
        defer { cleanup() }
        let connections = try await setup()
        let service = connections.gitHub.glab
        let account = try #require(service.boardAccount)
        hub.offline = true
        await #expect(throws: (any Error).self) { try await service.boardGroups(for: account) }
        #expect(connections.boardServices.isEmpty)
        hub.offline = false
        hub.additionalEndpoint = { _, _, _ in
            self.hub.userID = 34
            return [[["login": "other"]]]
        }
        await #expect(throws: (any Error).self) { try await service.boardGroups(for: account) }
        #expect(connections.boardServices.isEmpty && service.boardFilter.isEmpty)
        #expect(!hub.requested.contains { $0 == "graphql" || $0.hasPrefix("notifications?") })
    }

    @Test func failedSaveKeepsThePreviousScopeAndTheUnappliedDraft() async throws {
        defer { cleanup() }
        let defaults = try #require(PersistenceFaultDefaults(suiteName: suite))
        let connections = try await setup(defaults: defaults)
        let monitor = connections.gitLab
        let labAccount = try #require(monitor.glab.boardAccount)
        let hubAccount = try #require(connections.gitHub.glab.boardAccount)
        let original = BoardSources.selected(personal: true, groups: [])
        try #require(connections.applyBoardSources([labAccount: original]))
        let previous = monitor.glab.accountRevision
        var draft = BoardSourcesDraft()
        draft.set(.all, for: hubAccount)
        draft.set(.none, for: labAccount)
        defaults.rejectedKey = "boardSourcesByAccount"
        let applied = draft.apply(to: monitor)
        #expect(!applied && draft.failed && draft.hasChanges(in: monitor))
        #expect(monitor.glab.accountRevision == previous)
        #expect(connections.boardServices.map(\.provider) == [.gitLab])
        let restored = SettingsManager(defaults: defaults)
        #expect(restored.boardSources(for: labAccount) == original)
        #expect(restored.boardSources(for: hubAccount) == .none)
        #expect(hub.requested.isEmpty && lab.requests.isEmpty)
    }

    @Test func expandingSourcesDoesNotReplayAssignmentsAndNarrowingPreservesTheirHistory() throws {
        defer { cleanup() }
        func review(_ id: Int, _ path: String) throws -> ChangeRequest {
            var value = mergeRequest(id, path)
            value["author"] = ["id": 25, "username": "writer", "name": "Writer"]
            return try JSONDecoder().decode(ChangeRequest.self, from: JSONSerialization.data(withJSONObject: value))
        }
        func target(_ id: Int) -> MRAutomationScope.Target {
            .mergeRequest(host: host, username: hub.login, projectID: id, iid: 13)
        }
        let work = try review(1, "work/project")
        let outside = try review(2, "outside/project")
        let newWork = try review(3, "work/new")
        let newOutside = try review(4, "outside/new")
        let workOnly = BoardRepositoryFilter(owners: ["work"])
        var ledger = ReviewAssignmentLedger()
        ledger.observe([work], host: host, username: hub.login, at: .now, listedForReviewerID: hub.userID, boardFilter: workOnly)
        ledger = try JSONDecoder().decode(ReviewAssignmentLedger.self, from: JSONEncoder().encode(ledger))
        ledger.observe([work, outside, newWork], host: host, username: hub.login, at: .now, listedForReviewerID: hub.userID)
        #expect(ledger.initialReview(for: target(1)) == nil)
        #expect(ledger.initialReview(for: target(2)) == nil)
        #expect(ledger.initialReview(for: target(3)) != nil)
        ledger.observe([work, outside, newWork, newOutside], host: host, username: hub.login, at: .now, listedForReviewerID: hub.userID)
        let signal = try #require(ledger.initialReview(for: target(4)))
        ledger.observe([work], host: host, username: hub.login, at: .now, listedForReviewerID: hub.userID, boardFilter: workOnly)
        #expect(ledger.request(for: target(3)) == nil)
        #expect(ledger.initialReview(for: target(4)) == signal)
        #expect(ledger.request(for: target(2))?.webURL == outside.webURL)
    }

    @Test func restoringAGroupAfterRestartDoesNotReportTheSameFailedPipelineAgain() async throws {
        defer { cleanup() }
        let defaults = try #require(UserDefaults(suiteName: suite))
        let connections = try await setup(defaults: defaults)
        let service = connections.gitLab.glab
        let account = try #require(service.boardAccount)
        var value = mergeRequest(1, "work/project")
        value["head_pipeline"] = ["id": 310, "project_id": 1, "status": "failed", "sha": hub.head]
        let failed = try JSONDecoder().decode(ChangeRequest.self, from: JSONSerialization.data(withJSONObject: value))
        lab.handler = { request in
            guard request.endpoint.hasPrefix("/projects/1/pipelines/310/jobs?") else { return try self.lab.unexpected(request) }
            return try InMemoryGitLab.json([["id": 42, "status": "failed", "allow_failure": false]])
        }
        var events: [MergeWorkflowEvent] = []
        func poll(_ selection: BoardSources, authored: [ChangeRequest]) async throws {
            try #require(connections.applyBoardSources([account: selection]))
            let monitor = MergeWorkflowMonitor(defaults: defaults)
            await monitor.poll(glab: service, host: host, user: .init(id: account.userID, username: account.username),
                               authored: authored, enabled: [.pipelineFailure], reviewSLA: 7_200) { events += $0; return true }
        }
        try await poll(.all, authored: [failed])
        #expect(events.map(\.pipelineID) == [310])
        let personal = BoardSources.selected(personal: true, groups: [])
        try await poll(personal, authored: [])
        try await poll(personal, authored: [failed]) // A stale row left over from a previous refresh.
        #expect(lab.requests.count == 1)
        try await poll(.selected(personal: false, groups: ["work"]), authored: [failed])
        #expect(lab.requests.count == 2)
        #expect(events.map(\.pipelineID) == [310])
    }

    @Test func verifiedLoginAndSavedSelectionAreBothRequiredForNewAutomation() async throws {
        defer { cleanup() }
        let connections = try await setup()
        let service = connections.gitLab.glab
        let account = try #require(service.boardAccount)
        let target = MRAutomationScope.Target.mergeRequest(host: host, username: account.username, projectID: 1, iid: 13)
        let url = URL(string: "https://\(host)/work/project/-/merge_requests/13")!
        let excluded = URL(string: "https://\(host)/outside/hidden/-/merge_requests/13")!
        #expect(!connections.settings.permitsBoardAutomation(url, target: target))
        #expect(connections.applyBoardSources([account: .selected(personal: false, groups: ["work"])]))
        #expect(connections.settings.permitsBoardAutomation(url, target: target))
        #expect(!connections.settings.permitsBoardAutomation(excluded, target: target))
        lab.handler = { request in
            switch request.command {
            case "config get host": return InMemoryGitLab.output(self.host)
            case "auth status": return InMemoryGitLab.output(error: "Logged in to \(self.host) as \(self.hub.login)")
            case "api /user --hostname \(self.host)": return try InMemoryGitLab.json(["id": 42, "username": self.hub.login])
            default: return try self.lab.unexpected(request)
            }
        }
        #expect(await connections.gitLab.recheckIntegration() == nil)
        #expect(service.boardAccount?.userID == 42 && service.boardFilter.isEmpty)
        #expect(!connections.settings.permitsBoardAutomation(url, target: target))
        #expect(connections.settings.boardSources(for: account).groups == ["work"])
    }
}
