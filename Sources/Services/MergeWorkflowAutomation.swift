import Foundation
import Observation

extension GlabService {
    func verifyMergeBlocker(_ diagnosis: MergeBlockerDiagnosis, in request: GitLabMergeRequest, host: String) async throws {
        try diagnosis.validate(request)
        if diagnosis.leftMergeTrain {
            let active = try await fetchActiveMergeTrainIIDs(projectID: request.projectID, host: host)
            guard !active.contains(request.iid) else { throw MergeBlockerDiagnosis.Superseded() }
        }
    }
}

enum MergeWorkflowActivityState: String, Codable {
    case preview, notified, awaitingPipelineHandoff, alreadyRegistered, queued, running, waitingForAssistant, completed, failed, skipped
}

struct PipelineClaimAssessmentLineage: Codable, Equatable, Sendable {
    let skippedActivityID: String
    let skippedCreatedAt: Date
}

struct PipelineClaimAssessmentAttempt: Codable, Sendable {
    var target: MRAutomationScope.Target
    let userID: Int
    let lineage: PipelineClaimAssessmentLineage
    let assessmentActivityID: String
    let sourceProjectID: Int
    let sourceBranch: String
    let sourceSHA: String
    let targetProjectID: Int
    let targetBranch: String
    let targetSHA: String
    let pipelineProjectID: Int
    let pipelineID: Int
    let pipelineSHA: String
    let createdAt: Date

    var evidenceContext: EvidenceContext { .init(head: sourceSHA, targetHead: targetSHA) }
    var pipelineEvidenceContext: EvidenceContext { .init(head: pipelineSHA) }

    func matchesAttempt(_ current: Self) -> Bool {
        target == current.target && userID == current.userID && lineage == current.lineage
            && pipelineID == current.pipelineID && pipelineProjectID == current.pipelineProjectID
            && pipelineEvidenceContext.binds(to: current.pipelineEvidenceContext, policy: .head)
            && sourceProjectID == current.sourceProjectID && sourceBranch == current.sourceBranch
            && targetProjectID == current.targetProjectID && targetBranch == current.targetBranch
            && evidenceContext.binds(to: current.evidenceContext, policy: .sourceAndTargetHeads)
    }
}

struct MergeWorkflowReadFailure: Codable, Sendable {
    let date: Date
    let configuration: AutomationSettings
}

enum PipelineClaimAssessmentError: LocalizedError {
    case ownershipReserved, persistenceUnavailable
    var errorDescription: String? {
        switch self {
        case .ownershipReserved: String(localized: .PipelineAutomation.pipelineRefreshOwnershipReserved)
        case .persistenceUnavailable: String(localized: .PipelineAutomation.pipelineClaimAssessmentPersistenceUnavailable)
        }
    }
}

struct MergeWorkflowActivityEntry: Codable, Identifiable {
    let id: String
    var event: MergeWorkflowEvent
    let createdAt: Date
    let host: String
    let user: GitLabAuthenticatedUser
    var state: MergeWorkflowActivityState
    var summary: String?
    var assistantJobID: UUID?
    var pipelineClaimAssessment: PipelineClaimAssessmentLineage? = nil
    var readOnlyFailure: MergeWorkflowReadFailure? = nil
    var deferredForWorker: Bool? = nil
    var deferredForCapacity: Bool? = nil
    var waitingForCodingAssistant: Bool? = nil
    var preparedReviewJobID: UUID? = nil
    var isReadOnlyFailure: Bool { readOnlyFailure != nil }
}

@MainActor
@Observable
final class MergeWorkflowAutomation {
    private var currentAdmissions: [MergeWorkflowActivityEntry] {
        let filter = glab.boardFilter
        return settings.workflowActivity.filter { isCurrent(host: $0.host, user: $0.user) && filter.includes($0.event.mergeRequest.webURL) }
    }
    private var hasQueueCapacity: Bool {
        currentAdmissions.lazy.filter { $0.state == .queued && $0.deferredForCapacity != true }.prefix(24).count < 24
    }

    /// Share the projection across rows. Admission and retry decisions still read the live journal.
    private struct DisplayHistory {
        let failures: [GitLabMergeRequestID: [MergeWorkflowActivityEntry]]
        let byRequest: [GitLabMergeRequestID: [MergeWorkflowActivityEntry]]
        let registered: [MergeWorkflowActivityEntry]
        let projected: [MergeWorkflowActivityEntry]
        let diagnostics: [Int]
    }

    @ObservationIgnored private let historyCache = ObservedPresentationCache<DisplayHistory>()
    private var displayHistory: DisplayHistory {
        historyCache.value {
            let admissions = currentAdmissions
            let jobs = WorkflowExecutionProjection.JobIndex(admissions.isEmpty ? [] : settings.assistantHandoffs)
            let projected = admissions.map(jobs.entry)
            // Keep the entire sequence for requests with failed reads. A later success
            // for the same trigger and head supersedes the failure.
            let failed = Set(admissions.lazy.filter { $0.state == .failed && $0.isReadOnlyFailure }
                .map(\.event.mergeRequest.mergeRequestID))
            let relevant = admissions.lazy.filter { failed.contains($0.event.mergeRequest.mergeRequestID) }
            return DisplayHistory(failures: Dictionary(grouping: relevant, by: \.event.mergeRequest.mergeRequestID),
                byRequest: Dictionary(grouping: projected, by: \.event.mergeRequest.mergeRequestID),
                registered: admissions.filter { $0.state == .alreadyRegistered }, projected: projected,
                diagnostics: projected.indices.filter { projected[$0].state == .alreadyRegistered })
        }
    }

    /// Row state uses admission and execution facts only. Reservation messages are read live in entries.
    var entriesByRequest: [GitLabMergeRequestID: [MergeWorkflowActivityEntry]] { displayHistory.byRequest }

    // Another installation can own the reservation, independently of observable app state.
    var needsLivePipelinePresentation: Bool {
        displayHistory.registered.contains { entry in
            guard entry.event.kind == .pipelineFailure,
                  let key = pipelineKey(entry) else { return false }
            return detector.hasActiveReservation(for: key) || AssistantAutomationRunner.isWorking(on: workKey(entry))
        }
    }

    var entries: [MergeWorkflowActivityEntry] {
        let history = displayHistory
        var entries = history.projected
        for index in history.diagnostics {
            if let key = pipelineKey(entries[index]), let diagnostic = detector.reservationSummary(for: key),
               entries[index].summary != diagnostic {
                entries[index].summary = diagnostic
            }
        }
        return entries
    }

    var pendingPipelineHandoffs: [MergeWorkflowActivityEntry] {
        currentAdmissions.filter { $0.state == .awaitingPipelineHandoff && configuredRule(for: $0.event)?.mode == .assistant }
    }

    private let settings: SettingsManager
    private let glab: GlabService
    private let detector: ExistingPipelineWorkDetector
    private let jobCoordinator: AssistantJobCoordinator?
    private let monitor: MergeWorkflowMonitor
    private let verifyReviewChange: ReviewChangeVerifier.Verify
    private var reviewChecks: [String: (target: MRAutomationScope.Target, task: Task<Void, Never>)] = [:]
    private let retryWait: ReadOnlyAssessmentRetry.Wait
    private let now: ReadOnlyAssessmentRetry.Clock
    private var work: Task<Void, Never>?
    private var runningTarget: MRAutomationScope.Target?
    var hasActiveWork: Bool { work != nil || !reviewChecks.isEmpty }

    func isRunning(for target: MRAutomationScope.Target) -> Bool {
        runningTarget == target || reviewChecks.values.contains { $0.target == target }
    }

    func cancelWork(for targets: Set<MRAutomationScope.Target>) {
        if let runningTarget, targets.contains(runningTarget) { work?.cancel() }
        for check in reviewChecks.values where targets.contains(check.target) { check.task.cancel() }
    }
    private var polling = false
    @ObservationIgnored private var pendingObservation: (
        authored: [GitLabMergeRequest], host: String, user: GitLabAuthenticatedUser, revision: UInt64
    )?
    private var confirmedPipelineHandoffs: Set<String> = []
    @ObservationIgnored var onRemoteChange: (() -> Void)?
    @ObservationIgnored var canStartAssistant: () -> Bool = { true }

    func hasReadOnlyFailure(for request: GitLabMergeRequest) -> Bool {
        guard let admissions = displayHistory.failures[request.mergeRequestID] else { return false }
        let current = admissions.filter {
            EvidenceContext.sameHead($0.event.mergeRequest.sha, request.sha)
                && ($0.event.kind != .pipelineFailure || $0.event.pipelineID == request.headPipeline?.id)
        }
        // A newer result for the same trigger supersedes its older admission failure.
        return MergeWorkflowTrigger.allCases.contains { trigger in
            guard let entry = current.first(where: { $0.event.kind == trigger }), entry.state == .failed,
                  entry.assistantJobID == nil,
                  let failure = entry.readOnlyFailure, shouldProceed(entry),
                  failure.configuration.preservingScope(from: settings.automation) == settings.automation else { return false }
            return true
        }
    }

