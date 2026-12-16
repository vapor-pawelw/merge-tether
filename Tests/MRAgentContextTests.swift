import Foundation
import MergeTetherRemote
import Testing
@testable import MergeTether

@MainActor
struct MRAgentContextTests {
    private let host = "mr-context.example.test"
    private let username = "operator"
    private var target: MRAutomationScope.Target {
        .mergeRequest(host: host, username: username, projectID: 7, iid: 12)
    }

    private func request(state: String = "opened", sha: Character = "a") throws -> GitLabMergeRequest {
        let body: [String: Any] = [
            "project_id": 7, "iid": 12, "title": "Synthetic request",
            "author": ["id": 2, "username": "author", "name": "Fixture Author"],
            "state": state, "web_url": "https://\(host)/team/repo/-/merge_requests/12",
            "sha": String(repeating: sha, count: 40), "source_project_id": 7, "target_project_id": 7,
            "source_branch": "feature", "target_branch": "main", "labels": [], "draft": false
        ]
        return try JSONDecoder().decode(GitLabMergeRequest.self, from: JSONSerialization.data(withJSONObject: body))
    }

    @Test func contextSurvivesRestartAndRenameButNeverFollowsAnAccountOrProjectSwitch() throws {
        let name = "MRAgentContextTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = SettingsManager(defaults: defaults)
        let account = GitLabAccountIdentity(host: host, username: username, userID: 3)
        #expect(!settings.saveAgentContext("unverified", for: target))
        try #require(settings.bindAuthenticatedAccount(account))
        let empty = try #require(settings.agentContextEditorRevision(for: target))
        let note = "Follow-up in !83.\nSprawdź płatności."
        try #require(settings.saveAgentContext("  \(note)\n", for: target))
        let revision = try #require(settings.agentContextRevision(for: target))
        #expect(settings.saveAgentContext(String(repeating: "ę", count: 8_193), for: target) == false)
        #expect(settings.agentContextRevision(for: target) == revision)
        let restored = SettingsManager(defaults: defaults)
        #expect(restored.agentContextText(for: target) == nil)
        try #require(restored.bindAuthenticatedAccount(account))
        #expect(restored.agentContextText(for: target) == note)
        #expect(restored.agentContextRevision(for: target) == revision)
        #expect(restored.agentContextText(for: .mergeRequest(host: host, username: username, projectID: 8, iid: 12)) == nil)
        #expect(restored.agentContextText(for: .mergeRequest(host: host, username: username, projectID: 7, iid: 13)) == nil)
        try #require(restored.bindAuthenticatedAccount(.init(host: host, username: username, userID: 4)))
        #expect(restored.agentContextText(for: target) == nil)
        #expect(restored.agentContextEditorRevision(for: target) != empty)
        restored.clearAuthenticatedAccount()
        try #require(restored.bindAuthenticatedAccount(account, provider: .gitHub))
        #expect(restored.agentContextText(for: target) == nil)
        try #require(restored.saveAgentContext("GitHub only", for: target))
        restored.clearAuthenticatedAccount(provider: .gitHub)
        try #require(restored.bindAuthenticatedAccount(.init(host: host, username: "renamed", userID: 3)))
        let renamed = MRAutomationScope.Target.mergeRequest(host: host, username: "renamed", projectID: 7, iid: 12)
        #expect(restored.agentContextText(for: renamed) == note)
        #expect(restored.agentContextText(for: target) == nil)
        try #require(restored.saveAgentContext(" \n ", for: renamed))
        let cleared = SettingsManager(defaults: defaults)
        try #require(cleared.bindAuthenticatedAccount(account))
        #expect(cleared.agentContextText(for: target) == nil)
        #expect(cleared.agentContextRevision(for: target) == nil)
    }

