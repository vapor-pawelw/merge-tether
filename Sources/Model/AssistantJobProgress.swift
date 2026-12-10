import Foundation

@MainActor
extension AssistantAutomationRunner.Handoff {
    func progressStartedAt(processStarts: [UUID: Date]) -> Date? {
        guard operationalExecution?.state == .running else { return nil }
        return processStarts[id]
    }

    func reviewReason(workflows: [MergeWorkflowActivityEntry], intents: [MRTodoIntent]) -> String? {
        guard AssistantAutomationRunner.recordsReviewVerdict(for: self) || readOnlyReview == true else { return nil }
        let reasons = MRAutomationHistory.reviewLaunchReasons(for: self, workflows: workflows, intents: intents)
        let fallback = ReviewLaunchReason.requestReason(for: feedbackTodos?.last?.action)
            ?? (manual == true ? .manualReview : .reasonUnavailable)
        return ReviewLaunchReason.message(for: reasons.isEmpty ? [fallback] : reasons)
    }

    func progressStatus(intents: [MRTodoIntent] = [], conflictReceipts: Set<MergeConflictReceipt> = []) -> String {
        MRActivity.agentStatus(progressTitle(intents: intents, conflictReceipts: conflictReceipts), assistant: key.assistant)
    }

    /// Task routing identifies the activity; CLI output cannot reliably identify a live substep.
    func progressTitle(intents: [MRTodoIntent] = [], conflictReceipts: Set<MergeConflictReceipt> = []) -> LocalizedStringResource {
        let intentKind = intents.first {
            $0.jobID == id && $0.target.host == key.work.host && $0.target.username == key.username
                && $0.target.projectID == key.work.projectID && $0.target.iid == key.work.iid
        }?.kind
        let conflict = conflictReceipts.contains {
            $0.jobID == id && $0.host == key.work.host && $0.projectID == key.work.projectID && $0.iid == key.work.iid
        }
        if let execution = operationalExecution, execution.state == .queued {
            return execution.diskAdmissionIssue?.waitingTitle ?? .AutomationProgress.progressQueued
        }
        if pipelineReservation != nil || intentKind == .pipeline || AssistantAutomationRunner.isForeignPipelineDiagnosis(for: self) {
            return .AutomationProgress.progressPipeline
        }
        if intentKind == .conflict || conflict || allowsPush { return .AutomationProgress.progressConflicts }
        if workflow == .review || reviewModel != nil { return .AutomationProgress.progressReview }
        if workflow == .followUp { return .AutomationProgress.progressFeedback }
        return .AutomationProgress.progressAgent
    }
}
