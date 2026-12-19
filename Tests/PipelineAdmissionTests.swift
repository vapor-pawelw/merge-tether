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

extension PipelineAdmissionTests {
    @Test(arguments: [false, true])
    func aFailedReadRetainsManualConsentButOnlyInTheSameSession(restart: Bool) async throws {
        let f = try Fixture(automatic: false)
        defer { f.close() }
        let automation = f.make()
        try await f.observe(automation)
        let id = try #require(automation.pendingPipelineHandoffs.first?.id)
        let base = try #require(f.gitlab.handler)
        var remaining = ReadOnlyAssessmentRetry.maximumAttempts
        f.gitlab.handler = { call in
            if call.endpoint == "/projects/7/merge_requests/11", remaining > 0 {
                remaining -= 1
                return InMemoryGitLab.output(error: "HTTP 503 Service Unavailable", code: 1)
            }
            return try await base(call)
        }
        automation.confirmPipelineHandoff(id)
        try await f.drain(automation)
        try #require(remaining == 0 && f.starts == 0)
        try #require(automation.hasReadOnlyFailure(for: f.request))
        #expect(!f.detector.hasActiveReservation(for: f.key))

        f.date = f.date.addingTimeInterval(ReadOnlyAssessmentRetry.cooldown + 1)
        let resumed = restart ? f.make(restart: true) : automation
        try await f.observe(resumed)
        resumed.retryReadOnlyFailures()
        try await f.drain(resumed)
        if restart {
            #expect(f.starts == 0)
            try #require(resumed.pendingPipelineHandoffs.map(\.id) == [id])
            resumed.confirmPipelineHandoff(id)
            try await f.drain(resumed)
        }
        #expect(resumed.pendingPipelineHandoffs.isEmpty)
        #expect(f.starts == 1)
        #expect(f.writes.isEmpty)
    }

    enum PendingChange: CaseIterable { case unchanged, newHead, retarget, claimed }

    @Test(arguments: PendingChange.allCases)
    func confirmedWorkWaitingForAnAgentNeedsFreshConsentForTheSameFailure(_ change: PendingChange) async throws {
        let f = try Fixture(automatic: false)
        defer { f.close() }
        let automation = f.make()
        automation.canStartAssistant = { false }
        try await f.observe(automation)
        let id = try #require(automation.pendingPipelineHandoffs.first?.id)
        automation.confirmPipelineHandoff(id)
        try #require(automation.entries.first?.state == .queued)
        try #require(f.starts == 0)

        var detail = String(decoding: try JSONEncoder().encode(f.request), as: UTF8.self)
        switch change {
        case .unchanged: break
        case .newHead:
            detail = detail.replacingOccurrences(of: try #require(f.request.sha), with: String(repeating: "b", count: 40))
        case .retarget:
            detail = detail.replacingOccurrences(of: "main", with: "release")
        case .claimed:
            let reservation = try #require(try f.detector.registerRun(for: f.key))
            try f.detector.finishHandoff(for: reservation)
        }
        let current = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(detail.utf8))
        let resumed = f.make(restart: true)
        resumed.observe([current], host: f.host, user: f.user)
        try await f.drain(resumed)
        #expect(resumed.pendingPipelineHandoffs.map(\.id) == (change == .unchanged ? [id] : []))
        #expect(f.starts == 0)
        #expect(f.writes.isEmpty)
    }
}

extension PipelineAdmissionTests {
    enum Evidence: CaseIterable { case manualProof, replacementProof, replacementJobs }

    @Test(arguments: Evidence.allCases)
    func transientReadBeforeReservationResumesOneDiagnosis(_ evidence: Evidence) async throws {
        let f = try Fixture(automatic: evidence != .manualProof)
        defer { f.close() }
        if evidence != .manualProof {
            let first = try #require(try f.detector.registerRun(for: f.key))
            let failed = try #require(ExistingPipelineWorkDetector.FailedJobs(request: f.request, user: f.user, jobIDs: [200]))
            try f.detector.recordInfrastructureRetry(failed, for: first)
            try f.detector.finishHandoff(for: first)
        }
        let base = try #require(f.gitlab.handler)
        var jobsReads = 0
        var interrupted = false
        f.gitlab.handler = { call in
            let jobs = call.endpoint.hasPrefix("/projects/7/pipelines/100/jobs?")
            if jobs { jobsReads += 1 }
            let target = evidence == .replacementJobs ? jobs && jobsReads == 2 : call.endpoint == "/projects/7/pipelines/100"
            if target, !interrupted, !f.detector.hasActiveReservation(for: f.key) {
                interrupted = true
                return InMemoryGitLab.output(error: "HTTP 503 Service Unavailable", code: 1)
            }
            return try await base(call)
        }
        let automation = f.make()
        try await f.observe(automation)
        if evidence == .manualProof {
            let id = try #require(automation.pendingPipelineHandoffs.first?.id)
            automation.confirmPipelineHandoff(id)
            try await f.drain(automation)
        }
        #expect(interrupted)
        #expect(f.waits == [.seconds(2)])
        #expect(f.starts == 1)
        try await f.observe(f.make(restart: true))
        #expect(f.starts == 1)
        #expect(f.writes.isEmpty)
        #expect(!f.detector.hasActiveReservation(for: f.key))
    }
}