    @Test(arguments: ["closed", "merged"])
    func onlyRemovalOfTheFinishedCardRetiresTheContext(_ terminal: String) throws {
        let name = "MRAgentContextTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = SettingsManager(defaults: defaults)
        let account = GitLabAccountIdentity(host: host, username: username, userID: 3)
        try #require(settings.bindAuthenticatedAccount(account))
        let other = MRAutomationScope.Target.mergeRequest(host: host, username: username, projectID: 7, iid: 14)
        try #require(settings.saveAgentContext("focus", for: target))
        try #require(settings.saveAgentContext("other", for: other))
        settings.mrLifecycleLedger.record(try request(), for: target)
        settings.mrLifecycleLedger.record(try request(sha: "b"), for: target)
        settings.ignoredMergeRequests.insert(target)
        try #require(settings.save())
        #expect(settings.agentContextText(for: target) == "focus")
        settings.ignoredMergeRequests.remove(target)
        let finished = try request(state: terminal, sha: "b")
        settings.mrLifecycleLedger.record(finished, for: target)
        try #require(settings.save())
        #expect(settings.agentContextText(for: target) == "focus")
        settings.mrLifecycleLedger.record(finished, for: target, autoRemoveFinished: true)
        try #require(settings.save())
        #expect(settings.agentContextText(for: target) == nil)
        #expect(!settings.saveAgentContext("stale", for: target))
        let restored = SettingsManager(defaults: defaults)
        try #require(restored.bindAuthenticatedAccount(account))
        #expect(restored.agentContextText(for: target) == nil)
        #expect(restored.agentContextText(for: other) == "other")
    }

    @Test func aGitHubPullRequestAcceptsLocalContextWithoutMakingAnyProviderRequest() async throws {
        let name = "MRAgentContextTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let github = InMemoryGitHub()
        defer { github.cleanup() }
        let service = try await github.connect()
        let settings = SettingsManager(defaults: defaults)
        settings.gitHubHost = github.host
        settings.gitHubEnabled = true
        settings.ghPath = service.executableURL
        let account = GitLabAccountIdentity(host: github.host, username: github.login, userID: github.userID)
        try #require(settings.bindAuthenticatedAccount(account, provider: .gitHub))
        let monitor = TodoMonitorService(settings: settings, glab: service)
        defer { monitor.stopTimer() }
        let item = MergeRequestAttentionMonitor.Item(id: .init(projectID: github.project, iid: github.iid),
            title: "PR", url: github.url)
        let calls = github.requested
        let idle = try #require(monitor.agentContext(for: item))
        #expect(await monitor.applyAgentContext("Follow-up #23", to: item, expected: idle, decision: .apply) == .saved)
        #expect(monitor.agentContextText(for: item) == "Follow-up #23")
        #expect(github.requested == calls)
        #expect(settings.assistantHandoffs.isEmpty)
    }