    func retryReadOnlyFailures() {
        for index in settings.workflowActivity.indices where settings.workflowActivity[index].state == .failed && settings.workflowActivity[index].isReadOnlyFailure
            && isCurrent(host: settings.workflowActivity[index].host, user: settings.workflowActivity[index].user) {
            if let failure = settings.workflowActivity[index].readOnlyFailure {
                settings.workflowActivity[index].readOnlyFailure = .init(date: .distantPast, configuration: failure.configuration)
            }
        }
        settings.save()
        startNext()
    }

    func isAutomaticallyProcessingPipeline(_ request: GitLabMergeRequest) -> Bool {
        isAutomaticallyProcessingPipeline(request, projectedEntries: { self.entries })
    }

    /// Entries belong to the same synchronous presentation batch; pipeline reservations remain live.
    func isAutomaticallyProcessingPipeline(_ request: GitLabMergeRequest, entries: [MergeWorkflowActivityEntry]) -> Bool {
        isAutomaticallyProcessingPipeline(request, projectedEntries: { entries })
    }

    private func isAutomaticallyProcessingPipeline(_ request: GitLabMergeRequest,
                                                   projectedEntries: () -> [MergeWorkflowActivityEntry]) -> Bool {
        guard let host = glab.resolvedHost, let username = glab.currentUsername else { return false }
        // A confirmed request can precede GitLab's next MR-detail response.
        // Keep that gap neutral even if a to-do route requested the pipeline.
        if settings.pipelineRefreshAttempts.contains(where: {
            $0.createdPipelineID != nil && $0.target.host == host && $0.target.username == username
                && settings.owns(request, userID: $0.userID) && $0.target.projectID == request.projectID && $0.target.iid == request.iid
                && $0.oldPipelineID == request.headPipeline?.id && $0.evidenceContext.binds(to: .init(head: request.sha), policy: .head)
                && $0.sourceProjectID == request.sourceProjectID && $0.sourceBranch == request.sourceBranch
                && $0.targetProjectID == request.targetProjectID && $0.targetBranch == request.targetBranch
        }) { return true }
        return projectedEntries().contains { entry in
            guard entry.host == host, entry.user.username == username,
                  entry.event.kind == .pipelineFailure, entry.event.mergeRequest.projectID == request.projectID,
                  entry.event.mergeRequest.iid == request.iid, EvidenceContext.sameHead(entry.event.mergeRequest.sha, request.sha) else { return false }
            switch entry.state {
            case .queued, .running, .waitingForAssistant: return true
            case .alreadyRegistered:
                guard let key = pipelineKey(entry) else { return false }
                return detector.hasActiveReservation(for: key) || AssistantAutomationRunner.isWorking(on: workKey(entry))
            default: return false
            }
        }
    }

    init(
        settings: SettingsManager, glab: GlabService,
        detector: ExistingPipelineWorkDetector = ExistingPipelineWorkDetector(), jobCoordinator: AssistantJobCoordinator? = nil,
        retryWait: @escaping ReadOnlyAssessmentRetry.Wait = ReadOnlyAssessmentRetry.wait,
        now: @escaping ReadOnlyAssessmentRetry.Clock = { Date() },
        verifyReviewChange: @escaping ReviewChangeVerifier.Verify = ReviewChangeVerifier.verify
    ) {
        self.settings = settings
        self.monitor = MergeWorkflowMonitor(persistenceStore: settings.persistenceStore)
        self.glab = glab
        self.detector = detector
        self.jobCoordinator = jobCoordinator
        self.retryWait = retryWait
        self.now = now
        self.verifyReviewChange = verifyReviewChange
        normalizeRestoredAdmissions()
        synchronizeAssistantJobs()
    }

    private func normalizeRestoredAdmissions() {
        var changed = false
        for index in settings.workflowActivity.indices where [.queued, .running].contains(settings.workflowActivity[index].state) {
            let entry = settings.workflowActivity[index]
            if entry.state == .queued, entry.assistantJobID == nil, entry.waitingForCodingAssistant == true { continue }
            if entry.event.kind == .reviewUpdate, entry.assistantJobID == nil,
               let id = entry.preparedReviewJobID {
                guard settings.automaticActionsAllowed else { continue }
                let jobs = settings.assistantHandoffs.filter { $0.id == id }
                if jobs.count == 1, let job = jobs.first, job.key.work == workKey(entry),
                   job.key.username == entry.user.username, job.manual != true, job.workflow == .review,
                   job.workflowEventKind == .reviewUpdate, EvidenceContext.sameHead(job.expectedHeadSHA, entry.event.mergeRequest.sha),
                   job.execution != nil {
                    // The handoff may have reached disk before the workflow link.
                    settings.workflowActivity[index].assistantJobID = job.id
                    settings.workflowActivity[index].state = .waitingForAssistant
                    settings.workflowActivity[index].preparedReviewJobID = nil
                    changed = true
                    continue
                }
                if jobs.isEmpty, !AssistantAutomationRunner.PreparedWorkflowReview.hasExecutionEvidence(for: id) {
                    if entry.state != .queued {
                        settings.workflowActivity[index].state = .queued
                        changed = true
                    }
                    continue
                }
            } else if entry.state == .queued, entry.assistantJobID == nil,
                      entry.event.kind != .pipelineFailure,
                      entry.event.kind == .reviewUpdate || entry.event.blockerDiagnosis != nil
                        || entry.deferredForWorker == true || entry.deferredForCapacity == true {
                continue
            }
            settings.workflowActivity[index].state = .skipped
            settings.workflowActivity[index].deferredForWorker = nil
            settings.workflowActivity[index].deferredForCapacity = nil
            settings.workflowActivity[index].preparedReviewJobID = nil
            changed = true
        }
        if changed { settings.save() }
    }

    /// Compatibility entry point for retiring obsolete reminder jobs only.
    /// General job execution is projected directly from its durable run record.
    func synchronizeAssistantJobs() {
        retireLegacyReviewWaiting()
    }

    private func retireLegacyReviewWaiting() {
        var changed = false
        for entry in currentAdmissions where entry.event.kind == .reviewWaiting {
            guard let id = entry.assistantJobID,
                  let jobIndex = settings.assistantHandoffs.firstIndex(where: {
                      $0.id == id && $0.key.work == workKey(entry) && $0.key.username == entry.user.username
                          && ($0.workflow == .draftReply || $0.workflow == nil)
                  }) else { continue }
            if settings.assistantHandoffs[jobIndex].workflow == nil {
                settings.assistantHandoffs[jobIndex].workflow = .draftReply
                changed = true
            }
            if let state = settings.assistantHandoffs[jobIndex].execution?.state,
               state.isActive || state == .cancelled {
                if state.isActive {
                    AssistantAutomationRunner.cancel(id, settings: settings, origin: .policy)
                    if settings.assistantHandoffs[jobIndex].execution?.state.isActive == true {
                        settings.assistantHandoffs[jobIndex].execution?.state = .cancelled
                        settings.assistantHandoffs[jobIndex].execution?.finishedAt = Date()
                    }
                    changed = true
                }
                let localState: MergeWorkflowActivityState = settings.automation.workflowRules[.reviewWaiting].mode == .off ? .skipped : .preview
                if let index = settings.workflowActivity.firstIndex(where: { $0.id == entry.id && $0.assistantJobID == id }),
                   settings.workflowActivity[index].state != localState {
                    settings.workflowActivity[index].state = localState
                    changed = true
                }
            }
        }
        if changed { settings.save() }
    }

    func observe(_ authored: [GitLabMergeRequest], host: String, user: GitLabAuthenticatedUser) {
        guard isCurrent(host: host, user: user) else { return }
        synchronizeAssistantJobs()
        guard settings.automation.hasAutomaticActionConsent else {
            pendingObservation = nil
            return
        }
        let revision = glab.accountRevision
        guard !polling else {
            // Each refresh supplies a full catalog. Run one catch-up scan using the newest one.
            pendingObservation = (authored, host, user, revision)
            return
        }
        let rules = settings.automation.workflowRules
        let observationScope = settings.effectiveAutomationScope
        for entry in currentAdmissions where entry.state == .awaitingPipelineHandoff || entry.state == .alreadyRegistered {
            let original = entry.event.mergeRequest
            let current = authored.first { $0.projectID == original.projectID && $0.iid == original.iid }
            if current == nil || !EvidenceContext.sameHead(original.sha, current?.sha)
                || (current?.headPipeline.map { $0.id != entry.event.pipelineID || $0.status != .failed } == true) {
                update(entry.id, .skipped)
            }
        }
        reconsiderRegisteredPipelines()
        reconsiderSkippedPipelines(authored, user: user)
        let knownRuns = Set(settings.assistantHandoffs.lazy.filter {
            $0.key.work.host == host && $0.key.username == user.username
        }.map(\.key.work))
        let trackedReviews = knownRuns.filter {
            settings.automation.scope.resolve(.init(host: host, username: user.username, projectID: $0.projectID, iid: $0.iid)).active
        }
        polling = true
        Task {
            await monitor.poll(
                glab: glab, host: host, user: user, authored: authored,
                enabled: rules.enabled, reviewSLA: Double(max(1, rules[.reviewWaiting].waitHours)) * 3600, trackedReviews: trackedReviews,
                automationScope: observationScope, reviewHistory: settings.assistantHandoffs,
                pendingReviewChecks: currentAdmissions.compactMap { $0.event.reviewCheck == nil ? nil : $0.event },
                isCurrent: {
                    self.isCurrent(host: host, user: user) && EvidenceContext.sameAccountRevision(revision, self.glab.accountRevision)
                        && self.settings.automation.hasAutomaticActionConsent && self.settings.automation.workflowRules == rules
                        && self.settings.effectiveAutomationScope == observationScope
                }
            ) { event in
                guard self.isCurrent(host: host, user: user) else { return }
                self.receive(event, host: host, user: user)
            }
            polling = false
            if let pending = pendingObservation {
                pendingObservation = nil
                if EvidenceContext.sameAccountRevision(pending.revision, glab.accountRevision) {
                    observe(pending.authored, host: pending.host, user: pending.user)
                }
            }
            startNext()
        }
    }

