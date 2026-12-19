import Foundation

/// A decision from live evidence. None of these reads takes ownership, starts
/// an agent or issues a write. The caller must checkpoint before applying it.
enum PipelineAdmission {
    case diagnose
    case refresh(StalePipelineTarget)
    case assessClaim(targetSHA: String)
    case diagnoseAfterRetry(ExistingPipelineWorkDetector.FailedJobs)

    @MainActor
    static func verify(
        _ entry: MergeWorkflowActivityEntry, request: GitLabMergeRequest, glab: GlabService,
        afterRetry: ExistingPipelineWorkDetector.FailedJobs?, mayRefresh: Bool
    ) async throws -> Self {
        if let stale = try await glab.staleFailedPipelineTarget(for: request, host: entry.host, expectedUser: entry.user) {
            guard mayRefresh, entry.pipelineClaimAssessment == nil, afterRetry == nil else {
                throw GitLabPipelineEvidenceError.staleTarget(stale)
            }
            return .refresh(stale)
        }
        if entry.pipelineClaimAssessment != nil {
            guard let project = request.targetProjectID else { throw CancellationError() }
            let target = try await glab.fetchBranchHeadSHA(projectID: project, branch: request.targetBranch, host: entry.host)
            return .assessClaim(targetSHA: target)
        }
        if let afterRetry {
            guard try await glab.matchesFailedJobs(afterRetry.jobIDs, pipelineID: afterRetry.pipelineID,
                projectID: afterRetry.pipelineProjectID, host: entry.host) else { throw CancellationError() }
            return .diagnoseAfterRetry(afterRetry)
        }
        return .diagnose
    }
}

extension GlabService {
    func matchesFailedJobs(_ expected: [Int], pipelineID: Int, projectID: Int, host: String) async throws -> Bool {
        let jobs = try await fetchPipelineFailedJobs(projectID: projectID, pipelineID: pipelineID, host: host)
        return GitLabPipelineJob.blockingFailureIDs(jobs) == expected
    }

    func mergeWorkflowEvidence(
        projectID: Int, iid: Int, host: String, noteIDs: [Int] = [], jobID: Int? = nil
    ) async -> String {
        async let changes = try? api.diffExcerpt(projectID: projectID, iid: iid, host: host)
        async let discussions: [GitLabMergeRequestDiscussion]? = noteIDs.isEmpty ? nil
            : try? fetchMergeRequestDiscussions(projectID: projectID, iid: iid, host: host)
        let (diffs, threads) = await (changes, discussions)
        let snippets = (diffs ?? []).map { "\($0.newPath)\n\($0.diff?.prefix(1600) ?? "")" }
        let notes = GitLabMergeRequestDiscussion.activeForReview(threads ?? []).flatMap(\.notes).compactMap { note -> String? in
            guard let id = note.id, noteIDs.contains(id), note.system == false, let body = note.body else { return nil }
            return "Note \(id): \(body.prefix(900))"
        }

        var evidence = ["Evidence is bounded to the first ten changed files and excerpts from selected discussion notes."]
        if !noteIDs.isEmpty {
            evidence += ["Selected discussion notes:", notes.isEmpty ? "Requested notes unavailable." : notes.joined(separator: "\n")]
        }
        evidence += ["Diff excerpts:", snippets.isEmpty ? "Diff evidence unavailable." : snippets.joined(separator: "\n")]
        if let jobID {
            evidence.append("\(provider.name) CI job ID: \(jobID). Job logs were excluded. Use the supplied evidence to distinguish a hypothesis from a verified cause.")
        }
        return String(Self.redactWorkflowEvidence(evidence.joined(separator: "\n")).prefix(22_000))
    }

    nonisolated static func redactWorkflowEvidence(_ input: String) -> String {
        let tokenPattern = #"(?i)\b(?:gh[pousr]_|github_pat_|glpat-|gloas-|glrt-|glcbt-|sk-[A-Za-z0-9_-]*-)[A-Za-z0-9_-]{8,}\b"#
        let valuePattern = #"(?im)(\b(?:authorization|password|secret|[a-z0-9_]*token|[a-z0-9_]*api_key)\s*[:=]\s*)[^\r\n]+"#
        let privateKeyPattern = #"(?s)-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(?:-----END [A-Z ]*PRIVATE KEY-----|\z)"#
        return input
            .replacingOccurrences(of: tokenPattern, with: "[redacted]", options: .regularExpression)
            .replacingOccurrences(of: valuePattern, with: "$1[redacted]", options: .regularExpression)
            .replacingOccurrences(of: privateKeyPattern, with: "[redacted private key]", options: .regularExpression)
    }

}

extension GitLabProvider {
    func retryVerifiedInfrastructureJob(
        _ jobID: Int, pipelineID: Int, projectID: Int, host: String,
        beforeRetry: @MainActor () async throws -> Void = {},
        shouldProceed: @escaping @MainActor @Sendable () -> Bool
    ) async throws {
        struct Job: Decodable {
            struct Pipeline: Decodable { let id: Int }
            let id: Int
            let status: GitLabPipelineStatus
            let allow_failure: Bool?
            let failure_reason: String?
            let pipeline: Pipeline
        }

        let path = "/projects/\(projectID)/jobs/\(jobID)"
        let job: Job = try await ReadOnlyAssessmentRetry.transient(isCurrent: shouldProceed) {
            try await self.mergeRequestAPI(path, host: host)
        }
        guard job.id == jobID, job.pipeline.id == pipelineID, job.status == .failed,
              job.failure_reason == "runner_system_failure", job.allow_failure == false,
              shouldProceed()
        else { throw CancellationError() }
        try await beforeRetry()
        guard shouldProceed() else { throw CancellationError() }
        struct Replacement: Decodable {
            let id: Int
            let pipeline: Job.Pipeline?
        }
        let replacement: Replacement = try await mergeRequestWriteAPI("\(path)/retry", host: host,
            arguments: ["--method", "POST"], shouldProceed: shouldProceed)
        guard replacement.id > 0, replacement.id != jobID,
              replacement.pipeline.map({ $0.id == pipelineID }) != false else {
            throw GlabError.decoding("GitLab did not confirm a replacement for the retried job")
        }
    }
}
