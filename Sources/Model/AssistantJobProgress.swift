import Foundation

@MainActor
extension AssistantAutomationRunner.Handoff {
    func progressStartedAt(processStarts: [UUID: Date]) -> Date? {
        guard operationalExecution?.state == .running else { return nil }
        return processStarts[id]
    }

    func reviewReason(workflows: [MergeWorkflowActivityEntry], intents: [MRTodoIntent]) -> String? {
        ReviewLaunchReason.message(for: reviewReasons(workflows: workflows, intents: intents))
    }

    func reviewReasons(workflows: [MergeWorkflowActivityEntry], intents: [MRTodoIntent]) -> [ReviewLaunchReason] {
        guard AssistantAutomationRunner.recordsReviewVerdict(for: self) || readOnlyReview == true else { return [] }
        let reasons = MRAutomationHistory.reviewLaunchReasons(for: self, workflows: workflows, intents: intents)
        let fallback = ReviewLaunchReason.requestReason(for: feedbackTodos?.last?.action)
            ?? (manual == true ? .manualReview : .reasonUnavailable)
        return reasons.isEmpty ? [fallback] : reasons
    }

    func progressStatus(intents: [MRTodoIntent] = [], conflictReceipts: Set<MergeConflictReceipt> = []) -> String {
        MRActivity.agentStatus(progressTitle(intents: intents, conflictReceipts: conflictReceipts), assistant: key.assistant)
    }

    /// Task routing identifies the activity; CLI output cannot reliably identify a live substep.
    func progressTitle(intents: [MRTodoIntent] = [], conflictReceipts: Set<MergeConflictReceipt> = []) -> LocalizedStringResource {
        if let execution = operationalExecution, execution.state == .queued {
            return execution.diskAdmissionIssue?.waitingTitle ?? .AutomationProgress.progressQueued
        }
        return switch progressTask(intents: intents, conflictReceipts: conflictReceipts) {
        case .pipeline: .AutomationProgress.progressPipeline
        case .conflicts: .AutomationProgress.progressConflicts
        case .review: .AutomationProgress.progressReview
        case .feedback: .AutomationProgress.progressFeedback
        case .other: .AutomationProgress.progressAgent
        }
    }

    enum ProgressTask { case pipeline, conflicts, review, feedback, other }

    func progressTask(intents: [MRTodoIntent], conflictReceipts: Set<MergeConflictReceipt>) -> ProgressTask {
        let intentKind = intents.first {
            $0.jobID == id && $0.target.host == key.work.host && $0.target.username == key.username
                && $0.target.projectID == key.work.projectID && $0.target.iid == key.work.iid
        }?.kind
        let conflict = conflictReceipts.contains {
            $0.jobID == id && $0.host == key.work.host && $0.projectID == key.work.projectID && $0.iid == key.work.iid
        }
        if pipelineReservation != nil || intentKind == .pipeline || AssistantAutomationRunner.isForeignPipelineDiagnosis(for: self) {
            return .pipeline
        }
        if intentKind == .conflict || conflict || allowsPush { return .conflicts }
        if workflow == .review || reviewModel != nil { return .review }
        if workflow == .followUp { return .feedback }
        return .other
    }
}
