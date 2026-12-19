import Foundation

struct PipelineRefreshAttempt: Codable, Hashable {
    var target: MRAutomationScope.Target
    let userID: Int
    let oldPipelineID: Int
    let sourceProjectID: Int
    let sourceBranch: String
    let sourceSHA: String
    let targetProjectID: Int
    let targetBranch: String
    let targetSHA: String
    var createdPipelineID: Int? = nil

    var evidenceContext: EvidenceContext { .init(head: sourceSHA, targetHead: targetSHA) }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.target == rhs.target && lhs.userID == rhs.userID && lhs.oldPipelineID == rhs.oldPipelineID
            && lhs.sourceProjectID == rhs.sourceProjectID && lhs.sourceBranch == rhs.sourceBranch
            && lhs.targetProjectID == rhs.targetProjectID && lhs.targetBranch == rhs.targetBranch
            && lhs.evidenceContext.binds(to: rhs.evidenceContext, policy: .sourceAndTargetHeads)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(target)
        hasher.combine(userID)
        hasher.combine(oldPipelineID)
        hasher.combine(sourceProjectID)
        hasher.combine(sourceBranch)
        hasher.combine(sourceSHA)
        hasher.combine(targetProjectID)
        hasher.combine(targetBranch)
        hasher.combine(targetSHA)
    }
}

enum PipelineRefreshError: LocalizedError {
    case alreadyAttempted, ownershipReserved, unconfirmedResponse, persistenceUnavailable

    var errorDescription: String? {
        switch self {
        case .alreadyAttempted: String(localized: .PipelineAutomation.pipelineRefreshAlreadyAttempted)
        case .ownershipReserved: String(localized: .PipelineAutomation.pipelineRefreshOwnershipReserved)
        case .unconfirmedResponse: String(localized: .PipelineAutomation.pipelineRefreshUnconfirmedResponse)
        case .persistenceUnavailable: String(localized: .PipelineAutomation.pipelineRefreshPersistenceUnavailable)
        }
    }
}

extension GlabService {
    func staleFailedPipelineTarget(
        for request: GitLabMergeRequest, host: String, expectedUser: GitLabAuthenticatedUser
    ) async throws -> StalePipelineTarget? {
        do {
            _ = try await verifiedFailedPipeline(for: request, host: host, expectedUser: expectedUser)
            return nil
        } catch GitLabPipelineEvidenceError.staleTarget(let proof) { return proof }
    }

