import CryptoKit
import Foundation
import MergeTetherRemote

extension GitHubProvider {

    func markReady(_ current: ChangeRequest, host: String, shouldProceed: @escaping CodeHostAuthorization) async throws {
        guard let id = current.github?.nodeID, current.isOpen, current.isDraft else { throw CancellationError() }
        let response = try await mutate("markPullRequestReadyForReview", input: ["pullRequestId": id], host: host,
            returning: "record:pullRequest { id }", preflight: {
                let latest = try await pull(current.projectID, current.iid, host)
                guard latest.isOpen, latest.isDraft, sameChange(latest, current) else { throw CancellationError() }
            }, shouldProceed: shouldProceed)
        guard response?.id == id else { throw CodeHostError.decoding("GitHub did not confirm the PR identity") }
    }

    func fetchMergeActionPolicy(projectID: Int, host: String,
        request: ChangeRequest?) async throws -> MergeActionPolicy {
        guard let request, request.projectID == projectID, request.webURL.host == host,
              let facts = request.github else { throw CancellationError() }
        let waitsForChecks = request.isReadyForMergeSubmission(.enqueue) && !request.isReadyForMergeSubmission(.mergeNow)
        let action: MergeSubmissionAction?
        if facts.queueEnabled { action = .enqueue }
        else if facts.mergeMethod == nil { action = nil }
        else if waitsForChecks { action = facts.autoMergeAllowed ? .enqueue : nil }
        else { action = .mergeNow }
        return .init(action: action, requiresResolvedDiscussions: facts.requiresResolution ?? false, usesMergeTrain: facts.queueEnabled)
    }

    func projectRequiresResolvedDiscussions(projectID: Int, host: String) async throws -> Bool {
        struct Response: Decodable {
            struct Repo: Decodable { let defaultBranchRef: Pull.Base }
            let viewer: Viewer
            let node: Repo
        }
        let repo = try await repository(projectID, host)
        let response: Response = try await query("""
            query BranchPolicy($repo:ID!) {
              viewer { databaseId login }
              node(id:$repo) { ... on Repository { defaultBranchRef { refUpdateRule { requiresConversationResolution } } } }
            }
            """, host: host, fields: ["repo": repo.node_id])
        try validateViewer(response.viewer)
        return response.node.defaultBranchRef.refUpdateRule?.requiresConversationResolution ?? false
    }

    func observedMergeSubmission(_ request: ChangeRequest, action: MergeSubmissionAction, host: String,
        usesMergeTrain: Bool) async throws -> MergeSubmissionState {
        guard request.webURL.host == host, let facts = request.github else { throw CancellationError() }
        if request.state == .merged { return .merged }
        guard request.isOpen else { return .changed }
        if facts.inQueue { return .inTrain }
        return request.hasQueuedMerge ? .queued : .none
    }

