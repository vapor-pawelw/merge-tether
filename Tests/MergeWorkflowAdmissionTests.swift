import Foundation
import Testing
@testable import MergeTether

@MainActor
struct MergeWorkflowAdmissionTests {
    private let user = GitLabAuthenticatedUser(id: 1, username: "me")
    private let head = String(repeating: "a", count: 40)

    private func request(host: String, review: Bool) throws -> GitLabMergeRequest {
        try JSONDecoder().decode(GitLabMergeRequest.self, from: Data("""
            {"project_id":7,"iid":11,"author":{"id":\(review ? 2 : 1),"username":"\(review ? "author" : "me")","name":"Fixture"},
            "title":"Fixture","web_url":"https://\(host)/team/repo/-/merge_requests/11","state":"opened","draft":false,
            "sha":"\(head)","source_project_id":7,"source_branch":"feature","target_project_id":7,
            "target_branch":"main","has_conflicts":false,"labels":[]}
            """.utf8))
    }

    private func drain(_ automation: MergeWorkflowAutomation, coordinator: AssistantJobCoordinator) async throws {
        automation.startNext()
        let deadline = ContinuousClock.now + .seconds(5)
        while automation.hasActiveWork, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(!automation.hasActiveWork)
        await coordinator.waitForTermination()
    }

    enum Interruption: CaseIterable { case queued, pause, unrelatedRule, obsolete }

    @Test(arguments: [MergeWorkflowTrigger.reviewUpdate, .stackDependencyMerged, .newDiscussion], Interruption.allCases)
    func interruptedAdmissionsAreRecheckedOnceAfterRestart(_ trigger: MergeWorkflowTrigger, interruption: Interruption) async throws {
        let suite = "WorkflowAdmission.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = "gitlab-\(UUID().uuidString.lowercased()).example.test"
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        let glab = gitlab.service(host: host, username: user.username)
        let settings = SettingsManager(defaults: defaults)
        settings.automation.applyPreset(.full, for: .codex)
        settings.automation.workflowRules = .init()
        settings.automation.workflowRules[trigger].mode = .assistant
        settings.glabPath = glab.glabPath
        let original = try request(host: host, review: trigger == .reviewUpdate)
        var current = String(decoding: try JSONEncoder().encode(original), as: UTF8.self)
        let thread = #"[{"id":"thread","notes":[{"id":42,"author":{"id":2},"system":false,"body":"Please check","resolvable":true,"resolved":false}]}]"#
        var interrupted = false
        gitlab.handler = { call in
            #expect(call.method == "GET")
            if call.arguments == ["config", "get", "host"] { return InMemoryGitLab.output(host) }
            if call.arguments == ["auth", "status"] { return InMemoryGitLab.output(error: "Logged in to \(host) as me") }
            if call.arguments.contains("/todos?per_page=100&state=pending") { return InMemoryGitLab.output("[]") }
            switch call.endpoint {
            case "/user": return InMemoryGitLab.output(#"{"id":1,"username":"me"}"#)
            case "/projects/7/merge_requests/11":
                if !interrupted {
                    interrupted = true
                    if interruption == .pause { try #require(settings.setAutomationGloballyEnabled(false)) }
                    if interruption == .unrelatedRule {
                        settings.automation.workflowRules[.reviewWaiting].waitHours += 1
                        try #require(settings.save())
                    }
                }
                return InMemoryGitLab.output(current)
            case "/projects/7": return InMemoryGitLab.output(#"{"default_branch":"main"}"#)
            case "/projects/7/merge_requests/11/approvals":
                return InMemoryGitLab.output(#"{"approved":false,"approved_by":[]}"#)
            case let path where path.contains("/discussions?"):
                return InMemoryGitLab.output(trigger == .newDiscussion && interruption != .obsolete ? thread : "[]")
            case let path where path.contains("/draft_notes") || path.contains("/blocks?") || path.contains("/diffs?")
                || path.contains("/merge_requests?"):
                return InMemoryGitLab.output("[]")
            default: return try gitlab.unexpected(call)
            }
        }
        var starts = 0
        let coordinator = AssistantJobCoordinator(healthStore: AssistantCLIHealthStore(defaults: defaults), execute: { _, _ in
            starts += 1
            return .init(result: .init(status: .succeeded, summary: "Done"), output: "")
        })
        let first = MergeWorkflowAutomation(settings: settings, glab: glab, jobCoordinator: coordinator)
        first.receive(.init(kind: trigger, mergeRequest: original, identity: "event", context: "Fixture",
                            noteIDs: trigger == .newDiscussion ? [42] : []), host: host, user: user)
        if interruption == .pause || interruption == .unrelatedRule {
            try await drain(first, coordinator: coordinator)
            try #require(interrupted && starts == 0)
        }
        if interruption == .pause { try #require(settings.setAutomationGloballyEnabled(true)) }
        if interruption == .obsolete {
            if trigger == .reviewUpdate { current = current.replacingOccurrences(of: head, with: String(repeating: "b", count: 40)) }
            if trigger == .stackDependencyMerged { current = current.replacingOccurrences(of: "main", with: "release") }
        }
        let restored = SettingsManager(defaults: defaults)
        restored.glabPath = glab.glabPath
        let resumed = MergeWorkflowAutomation(settings: restored, glab: glab, jobCoordinator: coordinator)
        try #require(resumed.entries.map(\.state) == [.queued])
        try await drain(resumed, coordinator: coordinator)
        try await drain(resumed, coordinator: coordinator)

        #expect(starts == (interruption == .obsolete ? 0 : 1))
        #expect(resumed.entries.map(\.state) == (interruption == .obsolete ? [.skipped] : [.completed]))
        #expect(restored.assistantHandoffs.count == starts)
    }

    @Test(arguments: [MergeWorkflowTrigger.pipelineFailure, .newDiscussion, .stackDependencyMerged], [false, true])
    func restartUsesTheLastSavedCheckpointBeforeDispatch(_ trigger: MergeWorkflowTrigger, dispatched: Bool) throws {
        let suite = "WorkflowCheckpoint.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        settings.automation.applyPreset(.full, for: .codex)
        let host = "gitlab.example.test"
        let event = MergeWorkflowEvent(kind: trigger, mergeRequest: try request(host: host, review: false),
            identity: "event", context: "Fixture", pipelineID: trigger == .pipelineFailure ? 42 : nil)
        let entry = MergeWorkflowActivityEntry(id: event.identity, event: event, createdAt: .now, host: host, user: user, state: .queued)
        let queue = MergeWorkflowQueue(settings: settings)
        queue.insert(entry)
        try #require(queue.mutate(entry) { $0.beginReading(reviewID: nil) })
        if dispatched { try queue.beginDispatch(entry) }

        let restored = SettingsManager(defaults: defaults)
        MergeWorkflowQueue(settings: restored).restoreInterrupted()
        let journal = SettingsManager(defaults: defaults)
        #expect(journal.workflowActivity.map(\.state) == (dispatched ? [.skipped] : [.queued]))
        #expect(journal.assistantHandoffs.isEmpty)
    }
}