    /// Refreshing CI is separate from repeating an earlier code worker. The
    /// durable attempt is written before POST, including when its reply is lost.
    func refreshStaleFailedPipeline(
        _ proof: StalePipelineTarget, for request: GitLabMergeRequest, host: String,
        expectedUser: GitLabAuthenticatedUser,
        settings: SettingsManager, detector: ExistingPipelineWorkDetector = .init(),
        shouldProceed: @escaping @MainActor @Sendable () -> Bool
    ) async throws {
        let configuration = settings.automation
        let target = MRAutomationScope.Target.mergeRequest(host: host, username: expectedUser.username,
                                             projectID: request.projectID, iid: request.iid)
        let permitted: @MainActor @Sendable () -> Bool = {
            settings.automaticPublicWritesAllowed && configuration == settings.automation && configuration.autoClaimPipelineFailures
                && configuration.workflowRules[.pipelineFailure].mode == .assistant
                && configuration.workflowRules[.pipelineFailure].includes(request)
                && configuration.scope.permits(request, host: host, username: expectedUser.username)
                && configuration.scope.permits(proof.request, host: host, username: expectedUser.username)
                && !settings.ignoredMergeRequests.contains(target)
                && settings.owns(proof.request, userID: expectedUser.id) && request.hasConflicts == false
                && self.resolvedHost == host && self.currentUsername == expectedUser.username
                && EvidenceContext.sameAccountRevision(proof.accountRevision, self.accountRevision) && shouldProceed()
        }
        guard permitted(), let oldID = proof.pipeline.id, let sourceProject = request.sourceProjectID,
              let source = request.sha, let targetProject = request.targetProjectID else { throw CancellationError() }
        let attempt = PipelineRefreshAttempt(target: target, userID: expectedUser.id, oldPipelineID: oldID,
            sourceProjectID: sourceProject, sourceBranch: request.sourceBranch, sourceSHA: source,
            targetProjectID: targetProject, targetBranch: request.targetBranch, targetSHA: proof.targetHeadSHA)
        if let existing = settings.pipelineRefreshAttempts.first(where: { $0 == attempt }) {
            guard existing.createdPipelineID != nil else { throw PipelineRefreshError.alreadyAttempted }
            return
        }
        let key = ExistingPipelineWorkDetector.Key(host: host, projectID: request.projectID,
                                                  mergeRequestIID: request.iid, pipelineID: oldID)
        guard let reservation = try detector.registerRun(for: key, explicitRetry: true) else {
            throw PipelineRefreshError.ownershipReserved
        }
        defer { try? detector.finishHandoff(for: reservation) }
        let ownsClaim: @MainActor @Sendable () -> Bool = {
            permitted() && detector.ownsExclusiveReservation(for: reservation)
        }

        // Recheck after acquiring the lease; another route may have refreshed
        // the MR while the first evidence snapshot was being read.
        do {
            _ = try await ReadOnlyAssessmentRetry.transient(isCurrent: ownsClaim) {
                try await self.verifiedFailedPipeline(for: request, host: host, expectedUser: expectedUser)
            }
            throw CancellationError()
        } catch GitLabPipelineEvidenceError.staleTarget(let latest) {
            guard EvidenceContext.sameHead(proof.targetHeadSHA, latest.targetHeadSHA), latest.user == proof.user,
                  settings.owns(latest.request, userID: expectedUser.id),
                  configuration.scope.permits(latest.request, host: host, username: expectedUser.username)
            else { throw CancellationError() }
        }
        guard ownsClaim(), !settings.pipelineRefreshAttempts.contains(attempt) else { throw CancellationError() }
        guard settings.savePipelineRefreshAttempt(attempt) else { throw PipelineRefreshError.persistenceUnavailable }
        guard ownsClaim() else { throw CancellationError() }
        let id = try await api.createReplacementPipeline(attempt, host: host, shouldProceed: ownsClaim)
        let user = try await fetchAuthenticatedUser(host: host, expectedUsername: expectedUser.username)
        let current = try await fetchMergeRequest(projectID: request.projectID, iid: request.iid, host: host)
        let sourceHead = try await fetchBranchHeadSHA(projectID: sourceProject, branch: request.sourceBranch, host: host)
        let targetHead = try await fetchBranchHeadSHA(projectID: targetProject, branch: request.targetBranch, host: host)
        guard permitted(), user == expectedUser,
              attempt.evidenceContext.binds(to: .init(head: sourceHead, targetHead: targetHead), policy: .sourceAndTargetHeads),
              current.state == .opened, settings.owns(current, userID: expectedUser.id), EvidenceContext.sameHead(source, current.sha),
              configuration.scope.permits(current, host: host, username: expectedUser.username),
              current.hasConflicts == false,
              current.sourceProjectID == sourceProject, current.sourceBranch == request.sourceBranch,
              current.targetProjectID == targetProject, current.targetBranch == request.targetBranch
        else { throw PipelineRefreshError.unconfirmedResponse }
        var completedAttempt = attempt
        completedAttempt.createdPipelineID = id
        settings.pipelineRefreshAttempts.update(with: completedAttempt)
        settings.save()
    }
}

extension GitLabProvider {
    func createReplacementPipeline(_ attempt: PipelineRefreshAttempt, host: String,
        shouldProceed: @escaping CodeHostAuthorization) async throws -> Int {
        guard let iid = attempt.target.iid, host == attempt.target.host else { throw CancellationError() }
        let targetProject = attempt.targetProjectID
        let source = attempt.sourceSHA
        let created: ChangeRequest.Pipeline = try await mergeRequestWriteAPI(
            "/projects/\(attempt.target.projectID)/merge_requests/\(iid)/pipelines", host: host,
            arguments: ["--method", "POST"], shouldProceed: shouldProceed
        )
        guard let id = created.id, id > 0, id != attempt.oldPipelineID,
              let sha = created.sha, CodeHostService.isFullGitSHA(sha) else { throw PipelineRefreshError.unconfirmedResponse }
        let confirmed: ChangeRequest.Pipeline = try await mergeRequestAPI(
            "/projects/\(targetProject)/pipelines/\(id)", host: host
        )
        if confirmed.ref == "refs/merge-requests/\(iid)/merge" {
            struct Commit: Decodable {
                let id: String
                let parentIDs: [String]
                enum CodingKeys: String, CodingKey { case id; case parentIDs = "parent_ids" }
            }
            let commit: Commit = try await mergeRequestAPI(
                "/projects/\(targetProject)/repository/commits/\(sha)", host: host
            )
            guard EvidenceContext.sameHead(sha, commit.id), commit.parentIDs.count == 2,
                  Set(commit.parentIDs) == Set([source, attempt.targetSHA])
            else { throw PipelineRefreshError.unconfirmedResponse }
        }
        guard confirmed.id == id, confirmed.projectID == targetProject, EvidenceContext.sameHead(sha, confirmed.sha),
              created.projectID == nil || created.projectID == targetProject, created.ref == confirmed.ref,
              confirmed.ref == "refs/merge-requests/\(iid)/merge"
                || (confirmed.ref == "refs/merge-requests/\(iid)/head" && EvidenceContext.sameHead(source, sha))
        else { throw PipelineRefreshError.unconfirmedResponse }
        return id
    }
}