    func submitMerge(_ current: ChangeRequest, headSHA: String, host: String, action: MergeSubmissionAction,
        expectedPolicy: MergeActionPolicy?, beforeWrite: @MainActor () throws -> Void,
        shouldProceed permitsWrite: @escaping CodeHostAuthorization) async throws -> MergeSubmissionState {
        guard let info = current.github, current.sha == headSHA, current.isReadyForMergeSubmission(action),
              !current.hasQueuedMerge, current.webURL.host == host, permitsWrite() else { throw CancellationError() }
        let policy = try await fetchMergeActionPolicy(projectID: current.projectID, host: host, request: current)
        guard policy.action == action, expectedPolicy == nil || expectedPolicy == policy else { throw CancellationError() }
        let preflight: @MainActor () async throws -> Void = {
            let latest = try await pull(current.projectID, current.iid, host)
            guard sameChange(latest, current), latest.isReadyForMergeSubmission(action), !latest.hasQueuedMerge,
                  latest.github?.mergeMethod == info.mergeMethod,
                  latest.headPipeline?.id == current.headPipeline?.id, latest.headPipeline?.status == current.headPipeline?.status,
                  latest.github?.reviewDecision == info.reviewDecision,
                  try await fetchMergeActionPolicy(projectID: current.projectID, host: host, request: latest) == policy
            else { throw CancellationError() }
        }
        var input = ["pullRequestId": info.nodeID, "expectedHeadOid": headSHA]
        if info.queueEnabled {
            try await mutate("enqueuePullRequest", input: input, host: host, preflight: preflight,
                beforeWrite: beforeWrite, shouldProceed: permitsWrite)
        } else {
            guard let method = info.mergeMethod else { throw CancellationError() }
            input["mergeMethod"] = method
            let operation = action == .enqueue ? "enablePullRequestAutoMerge" : "mergePullRequest"
            let record = try await mutate(operation, input: input, host: host,
                returning: "record:pullRequest { id state }", preflight: preflight,
                beforeWrite: beforeWrite, shouldProceed: permitsWrite)
            guard record?.id == info.nodeID else { throw CodeHostError.decoding("GitHub did not confirm the PR identity") }
        }
        let after = try await pull(current.projectID, current.iid, host)
        guard after.sha == headSHA, after.github?.nodeID == info.nodeID, after.targetBranch == current.targetBranch else {
            return .changed
        }
        let observed = try await observedMergeSubmission(after, action: action, host: host, usesMergeTrain: policy.usesMergeTrain)
        return observed == .none ? .uncertain : observed
    }

    func fetchActiveMergeTrainIIDs(projectID: Int, host: String) async throws -> Set<Int> {
        try await Set(repositoryPulls(projectID, host: host).filter { $0.github?.inQueue == true }.map(\.iid))
    }

    func fetchMergeTrainPreparation(_ request: ChangeRequest,
        host: String) async throws -> MergeTrainPreparationObservation {
        // GitHub reports merge queue membership on the PR. It has no GitLab train-removal note.
        .init(latestNoteID: 0, conflict: nil)
    }

    func verifyFailedTrainPipeline(_ receipt: MergeSubmissionReceipt, replacement: ChangeRequest, activeQueue: Bool,
        host: String) async throws -> Set<Int>? {
        // Never infer a train failure or authorize a replacement push from a queue departure.
        nil
    }

    func verifyReplacementPipeline(for request: ChangeRequest, host: String) async throws -> ChangeRequest.Pipeline {
        try await verifiedPipeline(for: request, host: host, expectedStatus: .success, expectedUser: nil)
    }

    func verifiedPipeline(for request: ChangeRequest, host: String, expectedStatus: PipelineStatus,
        expectedUser: CodeHostUser?) async throws -> ChangeRequest.Pipeline {
        let revision = service.accountRevision
        let user = try await checkedUser(host: host)
        guard expectedUser == nil || expectedUser == user, request.isOpen, let source = request.sourceProjectID,
              let sha = request.sha, CodeHostService.isFullGitSHA(sha), let pipeline = request.headPipeline,
              let id = pipeline.id, pipeline.status == expectedStatus, pipeline.projectID == request.projectID,
              pipeline.sha == sha, pipeline.ref == request.sourceBranch, request.github != nil else { throw CancellationError() }
        let branch = try await fetchBranchHeadSHA(projectID: source, branch: request.sourceBranch, host: host)
        let live = try await pull(request.projectID, request.iid, host)
        guard branch == sha, live.isOpen, live.sha == sha, live.evidenceTarget == request.evidenceTarget,
              live.author.id == request.author.id, live.webURL == request.webURL,
              live.sourceProjectID == source, live.sourceBranch == request.sourceBranch,
              service.owns(live, userID: user.id) == service.owns(request, userID: user.id),
              let checks = live.headPipeline, checks.id == id, checks.status == expectedStatus, checks.sha == sha,
              checks.projectID == request.projectID, service.accountRevision == revision, !Task.isCancelled else {
            throw CancellationError()
        }
        return checks
    }
}