extension PipelineAdmissionTests {
    enum Failure: CaseIterable { case transient, exhausted, lostOwnership }

    @Test(arguments: ["/projects/7/merge_requests/11", "/projects/7/pipelines/100"], Failure.allCases)
    func finalChecksMayOnlyRepeatUnderTheOriginalReservation(endpoint: String, failure: Failure) async throws {
        let f = try Fixture()
        defer { f.close() }
        let base = try #require(f.gitlab.handler)
        let active = try f.detector.externalRegistrationURL(for: f.key)
        var owners: [UUID] = []
        f.gitlab.handler = { call in
            if call.endpoint == endpoint, f.detector.hasActiveReservation(for: f.key) {
                let owner = try #require(f.detector.activeReservationOwner(for: f.key))
                owners.append(owner.owner.reservationID)
                if failure == .lostOwnership {
                    try FileManager.default.moveItem(at: active, to: f.root.appending(path: "previous"))
                    try FileManager.default.createDirectory(at: active, withIntermediateDirectories: false)
                }
                if owners.count == 1 || failure == .exhausted {
                    return InMemoryGitLab.output(error: "HTTP 503 Service Unavailable", code: 1)
                }
            }
            return try await base(call)
        }
        let automation = f.make()
        try await f.observe(automation)
        #expect(Set(owners).count == 1)
        switch failure {
        case .transient:
            #expect(owners.count >= 2)
            #expect(f.waits == [.seconds(2)])
            #expect(f.starts == 1)
        case .exhausted:
            #expect(owners.count == ReadOnlyAssessmentRetry.maximumAttempts)
            #expect(f.waits == [.seconds(2), .seconds(8)])
            #expect(f.starts == 0)
        case .lostOwnership:
            #expect(owners.count == 1)
            #expect(f.waits.isEmpty)
            #expect(f.starts == 0)
        }
        #expect(!automation.hasReadOnlyFailure(for: f.request))
        f.date = f.date.addingTimeInterval(ReadOnlyAssessmentRetry.cooldown + 1)
        try await f.observe(f.make(restart: true))
        #expect(f.starts == (failure == .transient ? 1 : 0))
        #expect(f.detector.hasActiveReservation(for: f.key) == (failure == .lostOwnership))
        #expect(f.writes.isEmpty)
    }

    @Test(arguments: [false, true])
    func repeatedJobDetailsNeverRepeatAnInfrastructureWrite(ambiguousResponse: Bool) async throws {
        let f = try Fixture()
        defer { f.close() }
        f.jobID = 200
        f.settings.automation.workflowRules[.pipelineFailure].retryInfrastructureFailure = true
        try #require(f.settings.save())
        let base = try #require(f.gitlab.handler)
        var reads = 0
        f.gitlab.handler = { call in
            switch call.endpoint {
            case "/projects/7/jobs/200":
                reads += 1
                if reads == 1 { return InMemoryGitLab.output(error: "HTTP 503 Service Unavailable", code: 1) }
                return try InMemoryGitLab.json(["id": 200, "status": "failed", "allow_failure": false,
                    "failure_reason": "runner_system_failure", "pipeline": ["id": 100]])
            case "/projects/7/jobs/200/retry":
                #expect(call.method == "POST")
                if ambiguousResponse { return InMemoryGitLab.output(error: "network response lost", code: 1) }
                return try InMemoryGitLab.json(["id": 201, "status": "pending"])
            default: return try await base(call)
            }
        }
        let automation = f.make()
        try await f.observe(automation)
        #expect(reads == 2)
        #expect(automation.entries.first?.state == (ambiguousResponse ? .failed : .completed))
        #expect(!automation.hasReadOnlyFailure(for: f.request))
        f.date = f.date.addingTimeInterval(ReadOnlyAssessmentRetry.cooldown + 1)
        try await f.observe(f.make(restart: true))
        #expect(f.writes == ["/projects/7/jobs/200/retry"])
        #expect(f.starts == 0)
        #expect(!f.detector.hasActiveReservation(for: f.key))
    }
}
