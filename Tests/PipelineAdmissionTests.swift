import Foundation
import Testing
@testable import MergeTether

@MainActor
struct PipelineAdmissionTests {
    @Test(arguments: ["held", "released", "receipt"])
    func historyPrunesFinishedReceiptsButPreservesTemporaryOwnershipWaits(_ scenario: String) async throws {
        let f = try PipelineFailureFixture()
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
        let history = (0..<120).map { index in
            MergeWorkflowEvent(kind: .reviewWaiting, mergeRequest: f.request, identity: "history-\(index)",
                               context: "History")
        }
        try #require(original.admit(history, host: f.host, user: f.user))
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
    @Test(arguments: [false, true])
    func aFailedReadRetainsManualConsentButOnlyInTheSameSession(restart: Bool) async throws {
        let f = try PipelineFailureFixture(automatic: false)
        defer { f.close() }
        let automation = f.make()
        try await f.observe(automation)
        let id = try #require(automation.pendingPipelineHandoffs.first?.id)
        try f.failReads(ReadOnlyAssessmentRetry.maximumAttempts, at: "/projects/7/merge_requests/11")
        automation.confirmPipelineHandoff(id)
        try await f.drain(automation)
        try #require(f.waits == [.seconds(2), .seconds(8)] && f.starts == 0)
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
        let f = try PipelineFailureFixture(automatic: false)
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
    enum Evidence: CaseIterable { case manualProof, replacementProof, replacementJobs }

    @Test(arguments: Evidence.allCases)
    func transientReadBeforeReservationResumesOneDiagnosis(_ evidence: Evidence) async throws {
        let f = try PipelineFailureFixture(automatic: evidence != .manualProof)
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
    enum Failure: CaseIterable { case transient, exhausted, lostOwnership }

    @Test(arguments: ["/projects/7/merge_requests/11", "/projects/7/pipelines/100"], Failure.allCases)
    func finalChecksMayOnlyRepeatUnderTheOriginalReservation(endpoint: String, failure: Failure) async throws {
        let f = try PipelineFailureFixture()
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
        let f = try PipelineFailureFixture()
        defer { f.close() }
        try f.enableInfrastructureRetry(ambiguousResponse: ambiguousResponse)
        let base = try #require(f.gitlab.handler)
        var reads = 0
        f.gitlab.handler = { call in
            if call.endpoint == "/projects/7/jobs/200" {
                reads += 1
                if reads == 1 { return InMemoryGitLab.output(error: "HTTP 503 Service Unavailable", code: 1) }
            }
            return try await base(call)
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
