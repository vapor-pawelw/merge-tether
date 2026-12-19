import Foundation
import Testing
@testable import MergeTether

@MainActor
final class PipelineFailureFixture {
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
            launches.append(job)
            #expect(job.pipelineReservation.map { detector.ownsReservation(for: $0) } == true)
            return .init(result: workerResult, output: "")
        })
        jobs.onFinished = { [detector] job in
            if let key = job.pipelineReservation { try? detector.finishHandoff(for: key) }
        }
        return jobs
    }()
    var workerResult = AssistantJobResult(status: .blocked, summary: "Diagnosed", blocker: "Fixture")
    var failedJob = (id: 201, reason: "script_failure")
    private(set) var launches: [AssistantAutomationRunner.Handoff] = []
    var starts: Int { launches.count }
    var legacyDirectory: URL { root.appending(path: "legacy") }
    var date = Date()
    var waits: [Duration] = []
    var writes: [String] { gitlab.requests.filter { $0.method != "GET" }.map(\.endpoint) }

    init(automatic: Bool = true, pipelineID: Int = 100, ref: String = "refs/merge-requests/11/head") throws {
        let name = suite
        defaults = try #require(UserDefaults(suiteName: name))
        detector = .init(directory: root.appending(path: "claims"), legacyDirectory: root.appending(path: "legacy"))
        key = .init(host: host, projectID: 7, mergeRequestIID: 11, pipelineID: pipelineID)
        service = gitlab.service(host: host, username: user.username)
        let source = String(repeating: "a", count: 40)
        let pipeline = """
        {"id":\(pipelineID),"project_id":7,"status":"failed","sha":"\(source)","ref":"\(ref)"}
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
            case "/projects/7/pipelines/\(pipelineID)": return InMemoryGitLab.output(pipeline)
            case "/projects/7/repository/branches/feature": return try InMemoryGitLab.json(["commit": ["id": source]])
            case let path where path.hasPrefix("/projects/7/pipelines/\(pipelineID)/jobs?"):
                return try InMemoryGitLab.json([["id": failedJob.id, "status": "failed", "allow_failure": false,
                    "failure_reason": failedJob.reason]])
            case "/projects/7": return InMemoryGitLab.output(#"{"default_branch":"main"}"#)
            case let path where path.contains("/diffs?") || path.contains("/blocks?")
                || path.contains("/merge_requests?") || path.contains("/discussions?"):
                return InMemoryGitLab.output("[]")
            default: return try gitlab.unexpected(call)
            }
        }
    }

    func enableInfrastructureRetry(ambiguousResponse: Bool = false) throws {
        failedJob = (200, "runner_system_failure")
        settings.automation.workflowRules[.pipelineFailure].retryInfrastructureFailure = true
        try #require(settings.save())
        let base = try #require(gitlab.handler)
        gitlab.handler = { call in
            switch call.endpoint {
            case "/projects/7/jobs/200":
                return try InMemoryGitLab.json(["id": 200, "status": "failed", "allow_failure": false,
                    "failure_reason": "runner_system_failure", "pipeline": ["id": 100]])
            case "/projects/7/jobs/200/retry":
                #expect(call.method == "POST")
                if ambiguousResponse { return InMemoryGitLab.output(error: "network response lost", code: 1) }
                return try InMemoryGitLab.json(["id": 201, "status": "pending"])
            default: return try await base(call)
            }
        }
    }

    func failReads(_ count: Int, at endpoint: String) throws {
        let base = try #require(gitlab.handler)
        var remaining = count
        gitlab.handler = { [unowned self] call in
            if call.method == "GET", call.endpoint == endpoint, remaining > 0 {
                remaining -= 1
                #expect(detector.status(for: key) == .unverified)
                return InMemoryGitLab.output(error: "HTTP 503 Service Unavailable", code: 1)
            }
            return try await base(call)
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
