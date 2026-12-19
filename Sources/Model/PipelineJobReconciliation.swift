import Foundation

/// The board, To-Do reconciliation and the merge gate retire the same CI-only failures.
/// This never changes the worker result or releases its reservation.
enum PipelineJobReconciliation {
    static func matchingDetails(_ displayed: GitLabMergeRequest?, details: GitLabMergeRequest?,
                                checkedAt: Date?, job: AssistantAutomationRunner.Handoff?) -> GitLabMergeRequest? {
        guard let displayed, let details, let checkedAt, let job,
              checkedAt >= (job.execution?.finishedAt ?? job.createdAt),
              displayed.projectID == job.key.work.projectID, displayed.iid == job.key.work.iid,
              displayed.webURL.isGitLabMergeRequest(host: job.key.work.host, iid: displayed.iid),
              details.isOwned(by: job.key.username, includingAssignee: job.dependsOnAssignment),
              MRAttentionRecord.sameContext(displayed, details),
              let pipeline = details.headPipeline, let id = pipeline.id, id > 0,
              id >= (displayed.headPipeline?.id ?? 0) else { return nil }
        // A fork can run branch and MR head pipelines. Showing progress does not release a reservation.
        if let project = pipeline.projectID, project != displayed.projectID {
            guard project > 0, project == displayed.sourceProjectID, displayed.targetProjectID == displayed.projectID,
                  EvidenceContext.sameHead(displayed.sha, pipeline.sha),
                  pipeline.ref == nil || pipeline.ref == displayed.sourceBranch
                    || pipeline.ref == "refs/merge-requests/\(displayed.iid)/head" else { return nil }
        }
        return details
    }

    static func clearsFailure(_ status: GitLabPipelineStatus) -> Bool {
        [.success, .running, .pending, .created, .preparing, .waitingForResource].contains(status)
    }

    /// A build notification records where the work came from. A reviewer's note is separate work.
    private static func hasOnlyPipelineEvents(_ job: AssistantAutomationRunner.Handoff,
                                              request: GitLabMergeRequest) -> Bool {
        guard let events = job.feedbackTodos, !events.isEmpty else { return true }
        guard job.taskIntent == .pipelineDiagnosis, job.workflow == .followUp,
              job.mergeRequestURL == request.webURL, job.draftRepair == nil,
              job.execution?.pendingWorkerAudit == nil, job.execution?.remoteEffects?.isEmpty != false,
              job.execution?.businessDecisionNoteIDs?.isEmpty != false,
              let pipeline = request.headPipeline, pipeline.status == .success,
              pipeline.projectID == request.projectID,
              EvidenceContext.sameHead(pipeline.sha, request.sha) else { return false }
        return events.allSatisfy {
            $0.action == .buildFailed && $0.linkedNoteID == nil
                && $0.targetURL.gitLabTodoMergeRequestURL(host: job.key.work.host, iid: request.iid) == request.webURL
        }
    }

    static func isObsolete(_ job: AssistantAutomationRunner.Handoff?, request: GitLabMergeRequest?) -> Bool {
        guard let job, let request, let prior = job.pipelineReservation,
              let state = job.operationalExecution?.state, !state.isActive,
              [.blocked, .failed, .interrupted, .cancelled].contains(state),
              !job.allowsPush, job.workflow != .review, job.reviewModel == nil,
              (job.feedbackNoteIDs ?? []).isEmpty, (job.verifiedFeedbackNotes ?? [:]).isEmpty,
              (job.verifiedFeedbackDigests ?? [:]).isEmpty, hasOnlyPipelineEvents(job, request: request),
              job.key.work.host == prior.host, job.key.work.projectID == prior.projectID,
              job.key.work.iid == prior.mergeRequestIID,
              request.projectID == prior.projectID, request.iid == prior.mergeRequestIID,
              request.isOwned(by: job.key.username, includingAssignee: job.dependsOnAssignment),
              request.webURL.isGitLabMergeRequest(host: prior.host, iid: prior.mergeRequestIID),
              let expected = job.expectedHeadSHA, !expected.isEmpty, EvidenceContext.sameHead(expected, request.sha),
              let pipeline = request.headPipeline, let id = pipeline.id, id > 0,
              pipeline.projectID == nil || pipeline.projectID == request.projectID else { return false }
        if id == prior.pipelineID {
            return clearsFailure(pipeline.status)
        }
        guard id > prior.pipelineID else { return false }
        return clearsFailure(pipeline.status) || [.failed, .canceled, .skipped].contains(pipeline.status)
    }
}
