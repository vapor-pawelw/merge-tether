import Foundation
import Testing
@testable import MergeTether

@MainActor
struct PipelineAdmissionTests {
    @MainActor private final class Fixture {
        let suite = "PipelineAdmission.\(UUID())"
        let defaults: UserDefaults
        let host = "gitlab-\(UUID().uuidString.lowercased()).example.test"
        let user = GitLabAuthenticatedUser(id: 1, username: "me")
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let detector: ExistingPipelineWorkDetector
        let key: ExistingPipelineWorkDetector.Key
        let settings: SettingsManager
        let gitlab = InMemoryGitLab()
        let service: GlabService
        let request: GitLabMergeRequest
        private lazy var coordinator: AssistantJobCoordinator = {
            let jobs = AssistantJobCoordinator(healthStore: AssistantCLIHealthStore(defaults: defaults), execute: { [unowned self] job, _ in
                starts += 1
                #expect(job.pipelineReservation.map { detector.ownsReservation(for: $0) } == true)
                return .init(result: .init(status: .blocked, summary: "Diagnosed", blocker: "Fixture"), output: "")
            })
            jobs.onFinished = { [detector] job in
                if let key = job.pipelineReservation { try? detector.finishHandoff(for: key) }
            }
            return jobs
        }()
        var jobID = 201
        var starts = 0
        var date = Date()
        var waits: [Duration] = []
        var writes: [String] { gitlab.requests.filter { $0.method != "GET" }.map(\.endpoint) }

        init(automatic: Bool = true) throws {
            let name = suite
            defaults = try #require(UserDefaults(suiteName: name))
            detector = .init(directory: root)
            key = .init(host: host, projectID: 7, mergeRequestIID: 11, pipelineID: 100)
            service = gitlab.service(host: host, username: user.username)
            let source = String(repeating: "a", count: 40)
            let pipeline = """
            {"id":100,"project_id":7,"status":"failed","sha":"\(source)","ref":"refs/merge-requests/11/head"}
            """
            let detail = """
            {"project_id":7,"iid":11,"author":{"id":1,"username":"me","name":"Me"},"title":"Fixture",
             "web_url":"https://\(host)/team/repo/-/merge_requests/11","state":"opened","draft":false,
             "sha":"\(source)","source_project_id":7,"source_branch":"feature","target_project_id":7,
             "target_branch":"main","has_conflicts":false,"labels":[],"head_pipeline":\(pipeline)}
            """
            request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(detail.utf8))
            settings = SettingsManager(defaults: defaults)
            settings.automation.applyPreset(.full, for: .codex)
            settings.automation.workflowRules = .init()
            settings.automation.workflowRules[.pipelineFailure].mode = .assistant
            settings.automation.workflowRules[.pipelineFailure].projects = "team/repo"
            settings.automation.autoClaimPipelineFailures = automatic
            settings.glabPath = service.glabPath
            try #require(settings.save())
            gitlab.handler = { [unowned self] call in
                if call.arguments == ["config", "get", "host"] { return InMemoryGitLab.output(host) }
                if call.arguments == ["auth", "status"] { return InMemoryGitLab.output(error: "Logged in to \(host) as me") }
                switch call.endpoint {
                case "/user": return InMemoryGitLab.output(#"{"id":1,"username":"me"}"#)
                case "/projects/7/merge_requests/11": return InMemoryGitLab.output(detail)
                case "/projects/7/pipelines/100": return InMemoryGitLab.output(pipeline)
                case "/projects/7/repository/branches/feature": return try InMemoryGitLab.json(["commit": ["id": source]])
                case let path where path.hasPrefix("/projects/7/pipelines/100/jobs?"):
                    return try InMemoryGitLab.json([["id": jobID, "status": "failed", "allow_failure": false,
                        "failure_reason": jobID == 200 ? "runner_system_failure" : "script_failure"]])
                case "/projects/7": return InMemoryGitLab.output(#"{"default_branch":"main"}"#)
                case let path where path.contains("/diffs?") || path.contains("/blocks?")
                    || path.contains("/merge_requests?") || path.contains("/discussions?"):
                    return InMemoryGitLab.output("[]")
                default: return try gitlab.unexpected(call)
                }
            }
        }

        func close() {
            gitlab.close()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        func make(restart: Bool = false) -> MergeWorkflowAutomation {
            let state = restart ? SettingsManager(defaults: defaults) : settings
            return MergeWorkflowAutomation(settings: state, glab: service, detector: detector, jobCoordinator: coordinator,
                retryWait: { [unowned self] in waits.append($0) }, now: { [unowned self] in date })
        }

        func observe(_ automation: MergeWorkflowAutomation) async throws {
            automation.observe([request], host: host, user: user)
            try await drain(automation)
        }

        func drain(_ automation: MergeWorkflowAutomation) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while automation.isPolling || automation.hasActiveWork, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(!automation.isPolling)
            try #require(!automation.hasActiveWork)
            await coordinator.waitForTermination()
        }
    }

    @Test(arguments: ["held", "released", "receipt"])
    func historyPrunesFinishedReceiptsButPreservesTemporaryOwnershipWaits(_ scenario: String) async throws {
        let f = try Fixture()
        defer { f.close() }
        let lock = try f.detector.externalRegistrationURL(for: f.key)
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: true)
        let original = f.make()
        try await f.observe(original)
        try #require(original.entries.first?.state == .alreadyRegistered)
        if scenario != "held" { try FileManager.default.removeItem(at: lock) }
        if scenario == "receipt" {
            let reservation = try #require(try f.detector.registerRun(for: f.key))
            try f.detector.finishHandoff(for: reservation)
        }
        f.settings.automation.workflowRules[.reviewWaiting].mode = .notify
        for index in 0..<120 {
            original.receive(.init(kind: .reviewWaiting, mergeRequest: f.request, identity: "history-\(index)",
                                   context: "History"), host: f.host, user: f.user)
        }
        if scenario == "held" {
            try #require(f.detector.hasActiveReservation(for: f.key))
            try FileManager.default.removeItem(at: lock)
        }
        f.settings.automation.workflowRules[.reviewWaiting].mode = .off
        try #require(f.settings.save())
        let restored = f.make(restart: true)
        try #require(restored.entries.count == 120)
        #expect(restored.entries.contains { $0.event.kind == .pipelineFailure } == (scenario != "receipt"))
        try await f.observe(restored)
        try await f.observe(restored)
        #expect(f.starts == (scenario == "receipt" ? 0 : 1))
        #expect(f.writes.isEmpty)
    }
}
