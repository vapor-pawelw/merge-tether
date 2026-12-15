import Foundation
import MergeTetherRemote

extension GitHubProvider {
    // Only adapters that identified a stale synthetic merge pipeline can replace
    // it. GitHub only exposes commit checks here. Never retry a whole workflow.
    func createReplacementPipeline(_ attempt: PipelineRefreshAttempt, host: String,
        shouldProceed: @escaping CodeHostAuthorization) async throws -> Int {
        throw CancellationError()
    }

    private struct Check: Decodable {
        struct App: Decodable { let slug: String? }
        let id: Int
        let head_sha: String
        let status: String
        let conclusion: String?
        let app: App?
        let url: String
        let details_url: URL?

        /// A check run and an Actions job live in different ID namespaces. Treat
        /// the details link as a hint only and verify the job's reverse link.
        func actionsJob(host: String, repository: String) -> (run: Int, job: Int)? {
            guard let link = details_url, link.scheme == "https", link.host == host,
                  link.user == nil, link.password == nil, link.port == nil,
                  link.query == nil, link.fragment == nil else { return nil }
            let segments = link.pathComponents
            guard segments.count == 8,
                  segments[1] + "/" + segments[2] == repository,
                  segments[3] == "actions", segments[4] == "runs", segments[6] == "job",
                  let run = Int(segments[5]), let job = Int(segments[7]), run > 0, job > 0 else { return nil }
            return (run, job)
        }

        var failure: String? {
            // Only GitHub can mark a check stale. A timeout, invalid workflow or
            // failing script is never enough to authorize an automatic retry.
            if conclusion == "stale", app?.slug == "github-actions" { return "runner_system_failure" }
            return conclusion == "timed_out" ? "job_execution_timeout" : nil
        }
    }

    private struct Status: Decodable {
        let id: Int
        let state: String
        let context: String
    }

    private func failedChecks(_ project: Int, _ pipeline: Int, _ host: String) async throws -> ([Check], [Status]) {
        struct Checks: Decodable { let total_count: Int; let check_runs: [Check] }
        struct Statuses: Decodable { let total_count: Int; let sha: String; let statuses: [Status] }
        guard let identity = service.githubState.checks[pipeline], identity.projectID == project,
              identity.id == pipeline else { throw CancellationError() }
        let repo = try await repoPath(project, host)
        let path = "\(repo)/commits/\(identity.sha)"
        let checks = try await read("\(path)/check-runs?filter=latest&per_page=100", host: host, format: .pages)
        let pages = try decode([Checks].self, from: checks)
        let runs = pages.flatMap(\.check_runs)
        guard !pages.isEmpty, pages.allSatisfy({ $0.total_count == runs.count }),
              Set(runs.map(\.id)).count == runs.count,
              runs.allSatisfy({ $0.head_sha == identity.sha && $0.id > 0 && $0.id < 1 << 60 }) else {
            throw CodeHostError.decoding("Inconsistent GitHub checks")
        }
        let statuses = try await read("\(path)/status?per_page=100", host: host, format: .pages)
        let combined = try decode([Statuses].self, from: statuses)
        let contexts = combined.flatMap(\.statuses)
        guard !combined.isEmpty, combined.allSatisfy({ $0.total_count == contexts.count && $0.sha == identity.sha }),
              Set(contexts.map(\.context)).count == contexts.count else { throw CodeHostError.decoding("Incomplete GitHub statuses") }
        let failures = runs.filter { run in
            run.status == "completed" && !["success", "neutral", "skipped"].contains(run.conclusion ?? "")
        }
        return (failures, contexts.filter { $0.state == "failure" || $0.state == "error" })
    }

    func fetchPipelineFailedJobs(projectID: Int, pipelineID: Int, host: String) async throws -> [PipelineJob] {
        let (runs, statuses) = try await failedChecks(projectID, pipelineID, host)
        var failures = runs.map { run in
            PipelineJob(id: run.id, status: .failed, allowFailure: false, failureReason: run.failure)
        }
        // A commit status is a different namespace. It can block a merge but cannot be rerun as an Actions job.
        for status in statuses {
            guard status.id > 0, status.id < 1 << 60 else { throw CodeHostError.decoding("Invalid GitHub status ID") }
            failures.append(.init(id: (1 << 60) | status.id, status: .failed, allowFailure: false, failureReason: nil))
        }
        return failures
    }

    func retryVerifiedInfrastructureJob(_ jobID: Int, pipelineID: Int, projectID: Int, host: String,
        beforeRetry: @MainActor () async throws -> Void, shouldProceed: @escaping CodeHostAuthorization) async throws {
        struct Job: Decodable {
            let id: Int
            let run_id: Int
            let head_sha: String
            let check_run_url: String
            let status: String
            let conclusion: String?
        }
        guard shouldProceed(), let identity = service.githubState.checks[pipelineID], identity.projectID == projectID,
              let userID = service.authenticatedUserID else { throw CancellationError() }
        let live = try await pull(projectID, identity.iid, host)
        guard live.isOpen, service.owns(live, userID: userID), live.sha == identity.sha,
              live.headPipeline?.id == pipelineID, live.headPipeline?.status == .failed else { throw CancellationError() }
        let (checks, statuses) = try await failedChecks(projectID, pipelineID, host)
        guard statuses.isEmpty, checks.count == 1, let check = checks.first, check.id == jobID,
              check.failure == "runner_system_failure", shouldProceed() else { throw CancellationError() }
        let repo = try await repository(projectID, host, fresh: true)
        guard let target = check.actionsJob(host: host, repository: repo.full_name) else { throw CancellationError() }
        let path = "repos/\(repo.full_name)/actions/jobs/\(target.job)"
        let job: Job = try await get(path, host: host)
        guard job.id == target.job, job.run_id == target.run, job.check_run_url == check.url,
              job.head_sha == identity.sha, job.status == "completed",
              job.conclusion == check.conclusion, shouldProceed() else { throw CancellationError() }
        try await beforeRetry()
        _ = try await write(path + "/rerun", host: host, preflight: {
            let latest = try await pull(projectID, identity.iid, host)
            guard latest.isOpen, sameChange(live, latest), latest.headPipeline?.id == pipelineID,
                  latest.headPipeline?.status == .failed else { throw CancellationError() }
            let (current, other) = try await failedChecks(projectID, pipelineID, host)
            guard other.isEmpty, current.count == 1, let remaining = current.first,
                  remaining.id == jobID, remaining.url == check.url, remaining.details_url == check.details_url,
                  remaining.failure == "runner_system_failure" else { throw CancellationError() }
        }, shouldProceed: shouldProceed)
    }
}
