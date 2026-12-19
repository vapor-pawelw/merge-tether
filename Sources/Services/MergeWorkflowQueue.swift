import Foundation

/// The workflow journal owns admission and recovery. Execution results stay in the
/// assistant journal and are joined by job identity, never copied into queue state.
@MainActor
final class MergeWorkflowQueue {
    private let settings: SettingsManager

    init(settings: SettingsManager) {
        self.settings = settings
    }

    func owns(_ entry: MergeWorkflowActivityEntry) -> Bool {
        settings.workflowActivity.contains { $0.matches(entry) }
    }

    @discardableResult
    func mutate(_ entry: MergeWorkflowActivityEntry, _ change: (inout MergeWorkflowActivityEntry) -> Void) -> Bool {
        guard let index = settings.workflowActivity.firstIndex(where: { $0.matches(entry) }) else { return false }
        change(&settings.workflowActivity[index])
        return settings.save()
    }

    func update(_ entry: MergeWorkflowActivityEntry, _ state: MergeWorkflowActivityState) {
        mutate(entry) {
            if state == .queued { $0.enqueue() }
            else { $0.finishAdmission(state) }
        }
    }

    /// Durable before taking a reservation, making a write or calling the launcher.
    /// On a failed save the caller must not perform the action.
    func beginDispatch(_ entry: MergeWorkflowActivityEntry) throws {
        guard settings.automaticWritesAllowed, !Task.isCancelled,
              let index = settings.workflowActivity.firstIndex(where: { $0.matches(entry) }),
              settings.workflowActivity[index].state == .running, settings.workflowActivity[index].phase == .reading
        else { throw CancellationError() }
        settings.workflowActivity[index].phase = .dispatching
        guard settings.save(), settings.automaticWritesAllowed else { throw CancellationError() }
    }

    func restoreInterrupted() {
        var changed = false
        for index in settings.workflowActivity.indices where [.queued, .running].contains(settings.workflowActivity[index].state) {
            let entry = settings.workflowActivity[index]
            if entry.event.kind == .reviewUpdate, entry.assistantJobID == nil,
               let id = entry.preparedReviewJobID {
                guard settings.automaticActionsAllowed else { continue }
                let jobs = settings.assistantHandoffs.filter { $0.id == id }
                if jobs.count == 1, let job = jobs.first, job.key.work == entry.work,
                   job.key.username == entry.user.username, job.manual != true, job.workflow == .review,
                   job.workflowEventKind == .reviewUpdate, EvidenceContext.sameHead(job.expectedHeadSHA, entry.event.mergeRequest.sha),
                   job.execution != nil {
                    // The handoff may have reached disk before the workflow link.
                    settings.workflowActivity[index].assistantJobID = job.id
                    settings.workflowActivity[index].finishAdmission(.waitingForAssistant)
                    changed = true
                    continue
                }
                if jobs.isEmpty, !AssistantAutomationRunner.PreparedWorkflowReview.hasExecutionEvidence(for: id) {
                    if entry.state != .queued {
                        settings.workflowActivity[index].enqueue()
                        changed = true
                    }
                    continue
                }
            } else if entry.canRestartBeforeDispatch {
                if entry.state == .running {
                    settings.workflowActivity[index].enqueue()
                    changed = true
                }
                continue
            }
            settings.workflowActivity[index].finishAdmission(.skipped)
            changed = true
        }
        if changed { settings.save() }
    }

    func insert(_ admission: MergeWorkflowActivityEntry) {
        var entry = admission
        if entry.state == .queued { entry.enqueue() }
        settings.workflowActivity.insert(entry, at: 0)
    }

    @discardableResult
    func saveAdmissions(isWaitingForOwnership: (MergeWorkflowActivityEntry) -> Bool) -> Bool {
        pruneHistory(isWaitingForOwnership: isWaitingForOwnership)
        return settings.save()
    }

    private func pruneHistory(isWaitingForOwnership: (MergeWorkflowActivityEntry) -> Bool) {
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
                || (entry.state == .failed && entry.isReadOnlyFailure)
                || (entry.state == .alreadyRegistered && isWaitingForOwnership(entry)))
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
