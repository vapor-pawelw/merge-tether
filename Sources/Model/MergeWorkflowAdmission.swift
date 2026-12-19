import Foundation

enum MergeWorkflowActivityState: String, Codable {
    case preview, notified, awaitingPipelineHandoff, alreadyRegistered, queued, running, waitingForAssistant, completed, failed, skipped
}

struct MergeWorkflowReadFailure: Codable, Sendable {
    let date: Date
    let configuration: AutomationSettings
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
    /// Absent in older journals. Only an explicit read checkpoint can restart an in-flight
    /// admission without a prepared review identity. A worker link always takes precedence.
    enum Phase: String, Codable { case ready, reading, dispatching }
    var phase: Phase? = nil
    var isReadOnlyFailure: Bool { readOnlyFailure != nil }

    var work: AssistantAutomationRunner.MergeRequestWork {
        .init(host: host, projectID: event.mergeRequest.projectID, iid: event.mergeRequest.iid)
    }

    var pipelineKey: ExistingPipelineWorkDetector.Key? {
        guard let id = event.pipelineID else { return nil }
        return .init(host: host, projectID: work.projectID, mergeRequestIID: work.iid, pipelineID: id)
    }

    func matches(_ other: Self) -> Bool {
        id == other.id && host == other.host && user == other.user
            && createdAt == other.createdAt && assistantJobID == other.assistantJobID
    }

    /// A merged parent remains merged. Its former child can move to a different
    /// stack while waiting for capacity, a provider or an application restart.
    func stillApplies(to current: GitLabMergeRequest) -> Bool {
        switch event.kind {
        case .stackDependencyMerged:
            return MergeRequestDependencySummary.Context(event.mergeRequest) == .init(current)
        case .newDiscussion where event.noteIDs.isEmpty && event.mergeRequest.detailedMergeStatus == .requestedChanges:
            return current.detailedMergeStatus == .requestedChanges
        default:
            return true
        }
    }

    /// Keep a positive proof of safe resumption separate from how progress is displayed.
    var canRestartBeforeDispatch: Bool {
        guard assistantJobID == nil, phase != .dispatching else { return false }
        // In-flight reviews always have a prepared job ID. Only the journal's
        // review reconciliation may recover them, even if a phase was copied.
        if state == .running {
            return phase == .reading && event.kind != .reviewUpdate && event.kind != .reviewWaiting
        }
        guard state == .queued else { return false }
        if waitingForCodingAssistant == true { return true }
        switch event.kind {
        case .reviewUpdate, .newDiscussion, .stackDependencyMerged: return true
        case .blockerChange: return event.blockerDiagnosis != nil
        case .pipelineFailure: return phase == .ready || phase == .reading
        case .reviewWaiting: return false
        }
    }

    mutating func enqueue() {
        state = .queued
        phase = .ready
    }

    mutating func beginReading(reviewID: UUID?) {
        state = .running
        phase = .reading
        deferredForWorker = nil
        deferredForCapacity = nil
        waitingForCodingAssistant = nil
        preparedReviewJobID = reviewID
    }

    mutating func finishAdmission(_ result: MergeWorkflowActivityState) {
        state = result
        // An interrupted dispatch must not enter the legacy skipped-CI recovery path.
        if result != .skipped || phase != .dispatching { phase = nil }
        deferredForWorker = nil
        deferredForCapacity = nil
        waitingForCodingAssistant = nil
        preparedReviewJobID = nil
        if readOnlyFailure != nil {
            readOnlyFailure = nil
            summary = nil
        }
    }
}