    func confirmPipelineHandoff(_ id: String) {
        guard let entry = currentAdmissions.first(where: { $0.id == id }),
              entry.state == .awaitingPipelineHandoff,
              let key = pipelineKey(entry),
              isCurrent(host: entry.host, user: entry.user),
              configuredRule(for: entry.event)?.mode == .assistant
        else { return }

        guard detector.status(for: key) == .unverified || canDiagnoseAfterInfrastructureRetry(entry, key: key),
              !detector.hasActiveReservation(for: key), !hasActiveWorker(entry) else {
            update(id, .alreadyRegistered)
            return
        }
        confirmedPipelineHandoffs.insert(id)
        update(id, .queued)
        startNext()
    }

    private func reconsiderRegisteredPipelines() {
        for entry in currentAdmissions where entry.state == .alreadyRegistered || entry.state == .awaitingPipelineHandoff {
            guard let key = pipelineKey(entry),
                  configuredRule(for: entry.event)?.mode == .assistant
            else { continue }
            // A new failure may check for a stale target despite a receipt.
            // A matching local retry receipt can admit one different failed job set.
            let state: MergeWorkflowActivityState = detector.status(for: key) == .registered
                && !canDiagnoseAfterInfrastructureRetry(entry, key: key)
                ? .alreadyRegistered : pipelineDisposition(entry, key: key)
            if state != entry.state { update(entry.id, state) }
        }
    }