    @Test(arguments: ["manual", "automatic", "readOnly", "saveOnly", "userStop", "conflict"])
    func editingDuringAnAgentTaskNeverInterruptsUnconfirmedWork(_ scenario: String) async throws {
        let name = "MRAgentContextTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        let request = try request()
        gitlab.handler = { call in
            if call.arguments == ["config", "get", "host"] { return InMemoryGitLab.output(host) }
            if call.arguments == ["auth", "status"] { return InMemoryGitLab.output(error: "Logged in to \(host) as operator") }
            switch call.endpoint {
            case "/user": return try InMemoryGitLab.json(["id": 3, "username": username])
            case "/projects/7/merge_requests/12": return InMemoryGitLab.output(String(decoding: try JSONEncoder().encode(request), as: UTF8.self))
            default: return try gitlab.unexpected(call)
            }
        }
        let glab = gitlab.service(host: host, username: username)
        let settings = SettingsManager(defaults: defaults)
        settings.automation.applyPreset(.safe, for: .codex)
        settings.resolvedHost = host
        settings.glabPath = glab.glabPath
        try #require(settings.bindAuthenticatedAccount(.init(host: host, username: username, userID: 3)))
        var executions: [String] = []
        var stopDuringCleanup: (() -> Void)?
        let coordinator = AssistantJobCoordinator(healthStore: AssistantCLIHealthStore(defaults: defaults), execute: { job, settings in
            executions.append(settings.agentContextText(for: job.key.automationTarget) ?? "")
            if job.retryOf == nil {
                defer { stopDuringCleanup?() }
                try await Task.sleep(for: .seconds(15))
            }
            return .init(result: .init(status: .succeeded, summary: "Done"), output: "")
        })
        let monitor = TodoMonitorService(settings: settings, glab: glab, reviewJobCoordinator: coordinator)
        defer { monitor.stopTimer() }
        var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 7, iid: 12), title: request.title, url: request.webURL)
        item.mergeRequest = request
        let idle = try #require(monitor.agentContext(for: item))
        #expect(idle.activityID == nil)
        #expect(await monitor.applyAgentContext("initial", to: item, expected: idle, decision: .apply) == .saved)
        #expect(await monitor.applyAgentContext("stale", to: item, expected: idle, decision: .apply) == .changed)
        #expect(settings.assistantHandoffs.isEmpty)
        let beforeLaunch = try #require(monitor.agentContext(for: item))
        let manual = scenario != "automatic"
        let conflict = scenario == "conflict"
        let intent: AssistantAutomationRunner.TaskIntent = conflict ? .conflictResolution : .review()
        let original = try await AssistantAutomationRunner.launch(.codex, title: request.title,
            mergeRequestURL: request.webURL, prompt: conflict ? "Resolve the merge conflict" : "Review this request",
            workspace: "", access: .gitLabRead,
            work: .init(host: host, projectID: 7, iid: 12), username: username, settings: settings,
            isReview: !conflict, mrWorkflow: conflict ? nil : .review, manual: manual, expectedHeadSHA: request.sha,
            jobCoordinator: coordinator, taskIntent: intent, readOnlyReview: scenario == "readOnly")
        defer { if coordinator.isRunning(original.id) { coordinator.cancel(original.id) } }
        let deadline = ContinuousClock.now + .seconds(3)
        while executions.isEmpty, ContinuousClock.now < deadline { await Task.yield() }
        let running = try #require(monitor.agentContext(for: item))
        try #require(running.activityID != nil)
        #expect(await monitor.applyAgentContext("new", to: item, expected: beforeLaunch, decision: .restart) == .changed)
        #expect(await monitor.applyAgentContext("new", to: item, expected: running, decision: .apply) == .changed)
        #expect(monitor.agentContextText(for: item) == "initial")
        if scenario == "userStop" { stopDuringCleanup = { coordinator.cancel(original.id) } }
        let result = await monitor.applyAgentContext("new", to: item, expected: running,
            decision: scenario == "saveOnly" ? .saveOnly : .restart)
        #expect(monitor.agentContextText(for: item) == "new")
        if scenario == "saveOnly" {
            #expect(result == .saved)
            #expect(settings.assistantHandoffs.first?.execution?.state == .running)
            #expect(settings.assistantHandoffs.first?.execution?.cancellationOrigin == nil)
            coordinator.cancel(original.id)
        }
        await coordinator.waitForTermination()
        if scenario == "saveOnly" || scenario == "userStop" {
            if scenario == "userStop" { #expect(result == .restartFailed) }
            #expect(settings.assistantHandoffs.count == 1)
            #expect(settings.assistantHandoffs.first?.execution?.cancellationOrigin == .user)
            #expect(executions == ["initial"])
        } else {
            #expect(result == .saved)
            #expect(executions == ["initial", "new"])
            let replacement = try #require(settings.assistantHandoffs.first { $0.retryOf == original.id })
            #expect(replacement.manual == manual)
            #expect(replacement.taskIntent == intent)
            #expect(replacement.allowsPush == original.allowsPush)
            #expect((replacement.readOnlyReview == true) == (scenario == "readOnly"))
            #expect(replacement.execution?.state == .succeeded)
            #expect(settings.assistantHandoffs.first { $0.id == original.id }?.execution?.cancellationOrigin == .agentContext)
        }
        #expect(gitlab.requests.allSatisfy { $0.method == "GET" })
    }
}