    /// Older gates could skip a pipeline before claiming or launching work.
    /// Reconsider that event only while every recorded effect is still absent;
    /// execution keeps the live account, source/target and atomic-claim checks.
    private func reconsiderSkippedPipelines(_ authored: [GitLabMergeRequest], user: GitLabAuthenticatedUser) {
        guard settings.automation.autoClaimPipelineFailures, settings.automation.hasAutomaticActionConsent else { return }
        for entry in currentAdmissions where entry.state == .skipped && entry.event.kind == .pipelineFailure && entry.pipelineClaimAssessment == nil {
            guard entry.user == user, entry.assistantJobID == nil,
                  (entry.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let key = pipelineKey(entry), key.projectID > 0, key.mergeRequestIID > 0, key.pipelineID > 0,
                  let current = authored.first(where: { $0.projectID == key.projectID && $0.iid == key.mergeRequestIID }),
                  current.state == .opened, settings.owns(current, userID: user.id),
                  settings.effectiveAutomationScope.permits(current, host: entry.host, username: entry.user.username),
                  let source = current.sha, GlabService.isFullGitSHA(source), EvidenceContext.sameHead(entry.event.mergeRequest.sha, source),
                  current.headPipeline?.id == key.pipelineID, current.headPipeline?.status == .failed,
                  current.webURL.isGitLabMergeRequest(host: entry.host, iid: current.iid)
            else { continue }
            let event = MergeWorkflowEvent(kind: entry.event.kind, mergeRequest: current,
                identity: entry.event.identity, context: entry.event.context,
                pipelineProjectID: entry.event.pipelineProjectID, pipelineID: entry.event.pipelineID,
                jobID: entry.event.jobID, isInfrastructureFailure: entry.event.isInfrastructureFailure,
                noteIDs: entry.event.noteIDs, failedPipelineJobIDs: entry.event.failedPipelineJobIDs)
            guard let rule = configuredRule(for: event), rule.mode == .assistant, rule.includes(current),
                  !settings.ignoredMergeRequests.contains(.init(host: entry.host, username: entry.user.username,
                                                                projectID: key.projectID, iid: key.mergeRequestIID)),
                  !AssistantAutomationRunner.isWorking(on: workKey(entry))
            else { continue }
            guard !hasRecordedPipelineEffects(entry, key: key), hasQueueCapacity else { continue }
            if detector.status(for: key) == .unverified || canDiagnoseAfterInfrastructureRetry(entry, key: key) {
                if let index = settings.workflowActivity.firstIndex(where: { $0.id == entry.id }) { settings.workflowActivity[index].event = event }
                update(entry.id, .queued)
            } else if !detector.hasActiveReservation(for: key), detector.hasEmptyPipelineReceipt(for: key),
                      !settings.workflowActivity.contains(where: { $0.pipelineClaimAssessment?.skippedActivityID == entry.id }) {
                let id = entry.id + "|claim-assessment|" + UUID().uuidString.lowercased()
                let event = MergeWorkflowEvent(kind: .pipelineFailure, mergeRequest: current, identity: id,
                    context: String(localized: .PipelineAutomation.pipelineClaimAssessmentContext),
                    pipelineProjectID: current.headPipeline?.projectID, pipelineID: key.pipelineID)
                var assessment = MergeWorkflowActivityEntry(id: id, event: event, createdAt: Date(), host: entry.host,
                                                           user: entry.user, state: .queued)
                assessment.pipelineClaimAssessment = .init(skippedActivityID: entry.id, skippedCreatedAt: entry.createdAt)
                settings.workflowActivity.insert(assessment, at: 0)
                pruneHistory()
                settings.save()
            }
        }
    }

    private func hasRecordedPipelineEffects(_ entry: MergeWorkflowActivityEntry, key: ExistingPipelineWorkDetector.Key) -> Bool {
        let recordedWorker = settings.assistantHandoffs.contains { job in
                job.key.work == workKey(entry) && job.key.username == entry.user.username
                    && job.pipelineReservation?.host == key.host && job.pipelineReservation?.projectID == key.projectID
                    && job.pipelineReservation?.mergeRequestIID == key.mergeRequestIID
                    && job.pipelineReservation?.pipelineID == key.pipelineID
        }
        let routedWorker = settings.mrActionIntents.contains { intent in
                intent.kind == .pipeline && intent.jobID != nil && intent.target.host == entry.host
                    && intent.target.username == entry.user.username && intent.target.projectID == key.projectID
                    && intent.target.iid == key.mergeRequestIID && intent.request.headPipeline?.id == key.pipelineID
        }
        let refreshAttempt = settings.pipelineRefreshAttempts.contains {
                $0.target.host == entry.host && $0.target.username == entry.user.username && $0.userID == entry.user.id
                    && $0.target.projectID == key.projectID && $0.target.iid == key.mergeRequestIID
                    && $0.oldPipelineID == key.pipelineID
        }
        let assessmentAttempt = settings.pipelineClaimAssessmentAttempts.contains {
            $0.target.host == entry.host && $0.target.username == entry.user.username && $0.userID == entry.user.id
                && $0.target.projectID == key.projectID && $0.target.iid == key.mergeRequestIID && $0.pipelineID == key.pipelineID
        }
        return recordedWorker || routedWorker || refreshAttempt || assessmentAttempt
    }

    func receive(_ event: MergeWorkflowEvent, host: String, user: GitLabAuthenticatedUser) {
        guard let rule = configuredRule(for: event),
              !currentAdmissions.contains(where: { $0.id == event.identity })
        else { return }

        var entry = MergeWorkflowActivityEntry(
            id: event.identity, event: event, createdAt: Date(), host: host, user: user, state: .queued
        )
        switch rule.mode {
        case .off: return
        case .preview: entry.state = .preview
        case .notify: entry.state = .preview
        case .assistant:
            if event.kind == .blockerChange {
                if event.blockerDiagnosis.map({ hasEquivalentBlockerDiagnosis($0, for: entry) }) != false {
                    entry.state = .preview
                }
            } else if event.kind == .pipelineFailure {
                if let key = pipelineKey(entry) {
                    entry.state = pipelineDisposition(entry, key: key)
                } else {
                    entry.state = .skipped
                }
            }
        }

        if event.kind == .reviewUpdate, event.reviewUpdateReasons == [.noRelevantChanges] {
            entry.state = .skipped
            entry.summary = String(localized: .AutomationProgress.reviewSkippedDetail)
        }
        if entry.state == .preview, let explanation = event.blockerExplanation {
            entry.summary = String(localized: explanation)
        }
        if entry.state == .queued, !hasQueueCapacity {
            if event.kind == .pipelineFailure {
                // Pipeline recovery separately rechecks reservations and prior effects.
                entry.state = .skipped
            } else {
                // The monitor already checkpointed this event and won't emit it again.
                entry.deferredForCapacity = true
            }
        }
        if entry.state == .queued, !assistantCanStart { entry.waitingForCodingAssistant = true }
        settings.workflowActivity.insert(entry, at: 0)
        pruneHistory()
        settings.save()
    }

    private func hasEquivalentBlockerDiagnosis(_ diagnosis: MergeBlockerDiagnosis, for entry: MergeWorkflowActivityEntry) -> Bool {
        let target = workKey(entry)
        return savedBlockerDiagnoses(for: entry).contains(diagnosis) || currentAdmissions.contains { previous in
            guard previous.id != entry.id, workKey(previous) == target, previous.user == entry.user,
                  previous.event.blockerDiagnosis == diagnosis else { return false }
            if let jobID = previous.assistantJobID {
                // New handoffs were already compared against their own fuller live evidence.
                return !settings.assistantHandoffs.contains { $0.id == jobID && $0.blockerDiagnosis != nil }
            }
            let previouslyAdmitted = (previous.createdAt, previous.id) < (entry.createdAt, entry.id)
            return previouslyAdmitted && (previous.isReadOnlyFailure
                || [.queued, .running, .waitingForAssistant].contains(previous.state))
        }
    }

    private func savedBlockerDiagnoses(for entry: MergeWorkflowActivityEntry) -> [MergeBlockerDiagnosis] {
        let target = workKey(entry)
        return settings.assistantHandoffs.compactMap { job in
            guard job.key.work == target, job.key.username == entry.user.username else { return nil }
            return job.blockerDiagnosis
        }
    }

    func startNext() {
        guard work == nil, settings.automaticWritesAllowed else { return }
        for entry in currentAdmissions where entry.state == .failed && entry.isReadOnlyFailure
            && entry.assistantJobID == nil && shouldProceed(entry)
            && !hasActiveWorker(entry) {
            guard let failure = entry.readOnlyFailure,
                  failure.configuration.preservingScope(from: settings.automation) != settings.automation
                    || now().timeIntervalSince(failure.date) >= ReadOnlyAssessmentRetry.cooldown else { continue }
            update(entry.id, .queued)
        }
        for next in currentAdmissions.reversed() where next.state == .queued && next.assistantJobID == nil {
            let request = next.event.mergeRequest
            let target = MRAutomationScope.Target.mergeRequest(host: next.host, username: next.user.username,
                projectID: request.projectID, iid: request.iid)
            guard !settings.ignoredMergeRequests.contains(target) else { continue }
            let mode = configuredRule(for: next.event)?.mode
            if next.event.kind == .blockerChange, mode == .assistant,
               next.event.blockerDiagnosis.map({ hasEquivalentBlockerDiagnosis($0, for: next) }) != false {
                mutate(next.id, ifCurrent: next) {
                    $0.state = .preview
                    $0.deferredForWorker = nil
                    $0.deferredForCapacity = nil
                    $0.waitingForCodingAssistant = nil
                    $0.readOnlyFailure = nil
                    $0.summary = $0.event.blockerExplanation.map { String(localized: $0) }
                }
                continue
            }
            guard next.event.kind != .reviewWaiting, mode == .assistant else {
                mutate(next.id, ifCurrent: next) {
                    $0.state = mode == .notify || mode == .preview ? .preview : .skipped
                    $0.deferredForWorker = nil
                    $0.deferredForCapacity = nil
                    $0.waitingForCodingAssistant = nil
                    $0.preparedReviewJobID = nil
                }
                continue
            }
            guard !reviewIsHeldByIntakeFilter(next) else { continue }
            guard assistantCanStart else {
                if next.waitingForCodingAssistant != true {
                    mutate(next.id, ifCurrent: next) { $0.waitingForCodingAssistant = true }
                }
                continue
            }
            if next.deferredForCapacity == true, !hasQueueCapacity { continue }
            if next.event.kind != .pipelineFailure, hasActiveWorker(next) {
                if next.deferredForWorker != true { deferForActiveWorker(next) }
                continue
            }
            // Reserve the exact job identity before the first read can suspend admission.
            let preparedReviewJobID = next.event.kind == .reviewUpdate ? next.preparedReviewJobID ?? UUID() : nil
            mutate(next.id, ifCurrent: next) {
                $0.state = .running
                $0.deferredForWorker = nil
                $0.deferredForCapacity = nil
                $0.waitingForCodingAssistant = nil
                $0.preparedReviewJobID = preparedReviewJobID
            }
            let check = next.event.kind == .reviewUpdate ? next.event.reviewCheck : nil
            let task = Task {
                defer {
                    if check != nil {
                        reviewChecks[next.id] = nil
                    } else {
                        work = nil
                        runningTarget = nil
                    }
                    startNext()
                }
                do {
                    if let check {
                        try await assessReviewChange(check, for: next)
                    } else {
                        try await execute(next, preparedReviewJobID: preparedReviewJobID)
                    }
                } catch is CancellationError {
                    let noAgent = settings.automation.selectedAssistant == nil && shouldProceed(next)
                    mutate(next.id, ifCurrent: next) {
                        $0.state = noAgent ? .queued : .skipped
                        $0.waitingForCodingAssistant = noAgent ? true : nil
                    }
                } catch is MergeBlockerDiagnosis.Superseded {
                    update(next.id, .skipped, ifCurrent: next)
                } catch AssistantJobExecutor.ExecutionError.headChanged where next.event.kind == .reviewUpdate {
                    update(next.id, .skipped, ifCurrent: next)
                    onRemoteChange?()
                } catch AssistantAutomationRunner.HandoffError.mergeRequestBusy where next.event.kind != .pipelineFailure {
                    deferForActiveWorker(next)
                } catch PipelineRefreshError.ownershipReserved {
                    update(next.id, .alreadyRegistered, ifCurrent: next)
                } catch PipelineClaimAssessmentError.ownershipReserved {
                    update(next.id, .alreadyRegistered, ifCurrent: next)
                } catch let failure as PrelaunchReadFailure {
                    mutate(next.id, ifCurrent: next) {
                        $0.state = .failed
                        $0.readOnlyFailure = .init(date: now(), configuration: failure.configuration)
                        $0.summary = String(GlabService.redactWorkflowEvidence(String(describing: failure.cause)).prefix(600))
                    }
                } catch {
                    update(next.id, .failed, ifCurrent: next)
                    let summary = (error as? PipelineRefreshError)?.errorDescription
                        ?? (error as? PipelineClaimAssessmentError)?.errorDescription
                    if let summary {
                        mutate(next.id, ifCurrent: next) { $0.summary = summary }
                    }
                    Log.monitor.error("Merge workflow execution failed: \(String(describing: error), privacy: .private)")
                }
            }
            // A verifier can wait for a provider slot. Keep admitting unrelated MRs.
            if check != nil {
                reviewChecks[next.id] = (target, task)
                continue
            }
            runningTarget = target
            work = task
            return
        }
    }

    private var assistantCanStart: Bool {
        settings.automation.selectedAssistant != nil && canStartAssistant()
    }

    private func deferForActiveWorker(_ entry: MergeWorkflowActivityEntry) {
        mutate(entry.id, ifCurrent: entry) {
            $0.state = .queued
            $0.deferredForWorker = true
        }
    }

    private func hasActiveWorker(_ entry: MergeWorkflowActivityEntry) -> Bool {
        let target = workKey(entry)
        if reviewChecks.values.contains(where: {
            $0.target.host == target.host && $0.target.projectID == target.projectID && $0.target.iid == target.iid
        }) { return true }
        return jobCoordinator?.isWorking(on: target) ?? AssistantAutomationRunner.isWorking(on: target)
    }

    private struct PrelaunchReadFailure: Error {
        let cause: any Error
        let configuration: AutomationSettings
    }

    /// Recheck live evidence on both sides of the cheap decision. An uncertain
    /// answer can narrow the prompt, never create a verdict or authorize a write.
    private func assessReviewChange(_ change: ReviewChangeCheck, for entry: MergeWorkflowActivityEntry) async throws {
        let configuration = settings.automation
        let revision = glab.accountRevision
        let original = entry.event.mergeRequest
        let coordinator = jobCoordinator ?? AssistantAutomationRunner.coordinator
        let outcome: ReviewChangeVerifier.Result? = try await coordinator.withVerificationSlot(on: workKey(entry), settings: settings) { [self] in
            @MainActor func isCurrent() -> Bool {
                shouldProceed(entry) && glab.accountRevision == revision
                    && configuration.preservingScope(from: settings.automation) == settings.automation
                    && settings.workflowActivity.contains { $0.id == entry.id && $0.state == .running && $0.event.reviewCheck == change }
            }
            @MainActor func liveRequest() async throws -> GitLabMergeRequest {
                let observation: (GitLabMergeRequest, String)
                do {
                    observation = try await ReadOnlyAssessmentRetry.run(isCurrent: isCurrent, wait: retryWait) {
                        let user = try await glab.fetchAuthenticatedUser(host: entry.host,
                            expectedUsername: entry.user.username, expectedUserID: entry.user.id)
                        guard user == entry.user else { throw CancellationError() }
                        let request = try await glab.fetchMergeRequest(projectID: original.projectID, iid: original.iid, host: entry.host)
                        let approved = try await glab.hasCurrentApproval(projectID: original.projectID, iid: original.iid,
                            host: entry.host, userID: user.id)
                        guard !approved else { throw CancellationError() }
                        let threads = try await glab.fetchMergeRequestDiscussions(projectID: original.projectID, iid: original.iid, host: entry.host)
                        guard let fingerprint = ReviewVerdict.fingerprint(threads) else {
                            throw AssistantJobExecutor.ExecutionError.contextUnavailable
                        }
                        if try await reviewCoversUpdate(entry, request: request, discussions: threads) { throw CancellationError() }
                        return (request, fingerprint)
                    }
                } catch is CancellationError { throw CancellationError() }
                catch { throw PrelaunchReadFailure(cause: error, configuration: configuration) }
                let (request, fingerprint) = observation
                guard !settings.owns(request, userID: entry.user.id),
                      settings.effectiveAutomationScope.permits(request, host: entry.host, username: entry.user.username),
                      configuredRule(for: entry.event)?.includes(request) == true else { throw CancellationError() }
                guard original.matchesReviewContext(of: request), change.currentHead == original.sha,
                      change.currentBase == nil || change.currentBase == request.evidenceTarget?.base,
                      fingerprint == change.discussionFingerprint else { throw AssistantJobExecutor.ExecutionError.headChanged }
                return request
            }

            let request = try await liveRequest()
            guard request.diffRefs == nil || request.diffRefs?.headSHA == change.currentHead else { return nil }
            let input = ReviewChangeVerifier.Input(host: entry.host, userID: entry.user.id, username: entry.user.username,
                projectID: request.projectID, iid: request.iid, url: request.webURL, targetBranch: request.targetBranch, change: change)
            let result: ReviewChangeVerifier.Result?
            do {
                let answer = try await verifyReviewChange(input, .init(configuration))
                try answer.validate(for: change)
                result = answer
            } catch is CancellationError { throw CancellationError() }
            catch { result = nil }
            let latest = try await liveRequest()
            guard latest.diffRefs == nil || latest.diffRefs?.headSHA == change.currentHead,
                  request.evidenceTarget == latest.evidenceTarget else { return nil }
            return result
        }
        try Task.checkCancellation()
        guard shouldProceed(entry), glab.accountRevision == revision,
              configuration.preservingScope(from: settings.automation) == settings.automation else { throw CancellationError() }

        mutate(entry.id, ifCurrent: entry) { current in
            current.event.reviewCheck = nil
            current.readOnlyFailure = nil
            current.summary = nil
            if outcome?.decision == .skip {
                current.state = .skipped
                current.preparedReviewJobID = nil
                current.event.reviewUpdateReasons = [.noRelevantChanges]
                current.event.context = "The verifier found no material changes between \(change.reviewedHead) and \(change.currentHead)."
                current.summary = String(localized: .AutomationProgress.reviewSkippedDetail)
            } else {
                var focus = change.paths
                if let outcome, outcome.decision == .review {
                    current.event.reviewUpdateReasons = [.integrationRisk]
                    if !outcome.locations.isEmpty {
                        focus = outcome.locations.map { location in
                            location.path + (location.line.map { ":\($0)" } ?? "")
                        }
                    }
                } else {
                    current.event.reviewUpdateReasons = [.integrationUncertain]
                }
                current.event.context += IncrementalReviewScope.focus(on: focus)
                // Persist the decision before ordinary admission rechecks current
                // permissions, the latest SHA and any already completed review.
                current.state = .queued
            }
        }
    }

    private func execute(_ entry: MergeWorkflowActivityEntry, preparedReviewJobID: UUID?) async throws {
        let event = entry.event
        let original = event.mergeRequest
        let blocker = event.blockerDiagnosis
        let assessmentConfiguration = settings.automation
        let assessmentAccountRevision = glab.accountRevision
        var assessmentTargetSHA: String?
        guard shouldProceed(entry) else { throw CancellationError() }

        // Only reads that precede all reservations, writes and worker launches may
        // mark this admission as safe to retry from the beginning.
        @MainActor func preflightRead<Value>(using configuration: AutomationSettings,
                                             _ read: @MainActor () async throws -> Value) async throws -> Value {
            do {
                return try await ReadOnlyAssessmentRetry.run(isCurrent: {
                    self.shouldProceed(entry) && EvidenceContext.sameAccountRevision(assessmentAccountRevision, self.glab.accountRevision)
                        && configuration.preservingScope(from: self.settings.automation) == self.settings.automation
                }, wait: retryWait, operation: read)
            } catch is CancellationError { throw CancellationError() }
            catch { throw PrelaunchReadFailure(cause: error, configuration: configuration) }
        }

        let latest = try await preflightRead(using: assessmentConfiguration) {
            let authenticated = try await self.glab.fetchAuthenticatedUser(host: entry.host,
                expectedUsername: entry.user.username, expectedUserID: entry.user.id)
            guard authenticated == entry.user else { throw CancellationError() }
            let current = try await self.glab.fetchMergeRequest(projectID: original.projectID, iid: original.iid, host: entry.host)
            guard current.state == .opened, EvidenceContext.sameHead(original.sha, current.sha), current.sha != nil,
                  current.webURL.isGitLabMergeRequest(host: entry.host, iid: current.iid),
                  self.settings.effectiveAutomationScope.permits(current, host: entry.host, username: entry.user.username),
                  self.configuredRule(for: event)?.includes(current) == true, self.shouldProceed(entry)
            else { throw CancellationError() }
            if let blocker {
                do { try await self.glab.verifyMergeBlocker(blocker, in: current, host: entry.host) }
                catch is MergeBlockerDiagnosis.Superseded { throw CancellationError() }
            }
            return current
        }
        guard ownsAdmission(entry) else { throw CancellationError() }
        if settings.workflowActivity.first(where: { $0.id == entry.id })?.readOnlyFailure != nil {
            mutate(entry.id, ifCurrent: entry) { $0.readOnlyFailure = nil; $0.summary = nil }
        }
        // Pipeline refresh, reservations, job retries and worker launch remain outside the read retry boundary.

        var handoff: ExistingPipelineWorkDetector.Key?
        var failureAfterInfrastructureRetry: ExistingPipelineWorkDetector.FailedJobs?
        if event.kind == .pipelineFailure {
            guard let key = pipelineKey(entry), settings.owns(latest, userID: entry.user.id),
                  !hasActiveWorker(entry),
                  latest.headPipeline?.id == key.pipelineID,
                  latest.headPipeline?.status == .failed
            else { throw CancellationError() }
            if entry.pipelineClaimAssessment != nil {
                guard mayAssessClaim(entry, current: latest, configuration: assessmentConfiguration) else { throw CancellationError() }
                _ = try await glab.verifiedFailedPipeline(for: latest, host: entry.host, expectedUser: entry.user)
                guard let targetProject = latest.targetProjectID else { throw CancellationError() }
                assessmentTargetSHA = try await glab.fetchBranchHeadSHA(projectID: targetProject, branch: latest.targetBranch, host: entry.host)
                guard mayAssessClaim(entry, current: latest, configuration: assessmentConfiguration),
                      EvidenceContext.sameAccountRevision(assessmentAccountRevision, glab.accountRevision) else { throw CancellationError() }
            } else if let jobs = failureJobs(entry, request: latest), detector.permitsDiagnosisAfterInfrastructureRetry(jobs, for: key) {
                _ = try await glab.verifiedFailedPipeline(for: latest, host: entry.host, expectedUser: entry.user)
                guard try await matchesFailedJobs(jobs.jobIDs, pipelineID: jobs.pipelineID,
                                                  projectID: jobs.pipelineProjectID, host: entry.host) else {
                    throw CancellationError()
                }
                failureAfterInfrastructureRetry = jobs
            } else if settings.automation.autoClaimPipelineFailures && settings.automaticPublicWritesAllowed {
                let proof = try await preflightRead(using: assessmentConfiguration) {
                    try await self.glab.staleFailedPipelineTarget(for: latest, host: entry.host, expectedUser: entry.user)
                }
                if let proof {
                    try await glab.refreshStaleFailedPipeline(proof, for: latest, host: entry.host, expectedUser: entry.user,
                        settings: settings, detector: detector, shouldProceed: { self.shouldProceed(entry) })
                    update(entry.id, .completed)
                    onRemoteChange?()
                    return
                }
            } else {
                _ = try await glab.verifiedFailedPipeline(for: latest, host: entry.host, expectedUser: entry.user)
            }
            guard shouldProceed(entry) else { throw CancellationError() }

            let reservation = if let failureAfterInfrastructureRetry {
                try detector.registerDiagnosisAfterInfrastructureRetry(failureAfterInfrastructureRetry, for: key)
            } else {
                try detector.registerRun(for: key, explicitRetry: entry.pipelineClaimAssessment != nil)
            }
            guard let ownedReservation = reservation else {
                update(entry.id, .alreadyRegistered)
                return
            }
            handoff = ownedReservation
        }
        defer {
            if let handoff { try? detector.finishHandoff(for: handoff) }
        }

        if settings.automaticPublicWritesAllowed, entry.pipelineClaimAssessment == nil, failureAfterInfrastructureRetry == nil,
           event.isInfrastructureFailure, let handoff, let jobID = event.jobID,
           let pipelineProjectID = event.pipelineProjectID,
           latest.headPipeline?.projectID == pipelineProjectID,
           mayRetryInfrastructure(for: event) {
            try await glab.retryVerifiedInfrastructureJob(
                jobID, pipelineID: handoff.pipelineID, projectID: pipelineProjectID, host: entry.host,
                beforeRetry: {
                    let current = try await self.glab.fetchMergeRequest(projectID: latest.projectID, iid: latest.iid, host: entry.host)
                    guard current.state == .opened, settings.owns(current, userID: entry.user.id),
                          current.webURL == latest.webURL, EvidenceContext.sameHead(latest.sha, current.sha),
                          current.sourceProjectID == latest.sourceProjectID, current.sourceBranch == latest.sourceBranch,
                          current.targetProjectID == latest.targetProjectID, current.targetBranch == latest.targetBranch,
                          current.headPipeline?.id == latest.headPipeline?.id,
                          current.headPipeline?.projectID == latest.headPipeline?.projectID,
                          EvidenceContext.sameHead(latest.headPipeline?.sha, current.headPipeline?.sha), current.headPipeline?.status == .failed,
                          EvidenceContext.sameAccountRevision(assessmentAccountRevision, self.glab.accountRevision),
                          self.settings.effectiveAutomationScope.permits(current, host: entry.host, username: entry.user.username),
                          self.configuredRule(for: event)?.includes(current) == true else { throw CancellationError() }
                    if let expectedJobs = event.failedPipelineJobIDs {
                        guard try await self.matchesFailedJobs(expectedJobs, pipelineID: handoff.pipelineID,
                                                               projectID: pipelineProjectID, host: entry.host)
                        else { throw CancellationError() }
                    }
                },
                shouldProceed: {
                    EvidenceContext.sameAccountRevision(assessmentAccountRevision, self.glab.accountRevision) && self.settings.automaticPublicWritesAllowed
                        && self.shouldProceed(entry) && self.mayRetryInfrastructure(for: event)
                }
            )
            if let retry = ExistingPipelineWorkDetector.FailedJobs(request: latest, user: entry.user, jobIDs: [jobID]) {
                try detector.recordInfrastructureRetry(retry, for: handoff)
            }
            update(entry.id, .completed)
            return
        }

        let settingsBeforeLaunch = entry.pipelineClaimAssessment == nil ? settings.automation : assessmentConfiguration
        let feedbackIDs = if event.kind == .newDiscussion && !event.noteIDs.isEmpty {
            try await preflightRead(using: settingsBeforeLaunch) { try await self.uncoveredDiscussionIDs(entry) }
        } else { [Int]() }
        if event.kind == .newDiscussion, !event.noteIDs.isEmpty, feedbackIDs.isEmpty {
            update(entry.id, .skipped)
            return
        }
        let agentReadsEvidence = [.codex, .opencode].contains(settingsBeforeLaunch.assistant)
            && [.reviewUpdate, .newDiscussion].contains(event.kind)
        let evidence = agentReadsEvidence ? "" : await glab.mergeWorkflowEvidence(
            projectID: latest.projectID, iid: latest.iid, host: entry.host,
            noteIDs: event.kind == .newDiscussion ? feedbackIDs : event.noteIDs, jobID: event.jobID
        )
        let stackPosition = await glab.stackPosition(for: workKey(entry))
        let current: GitLabMergeRequest
        if event.kind == .pipelineFailure {
            // The pipeline reservation has already been taken.
            current = try await glab.fetchMergeRequest(projectID: latest.projectID, iid: latest.iid, host: entry.host)
        } else {
            current = try await preflightRead(using: settingsBeforeLaunch) {
                try await self.glab.fetchMergeRequest(projectID: latest.projectID, iid: latest.iid, host: entry.host)
            }
            if event.kind == .reviewUpdate, current.state == .opened, !EvidenceContext.sameHead(latest.sha, current.sha) {
                throw AssistantJobExecutor.ExecutionError.headChanged
            }
        }
        guard current.state == .opened, EvidenceContext.sameHead(latest.sha, current.sha),
              settings.effectiveAutomationScope.permits(current, host: entry.host, username: entry.user.username),
              configuredRule(for: event)?.includes(current) == true,
              shouldProceed(entry), settingsBeforeLaunch.preservingScope(from: settings.automation) == settings.automation
        else { throw CancellationError() }
        if event.kind == .reviewUpdate {
            let alreadyReviewed = try await preflightRead(using: settingsBeforeLaunch) {
                try await self.reviewCoversUpdate(entry, request: current)
            }
            if alreadyReviewed {
                mutate(entry.id, ifCurrent: entry) {
                    $0.state = .skipped
                    $0.preparedReviewJobID = nil
                }
                return
            }
        }
        let currentBlocker = blocker.flatMap { MergeBlockerDiagnosis(request: current, leftMergeTrain: $0.leftMergeTrain) }
        if let blocker {
            do { try blocker.validate(current) }
            catch AssistantJobExecutor.ExecutionError.contextUnavailable {
                throw PrelaunchReadFailure(cause: AssistantJobExecutor.ExecutionError.contextUnavailable,
                    configuration: settingsBeforeLaunch)
            }
            if let currentBlocker, savedBlockerDiagnoses(for: entry).contains(where: { $0.isEquivalent(to: currentBlocker) }) {
                throw MergeBlockerDiagnosis.Superseded()
            }
        }
        if event.kind == .pipelineFailure {
            guard current.headPipeline?.id == event.pipelineID else { throw CancellationError() }
            _ = try await glab.verifiedFailedPipeline(for: current, host: entry.host, expectedUser: entry.user)
            guard shouldProceed(entry), settingsBeforeLaunch.preservingScope(from: settings.automation) == settings.automation else { throw CancellationError() }
        }
        if !feedbackIDs.isEmpty, feedbackIDs != AssistantAutomationRunner.unhandledFeedback(
            feedbackIDs, work: workKey(entry), username: entry.user.username, settings: settings
        ) { throw CancellationError() }

        let repository = latest.webURL.gitLabProjectPath.split(separator: "/").last.map(String.init)
            ?? "project \(latest.projectID)"
        let eventContext = feedbackIDs.isEmpty ? event.context : "New unresolved review notes: \(feedbackIDs.map(String.init).joined(separator: ", "))."
        var assessmentInstructions = ""
        if let lineage = entry.pipelineClaimAssessment {
            guard let reservation = handoff, let targetSHA = assessmentTargetSHA,
                  let sourceProject = current.sourceProjectID, let source = current.sha,
                  let targetProject = current.targetProjectID, let pipeline = current.headPipeline,
                  let pipelineProject = pipeline.projectID, let pipelineID = pipeline.id, let pipelineSHA = pipeline.sha,
                  current.sourceProjectID == latest.sourceProjectID, current.sourceBranch == latest.sourceBranch,
                  current.targetProjectID == latest.targetProjectID, current.targetBranch == latest.targetBranch,
                  EvidenceContext.sameHead(latest.headPipeline?.sha, current.headPipeline?.sha),
                  mayAssessClaim(entry, current: current, configuration: assessmentConfiguration, reservation: reservation)
            else { throw CancellationError() }
            let finalTarget = try await glab.fetchBranchHeadSHA(projectID: targetProject, branch: current.targetBranch, host: entry.host)
            let finalUser = try await glab.fetchAuthenticatedUser(host: entry.host, expectedUsername: entry.user.username)
            guard EvidenceContext.sameHead(targetSHA, finalTarget), finalUser == entry.user, EvidenceContext.sameAccountRevision(assessmentAccountRevision, glab.accountRevision),
                  mayAssessClaim(entry, current: current, configuration: assessmentConfiguration, reservation: reservation)
            else { throw CancellationError() }
            let attempt = PipelineClaimAssessmentAttempt(
                target: .init(host: entry.host, username: entry.user.username, projectID: current.projectID, iid: current.iid),
                userID: entry.user.id, lineage: lineage, assessmentActivityID: entry.id,
                sourceProjectID: sourceProject, sourceBranch: current.sourceBranch, sourceSHA: source,
                targetProjectID: targetProject, targetBranch: current.targetBranch, targetSHA: targetSHA,
                pipelineProjectID: pipelineProject, pipelineID: pipelineID, pipelineSHA: pipelineSHA, createdAt: Date())
            guard settings.savePipelineClaimAssessmentAttempt(attempt) else { throw PipelineClaimAssessmentError.persistenceUnavailable }
            guard shouldProceed(entry), assessmentConfiguration.preservingScope(from: settings.automation) == settings.automation,
                  !settings.ignoredMergeRequests.contains(attempt.target), detector.ownsReservation(for: reservation),
                  EvidenceContext.sameAccountRevision(assessmentAccountRevision, glab.accountRevision) else { throw CancellationError() }
            assessmentInstructions = """
                This is a NEW current-state assessment, not a retry of an earlier worker. An old local pipeline claim has no recorded worker.
                Do not replay any prior task, command, push, job retry, draft operation or claimed result.
                First reconcile live \(glab.provider.name) account, MR/source head \(source), target \(current.targetBranch) at \(targetSHA),
                pipeline \(pipelineID), current jobs and retry history, recent commits, discussions and existing drafts before any writes.
                The old receipt alone does not require a user decision: the configured permissions authorize a fresh diagnosis of the CURRENT state.
                Identify work already delivered or underway and avoid duplicate fixes, retries and replies. If ownership, delivery or the current
                source/target/account cannot be safely reconciled, report the specific blocker and do not repeat an uncertain operation.
                Only after independently verifying a warranted correction may you implement it under the current follow-up push and proof rules.

                """
        }
        let context = assessmentInstructions + """
            Task: \(event.kind.taskName).
            Expected head: \(latest.sha ?? "")
            Event: \(eventContext)

            Fallback if needed: \(event.kind.instructions)
            """
        let access: AssistantAutomationRunner.Access = if agentReadsEvidence {
            .gitLabRead
        } else if settingsBeforeLaunch.permitsAssistantTools(project: latest.webURL.gitLabProjectPath) {
            .configuredTools
        } else { .preparation }
        // Planning events keep their narrower remote-action policy, but every CLI route can inspect live evidence with tools.
        let mrWorkflow: AssistantAutomationRunner.MRWorkflow? = switch event.kind {
        case .reviewUpdate: .review
        case .newDiscussion, .pipelineFailure: settings.owns(current, userID: entry.user.id) ? .followUp : nil
        case .reviewWaiting: nil
        case .blockerChange, .stackDependencyMerged: nil
        }
        let isolation = mrWorkflow == .followUp ? "\n\n\(AssistantAutomationRunner.isolatedFixInstructions)" : ""
        let suppliedEvidence = agentReadsEvidence ? "" : glab.provider.evidenceBlock(evidence)
        let bindLaunchSnapshot = event.kind == .reviewUpdate || blocker != nil || entry.pipelineClaimAssessment != nil
            || failureAfterInfrastructureRetry != nil
        if let failureAfterInfrastructureRetry, let handoff {
            guard failureJobs(entry, request: current) == failureAfterInfrastructureRetry,
                  try await matchesFailedJobs(failureAfterInfrastructureRetry.jobIDs, pipelineID: handoff.pipelineID,
                                              projectID: failureAfterInfrastructureRetry.pipelineProjectID, host: entry.host),
                  EvidenceContext.sameAccountRevision(assessmentAccountRevision, glab.accountRevision), shouldProceed(entry), !hasActiveWorker(entry),
                  settingsBeforeLaunch.preservingScope(from: settings.automation) == settings.automation,
                  try detector.recordDiagnosisAfterInfrastructureRetry(failureAfterInfrastructureRetry, for: handoff)
            else { throw CancellationError() }
        }
        let confirmation: AssistantAutomationRunner.PipelineHandoffConfirmation?
        if event.kind == .pipelineFailure, confirmedPipelineHandoffs.contains(entry.id) {
            guard let reservation = handoff, let token = reservation.reservationID,
                  let head = latest.sha, GlabService.isFullGitSHA(head) else {
                throw AssistantJobExecutor.ExecutionError.contextUnavailable
            }
            confirmation = .init(target: .init(host: entry.host, username: entry.user.username,
                projectID: latest.projectID, iid: latest.iid), pipelineID: reservation.pipelineID,
                headSHA: head, reservationID: token)
        } else { confirmation = nil }
        let checkedRequest = event.reviewUpdateReasons?.contains(where: {
            $0 == .integrationRisk || $0 == .integrationUncertain
        }) == true ? original : nil
        let job: AssistantAutomationRunner.Handoff
        do {
            job = try await AssistantAutomationRunner.launch(
                settingsBeforeLaunch.assistant,
                title: "\(repository) \(latest.webURL.requestReference(latest.iid)) (\(latest.author.assistantTitleName(viewerUsername: entry.user.username)))",
                stackPosition: stackPosition,
                mergeRequestURL: latest.webURL,
                prompt: context + isolation + suppliedEvidence,
                workspace: settingsBeforeLaunch.assistantWorkspace,
                access: access,
                work: workKey(entry), username: entry.user.username, settings: settings, pipelineReservation: handoff,
                feedbackNoteIDs: feedbackIDs, isReview: event.kind == .reviewUpdate, mrWorkflow: mrWorkflow,
                expectedHeadSHA: bindLaunchSnapshot || confirmation != nil ? current.sha : nil, jobCoordinator: jobCoordinator,
                configurationSnapshot: bindLaunchSnapshot ? settingsBeforeLaunch : nil,
                glab: glab.freshSession(), workflowEventKind: event.kind, pipelineHandoffConfirmation: confirmation,
                preparedWorkflowReview: preparedReviewJobID.map { .init(jobID: $0, user: entry.user, checkedRequest: checkedRequest) },
                blockerDiagnosis: currentBlocker, reviewLaunchReasons: event.reviewUpdateReasons
            )
        } catch let failure as AssistantAutomationRunner.ReviewAdmissionReadFailure where event.kind == .reviewUpdate {
            throw PrelaunchReadFailure(cause: failure.cause, configuration: settingsBeforeLaunch)
        }
        // Transfer this owned reservation to the CLI run; terminal completion
        // releases it through the monitor callback rather than user dismissal.
        handoff = nil
        mutate(entry.id, ifCurrent: entry) {
            $0.assistantJobID = job.id
            $0.state = .waitingForAssistant
            $0.preparedReviewJobID = nil
        }
        synchronizeAssistantJobs()
    }

    private func configuredRule(for event: MergeWorkflowEvent) -> MergeWorkflowRule? {
        guard glab.boardFilter.includes(event.mergeRequest.webURL) else { return nil }
        guard settings.automation.hasAutomaticActionConsent, let host = glab.resolvedHost, let username = glab.currentUsername,
              settings.effectiveAutomationScope.permits(event.mergeRequest, host: host, username: username) else { return nil }
        var rule = settings.automation.workflowRules[event.kind]
        rule.mode = rule.effectiveMode(for: event.kind)
        return rule.mode != .off && rule.includes(event.mergeRequest) ? rule : nil
    }

    private func mayAssessClaim(
        _ entry: MergeWorkflowActivityEntry, current: GitLabMergeRequest, configuration: AutomationSettings,
        reservation: ExistingPipelineWorkDetector.Key? = nil
    ) -> Bool {
        guard let lineage = entry.pipelineClaimAssessment, let key = pipelineKey(entry),
              let skipped = settings.workflowActivity.first(where: { $0.id == lineage.skippedActivityID }),
              skipped.createdAt == lineage.skippedCreatedAt, skipped.state == .skipped, skipped.pipelineClaimAssessment == nil,
              skipped.host == entry.host, skipped.user == entry.user, skipped.assistantJobID == nil,
              (skipped.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              skipped.event.pipelineID == key.pipelineID, skipped.event.mergeRequest.projectID == current.projectID,
              skipped.event.mergeRequest.iid == current.iid, EvidenceContext.sameHead(skipped.event.mergeRequest.sha, current.sha),
              current.state == .opened, settings.owns(current, userID: entry.user.id),
              settings.effectiveAutomationScope.permits(current, host: entry.host, username: entry.user.username),
              current.headPipeline?.id == key.pipelineID, current.headPipeline?.status == .failed,
              configuration.preservingScope(from: settings.automation) == settings.automation,
              settings.automation.autoClaimPipelineFailures, settings.automation.hasAutomaticActionConsent,
              shouldProceed(entry), configuredRule(for: entry.event)?.includes(current) == true,
              !settings.ignoredMergeRequests.contains(.init(host: entry.host, username: entry.user.username,
                                                          projectID: current.projectID, iid: current.iid)),
              !hasRecordedPipelineEffects(skipped, key: key), !AssistantAutomationRunner.isWorking(on: workKey(entry)),
              detector.hasEmptyPipelineReceipt(for: key) else { return false }
        if let reservation { return detector.ownsReservation(for: reservation) }
        return !detector.hasActiveReservation(for: key)
    }

    private func reviewCoversUpdate(_ entry: MergeWorkflowActivityEntry, request: GitLabMergeRequest,
                                    discussions supplied: [GitLabMergeRequestDiscussion]? = nil) async throws -> Bool {
        let work = workKey(entry)
        func authenticatedVerdict() -> ReviewVerdict? {
            ReviewVerdictStore.authenticatedVerdict(host: work.host, projectID: work.projectID, iid: work.iid,
                user: entry.user, settings: settings)
        }
        guard request.mergeRequestID == entry.event.mergeRequest.mergeRequestID,
              request.webURL == entry.event.mergeRequest.webURL, !settings.owns(request, userID: entry.user.id),
              let head = request.sha,
              let verdict = ReviewVerdictStore.verdict(host: work.host, projectID: work.projectID, iid: work.iid, user: entry.user),
              verdict.verdict != .objections, verdict.evidenceContext.binds(to: request.evidenceContext(), policy: .requestText),
              await AssistantJobJournal.loadKey(), authenticatedVerdict() == verdict,
              AutomaticApprovalGate.permits(request, head: head,
                reviewed: ReviewVerdictStore.authenticatedTarget(for: verdict, settings: settings)) else { return false }
        let discussions = if let supplied { supplied } else {
            try await glab.fetchMergeRequestDiscussions(projectID: work.projectID, iid: work.iid, host: work.host)
        }
        return authenticatedVerdict() == verdict
            && ReviewVerdictStore.contentMatches(verdict, head: head, discussions: discussions, user: entry.user)
    }

    private func uncoveredDiscussionIDs(_ entry: MergeWorkflowActivityEntry) async throws -> [Int] {
        let work = workKey(entry)
        async let pending = glab.fetchTodos(host: work.host)
        let discussions = try await glab.fetchMergeRequestDiscussions(projectID: work.projectID, iid: work.iid, host: work.host)
        let todos = try await pending.get()
        let ids = Set(entry.event.noteIDs)
        let notes = GitLabMergeRequestDiscussion.unresolvedFeedback(in: discussions, excluding: entry.user.id)
            .filter { $0.id.map(ids.contains) == true }
        let uncovered = TodoAutomationEvent.feedbackWithoutTodo(
            notes, todos: todos, host: work.host, projectID: work.projectID, iid: work.iid, username: entry.user.username
        ).compactMap(\.id)
        return AssistantAutomationRunner.unhandledFeedback(uncovered, work: work, username: entry.user.username, settings: settings)
    }

    private func mayRetryInfrastructure(for event: MergeWorkflowEvent) -> Bool {
        guard let rule = configuredRule(for: event), rule.retryInfrastructureFailure else { return false }
        return MergeWorkflowRule.projectPaths(rule.projects).contains(event.mergeRequest.webURL.gitLabProjectPath)
    }

    private func workKey(_ entry: MergeWorkflowActivityEntry) -> AssistantAutomationRunner.MergeRequestWork {
        .init(host: entry.host, projectID: entry.event.mergeRequest.projectID, iid: entry.event.mergeRequest.iid)
    }

    private func pipelineKey(_ entry: MergeWorkflowActivityEntry) -> ExistingPipelineWorkDetector.Key? {
        guard let pipelineID = entry.event.pipelineID else { return nil }
        return .init(
            host: entry.host, projectID: entry.event.mergeRequest.projectID,
            mergeRequestIID: entry.event.mergeRequest.iid, pipelineID: pipelineID
        )
    }

    private func pipelineDisposition(
        _ entry: MergeWorkflowActivityEntry, key: ExistingPipelineWorkDetector.Key
    ) -> MergeWorkflowActivityState {
        if detector.hasActiveReservation(for: key) || hasActiveWorker(entry) {
            return .alreadyRegistered
        }
        if settings.automation.autoClaimPipelineFailures { return .queued }
        return detector.status(for: key) == .unverified || canDiagnoseAfterInfrastructureRetry(entry, key: key)
            ? .awaitingPipelineHandoff : .alreadyRegistered
    }

    private func failureJobs(_ entry: MergeWorkflowActivityEntry, request: GitLabMergeRequest) -> ExistingPipelineWorkDetector.FailedJobs? {
        guard let jobIDs = entry.event.failedPipelineJobIDs,
              MergeRequestDependencySummary.Context(entry.event.mergeRequest) == .init(request),
              entry.event.pipelineID == request.headPipeline?.id,
              entry.event.pipelineProjectID == request.headPipeline?.projectID,
              EvidenceContext.sameHead(entry.event.mergeRequest.headPipeline?.sha, request.headPipeline?.sha) else { return nil }
        return .init(request: request, user: entry.user, jobIDs: jobIDs)
    }

    private func canDiagnoseAfterInfrastructureRetry(_ entry: MergeWorkflowActivityEntry,
                                                      key: ExistingPipelineWorkDetector.Key) -> Bool {
        guard entry.pipelineClaimAssessment == nil,
              let jobs = failureJobs(entry, request: entry.event.mergeRequest) else { return false }
        return detector.permitsDiagnosisAfterInfrastructureRetry(jobs, for: key)
    }

    private func matchesFailedJobs(_ expected: [Int], pipelineID: Int, projectID: Int, host: String) async throws -> Bool {
        let jobs = try await glab.fetchPipelineFailedJobs(projectID: projectID, pipelineID: pipelineID, host: host)
        return GitLabPipelineJob.blockingFailureIDs(jobs) == expected
    }

    private func isCurrent(host: String, user: GitLabAuthenticatedUser) -> Bool {
        EvidenceContext(account: user.account(on: host)).binds(to: glab.evidenceAccountContext, policy: .accountIdentity)
    }

    private func reviewIsHeldByIntakeFilter(_ entry: MergeWorkflowActivityEntry) -> Bool {
        guard entry.event.kind == .reviewUpdate else { return false }
        let request = entry.event.mergeRequest
        let target = MRAutomationScope.Target.mergeRequest(host: entry.host, username: entry.user.username,
            projectID: request.projectID, iid: request.iid)
        return settings.intakeFilterHolds(target)
    }

    private func shouldProceed(_ entry: MergeWorkflowActivityEntry) -> Bool {
        settings.automaticWritesAllowed && ownsAdmission(entry) && !reviewIsHeldByIntakeFilter(entry)
            && entry.event.kind != .reviewWaiting && isCurrent(host: entry.host, user: entry.user)
            && (entry.event.kind != .blockerChange || entry.event.blockerDiagnosis != nil)
            && configuredRule(for: entry.event)?.mode == .assistant
            && (entry.event.kind != .pipelineFailure || settings.automation.autoClaimPipelineFailures
                || confirmedPipelineHandoffs.contains(entry.id))
    }

    private func ownsAdmission(_ entry: MergeWorkflowActivityEntry) -> Bool {
        settings.workflowActivity.contains {
            $0.id == entry.id && $0.host == entry.host && $0.user == entry.user
                && $0.createdAt == entry.createdAt && $0.assistantJobID == entry.assistantJobID
        }
    }

    private func update(_ id: String, _ state: MergeWorkflowActivityState, ifCurrent expected: MergeWorkflowActivityEntry? = nil) {
        mutate(id, ifCurrent: expected) { $0.state = state }
    }

    private func mutate(_ id: String, ifCurrent expected: MergeWorkflowActivityEntry? = nil,
                        _ change: (inout MergeWorkflowActivityEntry) -> Void) {
        guard expected.map(ownsAdmission) ?? true,
              let index = settings.workflowActivity.firstIndex(where: { $0.id == id }) else { return }
        change(&settings.workflowActivity[index])
        settings.save()
    }

    private func pruneHistory() {
        AssistantAutomationRunner.migrateTaskOrigins(settings: settings)
        let excess = settings.workflowActivity.count - 120
        guard excess > 0 else { return }
        let jobs = WorkflowExecutionProjection.JobIndex(settings.assistantHandoffs)
        let projected = settings.workflowActivity.map(jobs.entry)
        let active: [MergeWorkflowActivityState] = [.queued, .running, .waitingForAssistant]
        let protected = Set(zip(settings.workflowActivity, projected).flatMap { entry, visible -> [String] in
            // These admissions are the only durable way to resume after the monitor
            // checkpoint. A claim assessment also needs its original skipped entry.
            let pending = entry.assistantJobID == nil && (entry.state == .awaitingPipelineHandoff
                || (entry.state == .failed && entry.isReadOnlyFailure))
            guard let lineage = entry.pipelineClaimAssessment else { return pending ? [entry.id] : [] }
            let unconfirmed = (active.contains(entry.state) || entry.assistantJobID != nil)
                && !jobs.hasTerminalExecution(entry)
            guard pending || active.contains(visible.state) || unconfirmed else { return [] }
            return [entry.id, lineage.skippedActivityID]
        })
        let removable = projected.indices.reversed().filter {
            let entry = projected[$0]
            return !active.contains(entry.state) && !protected.contains(entry.id)
        }
        for index in removable.prefix(excess) {
            settings.workflowActivity.remove(at: index)
        }
    }
}

private extension MergeWorkflowTrigger {
    var taskName: String {
        switch self {
        case .pipelineFailure: "CI failure"
        case .reviewUpdate: "re-review"
        case .newDiscussion: "review feedback"
        case .blockerChange: "merge blocker"
        case .stackDependencyMerged: "stack follow-up"
        case .reviewWaiting: "waiting for review"
        }
    }

    var instructions: String {
        switch self {
        case .pipelineFailure:
            "Diagnose the pipeline failure and separate infrastructure failures from code failures. Implement and verify warranted in-scope fixes. When follow-up push is enabled, commit and push tested corrections, then re-fetch the remote HEAD and verify source content. With push off, pending or failed, report the result in the run summary."
        case .reviewUpdate:
            "Use the event to scope the re-review. Check new or changed requirements in the MR title or description against the relevant implementation and discussions. Assess changed code, new or edited notes, and author replies as applicable. Recheck existing findings. Raise new findings tied to the evidence identified in the event. Apply the review workflow rules to any reply drafts."
        case .newDiscussion:
            "Evaluate the new review threads on my MR. For warranted fixes, implement, verify, commit, push when authorized, and verify remote HEAD/content. With push off, pending or failed, report the result in the run summary."
        case .blockerChange:
            "Explain which merge blocker changed and what will unblock this MR."
        case .stackDependencyMerged:
            "The parent MR in this stack was merged. Identify the correct target and prepare a rebase or retarget plan, showing which diff should remain. Leave the remote target and branches for the user."
        case .reviewWaiting:
            "Track review waiting locally. Do not create reminders or other comments."
        }
    }
}
