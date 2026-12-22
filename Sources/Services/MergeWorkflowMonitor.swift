import Foundation

@MainActor
final class MergeWorkflowMonitor {
    private struct Account: Codable, Hashable {
        let host: String
        let userID: Int
    }

    private struct Baselines: Codable, Equatable {
        var authored: [String: Snapshot] = [:]
        var reviews: [String: ReviewCheckpoint] = [:]
        var mergedReviews: Set<String>? = nil
    }

    private struct Snapshot: Codable, Equatable {
        var projectPath: String?
        var failedPipelineIDs: Set<Int>?
        var reportedPipelineFailures: [String: Set<String>]?
        var discussionNoteIDs: Set<Int>?
        var changesRequested: Bool?
        var blocker: BlockerCheckpoint?
        var parent: StackParent?
        var reportedParents: Set<String> = []
        var overdueAssignments: Set<String>?

        mutating func retain(_ enabled: Set<MergeWorkflowTrigger>) {
            if !enabled.contains(.pipelineFailure) {
                failedPipelineIDs = nil
                reportedPipelineFailures = nil
            }
            if !enabled.contains(.newDiscussion) {
                discussionNoteIDs = nil
                changesRequested = nil
            }
            if !enabled.contains(.blockerChange) { blocker = nil }
            if !enabled.contains(.stackDependencyMerged) {
                parent = nil
                reportedParents = []
            }
            if !enabled.contains(.reviewWaiting) { overdueAssignments = nil }
        }
    }

    private struct ReviewCheckpoint: Codable, Equatable {
        var head: String
        var hasReviewed: Bool
        var projectPath: String?
        var reportedHeads: Set<String> = []
        var reportedHeadVerdicts: [String: String]? = nil
        var seenAuthorReplies: Set<Int>? = nil
        var reportedEvidenceContexts: Set<String>? = nil
        var reviewWasCovered: Bool? = nil
        var reviewCoverageEpoch: Int? = nil
        var lastObservedVerdictDigest: String? = nil
        /// The head, MR diff content and discussion text your last covering verdict assessed.
        var reviewedHead: String? = nil
        // Legacy reviewedDiffDigest values were saved without confirming the head after the diff read.
        var reviewedDiff: ReviewDiffSnapshot? = nil
        /// A personal approval may have no corresponding assistant verdict.
        var approvedDiff: ReviewDiffSnapshot? = nil
        var reviewedNoteRevisions: [Int: String]? = nil
        var additionalTimelineRevisions: [Int: String]? = nil
        /// Keep watching an equivalent or still-unverified head for later comments,
        /// description edits and retargets. This is never a review or approval.
        var replay: Replay? = nil
    }

    private struct Replay: Codable, Equatable {
        let head: String
        let targetBranch: String
        let targetProjectID: Int?
        let base: String?
    }

    private struct BlockerCheckpoint: Codable, Equatable {
        var status: GitLabDetailedMergeStatus?
        var inTrain: Bool?
        var revision = 0
    }

    private struct StackParent: Codable, Equatable {
        let projectID: Int
        let iid: Int
        let sourceBranch: String
        let targetBranch: String

        init(_ request: GitLabMergeRequest) {
            projectID = request.projectID
            iid = request.iid
            sourceBranch = request.sourceBranch
            targetBranch = request.targetBranch
        }

        var key: String { "\(projectID)!\(iid)" }
    }

    private struct Observation {
        let glab: GlabService
        let account: Account
        let request: GitLabMergeRequest

        func event(
            _ kind: MergeWorkflowTrigger, token: String, context: String,
            pipelineProjectID: Int? = nil, pipelineID: Int? = nil, jobID: Int? = nil,
            isInfrastructureFailure: Bool = false, noteIDs: [Int] = [], failedPipelineJobIDs: [Int]? = nil,
            reviewUpdateReasons: [ReviewLaunchReason]? = nil, reviewCheck: ReviewChangeCheck? = nil
        ) -> MergeWorkflowEvent {
            MergeWorkflowEvent(
                kind: kind, mergeRequest: request,
                identity: "\(account.host)|\(account.userID)|\(kind.rawValue)|\(request.projectID)!\(request.iid)|\(token)",
                context: context, pipelineProjectID: pipelineProjectID, pipelineID: pipelineID, jobID: jobID,
                isInfrastructureFailure: isInfrastructureFailure, noteIDs: noteIDs, failedPipelineJobIDs: failedPipelineJobIDs,
                reviewUpdateReasons: reviewUpdateReasons, reviewCheck: reviewCheck
            )
        }
    }

    private static let storageKey = "automation.mergeWorkflowBaselines.v1"
    private let persistenceStore: DurableSettingsStore
    private let verdictDirectory: URL
    private var baselines: [Account: Baselines]
    private var baselineFingerprint: Data?
    private var isPolling = false

    init(defaults: UserDefaults = .standard, verdictDirectory: URL = ReviewVerdictStore.directory,
         persistenceStore: DurableSettingsStore? = nil) {
        let store = persistenceStore ?? DurableSettingsStore(defaults: defaults)
        self.persistenceStore = store
        self.verdictDirectory = verdictDirectory
        baselines = store.load(Self.storageKey, fallback: [:])
        baselineFingerprint = store.savedFingerprint(forKey: Self.storageKey)
    }

    /// Provider monitors share the store. A suspended poll must preserve other
    /// accounts' checkpoints, including those committed after this scan started.
    private func refreshBaselines() {
        let current = persistenceStore.savedFingerprint(forKey: Self.storageKey)
        guard baselineFingerprint != current else { return }
        baselines = persistenceStore.load(Self.storageKey, fallback: [:])
        baselineFingerprint = current
    }

    func poll(
        glab: GlabService, host: String, user: GitLabAuthenticatedUser,
        authored: [GitLabMergeRequest], enabled: Set<MergeWorkflowTrigger>,
        reviewSLA: TimeInterval, now: Date = Date(),
        trackedReviews: Set<AssistantAutomationRunner.MergeRequestWork> = [],
        automationScope: MRAutomationScope = .init(),
        reviewHistory: [AssistantAutomationRunner.Handoff] = [],
        pendingReviewChecks: [MergeWorkflowEvent] = [],
        approvalBaselines: [MRAutomationScope.Target: ReviewApprovalBaseline] = [:],
        isCurrent: @MainActor () -> Bool = { true },
        storeAdmissions: @MainActor ([MergeWorkflowEvent]) -> Bool
    ) async {
        let boardFilter = glab.boardFilter
        guard !isPolling, !Task.isCancelled, isCurrent(), !boardFilter.isEmpty else { return }
        refreshBaselines()
        guard persistenceStore.failures[Self.storageKey] == nil else {
            persistenceStore.preserveCorruptValues()
            persistenceStore.recordFailure(Self.storageKey)
            return
        }
        let accountRevision = glab.accountRevision
        isPolling = true
        defer { isPolling = false }

        let account = Account(host: GitLabAccountIdentity.normalize(host), userID: user.id)
        let owned = authored.filter {
            $0.state == .opened && boardFilter.includes($0.webURL) && glab.owns($0, userID: user.id)
                && $0.webURL.isGitLabMergeRequest(host: host, iid: $0.iid)
        }
        let eligibleOwned = owned.filter { automationScope.permits($0, host: host, username: user.username) }
        let prior = baselines[account] ?? Baselines()
        var next = prior
        let ownedKeys = Set(owned.map(Self.key))
        // A partial listing says nothing about projects outside the selection.
        // Retain legacy checkpoints with no known path until a complete listing.
        next.authored = next.authored.filter { key, snapshot in
            ownedKeys.contains(key) || !boardFilter.includes(path: snapshot.projectPath ?? "")
        }

        var events: [MergeWorkflowEvent] = []
        var activeTrains: [Int: Set<Int>] = [:]
        if enabled.contains(.blockerChange) {
            for project in Set(eligibleOwned.map(\.projectID)) {
                activeTrains[project] = try? await glab.fetchActiveMergeTrainIIDs(projectID: project, host: host)
            }
        }
        var defaultBranches: [Int: String] = [:]
        if enabled.contains(.stackDependencyMerged) {
            for project in Set(eligibleOwned.compactMap(\.targetProjectID)) {
                defaultBranches[project] = try? await glab.fetchProjectDefaultBranch(projectID: project, host: host)
            }
        }

        // Paused MRs retain their existing checkpoints without consuming new events.
        for request in eligibleOwned {
            guard !Task.isCancelled else { return }
            let key = Self.key(request)
            var snapshot = next.authored[key] ?? Snapshot()
            snapshot.projectPath = request.webURL.codeHostProjectPath
            snapshot.retain(enabled)
            let observation = Observation(glab: glab, account: account, request: request)
            if enabled.contains(.pipelineFailure),
               let event = await pipelineFailure(observation, snapshot: &snapshot) { events.append(event) }
            if enabled.contains(.newDiscussion),
               let event = await newDiscussion(observation, snapshot: &snapshot) { events.append(event) }
            if enabled.contains(.blockerChange),
               let event = blockerChange(observation, inTrain: activeTrains[request.projectID]?.contains(request.iid),
                                         snapshot: &snapshot) { events.append(event) }
            if enabled.contains(.stackDependencyMerged),
               let event = await stackDependencyMerged(
                   observation, owned: owned, defaultBranch: request.targetProjectID.flatMap { defaultBranches[$0] },
                   snapshot: &snapshot
               ) { events.append(event) }
            if enabled.contains(.reviewWaiting),
               let event = await reviewWaiting(observation, seconds: reviewSLA, now: now,
                                               snapshot: &snapshot) { events.append(event) }
            next.authored[key] = snapshot
        }

        if enabled.contains(.reviewUpdate) {
            events.append(contentsOf: await reviewUpdates(glab: glab, account: account, baselines: &next, tracked: trackedReviews, ownedKeys: ownedKeys,
                automationScope: automationScope, username: user.username, reviewHistory: reviewHistory,
                pendingReviewChecks: pendingReviewChecks, approvalBaselines: approvalBaselines))
        } else {
            next.reviews.removeAll()
        }

        guard !Task.isCancelled, EvidenceContext.sameAccountRevision(accountRevision, glab.accountRevision), isCurrent() else { return }
        refreshBaselines()
        guard persistenceStore.failures[Self.storageKey] == nil, (baselines[account] ?? Baselines()) == prior else { return }
        // Queue before advancing the checkpoint. Replaying a scan is safe because
        // admissions use stable event identities. Never dispatch during this write.
        guard events.isEmpty || storeAdmissions(events), isCurrent() else { return }
        if prior != next {
            var proposed = baselines
            proposed[account] = next
            guard persistenceStore.save(proposed, forKey: Self.storageKey) else { return }
            guard persistenceStore.synchronize() else {
                persistenceStore.recordFailure(Self.storageKey)
                return
            }
            baselines = proposed
            baselineFingerprint = persistenceStore.savedFingerprint(forKey: Self.storageKey)
        }
    }

    private func pipelineFailure(_ observation: Observation, snapshot: inout Snapshot) async -> MergeWorkflowEvent? {
        let request = observation.request
        // The authored list omits head_pipeline. Only the detail response
        // can distinguish an MR without a pipeline from unavailable data.
        guard request.canMerge != nil || request.headPipeline != nil else { return nil }
        guard let pipeline = request.headPipeline, pipeline.status == .failed else {
            if snapshot.failedPipelineIDs == nil { snapshot.failedPipelineIDs = [] }
            return nil
        }
        guard let id = pipeline.id, id > 0, let projectID = pipeline.projectID, projectID > 0 else { return nil }
        guard let jobs = try? await observation.glab.fetchPipelineFailedJobs(
            projectID: projectID, pipelineID: id, host: observation.account.host
        ) else { return nil }

        let blockingIDs = GitLabPipelineJob.blockingFailureIDs(jobs)
        let pipelineKey = "\(projectID)/\(id)"
        let signature = UserAttentionSnapshot.digest(blockingIDs.map(String.init).joined(separator: ","))
        var reported = snapshot.reportedPipelineFailures ?? [:]
        let isFirstObservation = reported[pipelineKey] == nil
        guard !blockingIDs.isEmpty || isFirstObservation,
              reported[pipelineKey, default: []].insert(signature).inserted else { return nil }
        snapshot.reportedPipelineFailures = reported
        // Old checkpoints knew only that the pipeline had already been reported.
        if isFirstObservation, snapshot.failedPipelineIDs?.contains(id) == true { return nil }
        let failed = jobs.filter { $0.status == .failed && $0.id > 0 }
        let hardFailures = failed.filter { $0.allowFailure != true }
        let onlyFailure = hardFailures.count == 1 ? hardFailures.first : nil
        let infrastructure = onlyFailure?.allowFailure == false
            && onlyFailure?.failureReason == "runner_system_failure"
        let visibleReasons: Set<String> = [
            "runner_system_failure", "script_failure", "job_execution_timeout", "stuck_or_timeout_failure",
            "api_failure", "scheduler_failure", "data_integrity_failure", "unknown_failure"
        ]
        let ids = failed.sorted { $0.id < $1.id }.prefix(12).map { job in
            let reason = job.failureReason.flatMap { visibleReasons.contains($0) ? $0 : nil }
            return reason.map { "\(job.id) (\($0))" } ?? String(job.id)
        }.joined(separator: ", ")
        return observation.event(
            .pipelineFailure, token: blockingIDs.isEmpty ? String(id) : "\(id)-\(projectID)-jobs-\(signature)",
            context: "Latest MR pipeline \(id) in project \(projectID) failed. Failed job IDs: \(ids.isEmpty ? "unavailable" : ids).",
            pipelineProjectID: projectID, pipelineID: id, jobID: onlyFailure?.id, isInfrastructureFailure: infrastructure,
            failedPipelineJobIDs: blockingIDs.isEmpty ? nil : blockingIDs
        )
    }

    private func newDiscussion(_ observation: Observation, snapshot: inout Snapshot) async -> MergeWorkflowEvent? {
        let request = observation.request
        guard let discussions = try? await observation.glab.fetchMergeRequestDiscussions(
            projectID: request.projectID, iid: request.iid, host: observation.account.host
        ) else { return nil }
        let ids = Set(GitLabMergeRequestDiscussion.unresolvedFeedback(in: discussions, excluding: observation.account.userID)
            .compactMap(\.id))
        let previous = snapshot.discussionNoteIDs
        snapshot.discussionNoteIDs = (previous ?? []).union(ids)
        let requestedChanges = request.detailedMergeStatus == .requestedChanges
        let requestedNow = requestedChanges && snapshot.changesRequested == false
        if let status = request.detailedMergeStatus, Self.stableMergeStatuses.contains(status) {
            snapshot.changesRequested = requestedChanges
        }
        guard let previous else { return nil }
        let new = ids.subtracting(previous).sorted()
        guard !new.isEmpty || requestedNow else { return nil }
        let list = new.map(String.init).joined(separator: ", ")
        let context = new.isEmpty
            ? "A reviewer requested changes to this MR."
            : "New unresolved review notes. \(observation.glab.provider.name) note IDs: \(list)."
        return observation.event(
            .newDiscussion, token: new.isEmpty ? "changes-\(request.sha ?? "")" : list, context: context, noteIDs: new
        )
    }

    private static let stableMergeStatuses: Set<GitLabDetailedMergeStatus> = [
        .blockedStatus, .ciMustPass, .commitsStatus, .conflict, .discussionsNotResolved,
        .draftStatus, .externalStatusChecks, .jiraAssociationMissing, .mergeable,
        .mergeRequestBlocked, .mergeTime, .needRebase, .notApproved, .requestedChanges,
        .securityPolicyViolations, .statusChecksMustPass, .titleRegex, .lockedPaths, .lockedLfsFiles
    ]

    private func blockerChange(
        _ observation: Observation, inTrain: Bool?, snapshot: inout Snapshot
    ) -> MergeWorkflowEvent? {
        let status = observation.request.detailedMergeStatus.flatMap {
            Self.stableMergeStatuses.contains($0) ? $0 : nil
        }
        let previous = snapshot.blocker ?? BlockerCheckpoint()
        var current = previous
        current.status = status ?? previous.status
        current.inTrain = inTrain ?? previous.inTrain

        var changes: [String] = []
        if let old = previous.status, let status, old != status {
            changes.append("Merge status changed from \(old.rawValue) to \(status.rawValue).")
        }
        let leftMergeTrain = previous.inTrain == true && inTrain == false
        if leftMergeTrain {
            changes.append("The still-open MR left the active merge train.")
        }
        if !changes.isEmpty { current.revision += 1 }
        snapshot.blocker = current
        guard !changes.isEmpty else { return nil }
        var event = observation.event(.blockerChange, token: String(current.revision), context: changes.joined(separator: " "))
        event.leftMergeTrain = leftMergeTrain ? true : nil
        return event
    }

    private func stackDependencyMerged(
        _ observation: Observation, owned: [GitLabMergeRequest], defaultBranch: String?, snapshot: inout Snapshot
    ) async -> MergeWorkflowEvent? {
        let child = observation.request
        if let tracked = snapshot.parent {
            if child.targetBranch != tracked.sourceBranch && child.targetBranch != tracked.targetBranch {
                snapshot.parent = nil
                return nil
            }
            if owned.contains(where: { Self.key($0) == tracked.key }) { return nil }
            guard let parent = try? await observation.glab.fetchMergeRequest(
                projectID: tracked.projectID, iid: tracked.iid, host: observation.account.host
            ) else { return nil }
            guard !parent.isOpen else { return nil }
            snapshot.parent = nil
            guard parent.state == .merged, Self.matchesStackRelationship(parent, child: child, tracked: tracked),
                  snapshot.reportedParents.insert(tracked.key).inserted else { return nil }
            return observation.event(
                .stackDependencyMerged, token: tracked.key,
                context: "Previously tracked stack parent project \(tracked.projectID), \(parent.webURL.requestReference(tracked.iid)), is merged."
            )
        }

        // A release MR whose source is the default branch is unrelated to
        // normal changes targeting that branch unless GitLab links them.
        let mayInferStack = defaultBranch != nil && child.targetBranch != defaultBranch
        let localMatches = mayInferStack ? owned.filter { Self.isOpenStackParent($0, of: child) } : []
        if localMatches.count == 1, let parent = localMatches.first {
            snapshot.parent = StackParent(parent)
        } else if localMatches.isEmpty, let dependencies = try? await observation.glab.fetchMergeRequestDependencies(
            projectID: child.projectID, iid: child.iid, host: observation.account.host
        ) {
            let matches = dependencies.filter { Self.isOpenStackParent($0, of: child) }
            if matches.count == 1, let parent = matches.first { snapshot.parent = StackParent(parent) }
        }
        return nil
    }

    private static func isOpenStackParent(_ parent: GitLabMergeRequest, of child: GitLabMergeRequest) -> Bool {
        parent.isOpen && key(parent) != key(child)
            && parent.sourceProjectID == child.targetProjectID && parent.targetProjectID == child.targetProjectID
            && child.targetProjectID != nil && parent.sourceBranch == child.targetBranch
            && parent.sourceBranch != parent.targetBranch
    }

    private static func matchesStackRelationship(
        _ parent: GitLabMergeRequest, child: GitLabMergeRequest, tracked: StackParent
    ) -> Bool {
        child.targetProjectID != nil && parent.sourceProjectID == child.targetProjectID
            && parent.targetProjectID == child.targetProjectID
            && parent.sourceBranch == tracked.sourceBranch && parent.targetBranch == tracked.targetBranch
    }

    private func reviewWaiting(
        _ observation: Observation, seconds: TimeInterval, now: Date, snapshot: inout Snapshot
    ) async -> MergeWorkflowEvent? {
        let request = observation.request
        guard seconds.isFinite, seconds > 0,
              let reviewers = try? await observation.glab.fetchMergeRequestReviewers(
                projectID: request.projectID, iid: request.iid, host: observation.account.host
              ) else { return nil }
        let overdue = reviewers.compactMap { reviewer -> (key: String, userID: Int)? in
            guard reviewer.state == .unreviewed, reviewer.user.id > 0,
                  reviewer.user.id != observation.account.userID,
                  let raw = reviewer.createdAt, let since = Self.parseDate(raw),
                  now.timeIntervalSince(since) >= seconds else { return nil }
            return ("\(reviewer.user.id)@\(since.timeIntervalSince1970)", reviewer.user.id)
        }
        let prior = snapshot.overdueAssignments
        snapshot.overdueAssignments = (prior ?? []).union(overdue.map(\.key))
        guard let prior else { return nil }
        let new = overdue.filter { !prior.contains($0.key) }
        guard !new.isEmpty else { return nil }
        let userIDs = Set(new.map(\.userID)).sorted().map(String.init).joined(separator: ", ")
        return observation.event(
            .reviewWaiting, token: new.map(\.key).sorted().joined(separator: ","),
            context: "Review wait exceeded the configured threshold. Pending \(observation.glab.provider.name) reviewer IDs: \(userIDs)."
        )
    }

    private func postApprovalUpdate(
        _ listed: GitLabMergeRequest, approval: ReviewApprovalBaseline, checkpoint: inout ReviewCheckpoint,
        discussions: [GitLabMergeRequestDiscussion]?, glab: GlabService, account: Account
    ) async -> MergeWorkflowEvent? {
        let accepted = approval.reviewedTarget
        guard GlabService.isFullGitSHA(accepted.headSHA),
              let request = try? await glab.fetchMergeRequest(projectID: listed.projectID, iid: listed.iid, host: account.host),
              listed.matchesReviewContext(of: request), !glab.owns(request, userID: account.userID),
              let current = ReviewTargetBinding(request), GlabService.isFullGitSHA(current.headSHA) else { return nil }
        let prior = [checkpoint.approvedDiff, checkpoint.reviewedDiff].compactMap { $0 }.first {
            $0.headSHA == accepted.headSHA && $0.baseSHA == accepted.baseSHA && $0.targetBranch == accepted.targetBranch
                && $0.targetProjectID == accepted.targetProjectID && $0.rawDigest != nil
        }
        if approval.covers(request) {
            if prior == nil { checkpoint.approvedDiff = try? await glab.fetchReviewDiffSnapshot(for: request, host: account.host) }
            return nil
        }
        guard current != accepted, approval.postApprovalReview?.covers(request) != true,
              let discussions, let fingerprint = ReviewVerdict.fingerprint(discussions) else { return nil }
        let sameDestination = current.targetBranch == accepted.targetBranch && current.targetProjectID == accepted.targetProjectID
        let sameContext = sameDestination && current.baseSHA == accepted.baseSHA
            && request.semanticContextDigest == approval.semanticContext
        let snapshot = try? await glab.fetchReviewDiffSnapshot(for: request, host: account.host)
        let comparison = prior.flatMap { old in snapshot.map { $0.comparison(with: old) } }
        let screening: ReviewChangeCheck.Approval.Screening
        if sameContext, comparison == .unchanged {
            screening = .identical
        } else if sameDestination, current.headSHA != accepted.headSHA, comparison != .changed,
                  request.semanticContextDigest == approval.semanticContext {
            screening = .replay
        } else {
            screening = .review
        }
        let paths = prior.flatMap { old in snapshot?.changedPaths(since: old) } ?? []
        let check = ReviewChangeCheck(reviewedHead: accepted.headSHA, currentHead: current.headSHA,
            reviewedBase: accepted.baseSHA, currentBase: current.baseSHA, paths: paths, discussionFingerprint: fingerprint,
            approval: .init(approvedAt: approval.approvedAt, target: accepted, screening: screening))
        // A force-push can revisit the same pair of heads. Deduplicate only
        // until the next completed comparison, not for the entire approval.
        let lastCheck = approval.postApprovalReview.map { String($0.checkedAt.timeIntervalSinceReferenceDate) } ?? ""
        let transition = [String(approval.approvedAt.timeIntervalSinceReferenceDate), accepted.headSHA, current.headSHA,
            String(current.targetProjectID), current.targetBranch, current.baseSHA, request.semanticContextFingerprint,
            lastCheck, fingerprint].joined(separator: "|")
        let reason: ReviewLaunchReason = screening == .identical ? .noRelevantChanges
            : current.headSHA == accepted.headSHA ? .targetChanged : .headChanged
        return Observation(glab: glab, account: account, request: request).event(.reviewUpdate,
            token: "approval-" + UserAttentionSnapshot.digest(transition),
            context: "Check changes since your approval privately. " + IncrementalReviewScope.postApprovalRules,
            reviewUpdateReasons: [reason], reviewCheck: check)
    }

    private func reviewUpdates(
        glab: GlabService, account: Account, baselines: inout Baselines,
        tracked: Set<AssistantAutomationRunner.MergeRequestWork>, ownedKeys: Set<String>,
        automationScope: MRAutomationScope, username: String, reviewHistory: [AssistantAutomationRunner.Handoff],
        pendingReviewChecks: [MergeWorkflowEvent], approvalBaselines: [MRAutomationScope.Target: ReviewApprovalBaseline]
    ) async -> [MergeWorkflowEvent] {
        let assigned = try? await glab.fetchReviewAssignedMergeRequests(userID: account.userID, host: account.host)
        var candidates = assigned ?? []
        var known = Set(candidates.map(Self.key))
        var retained = Set(tracked.filter { GitLabAccountIdentity.normalize($0.host) == account.host })
        for target in approvalBaselines.keys {
            if let iid = target.iid { retained.insert(.init(host: account.host, projectID: target.projectID, iid: iid)) }
        }
        var merged = baselines.mergedReviews ?? []
        var failedDetailReads: Set<String> = []
        for (key, checkpoint) in baselines.reviews where checkpoint.hasReviewed {
            let parts = key.split(separator: "!")
            if parts.count == 2, let projectID = Int(parts[0]), let iid = Int(parts[1]) {
                retained.insert(.init(host: account.host, projectID: projectID, iid: iid))
            }
        }
        for work in retained {
            let key = "\(work.projectID)!\(work.iid)"
            guard !known.contains(key), !ownedKeys.contains(key), !merged.contains(key) else { continue }
            let target = MRAutomationScope.Target.mergeRequest(host: account.host, username: username, projectID: work.projectID, iid: work.iid)
            guard glab.includesBoardTarget(target),
                  let request = try? await glab.fetchMergeRequest(projectID: work.projectID, iid: work.iid, host: account.host),
                  glab.boardFilter.includes(request.webURL) else {
                failedDetailReads.insert(key)
                continue
            }
            if request.state == .merged { merged.insert(key); continue }
            candidates.append(request)
            known.insert(key)
        }
        for request in candidates where request.isOpen { merged.remove(Self.key(request)) }
        baselines.mergedReviews = merged.isEmpty ? nil : merged
        let otherRequests = candidates.filter {
            !glab.owns($0, userID: account.userID)
                && $0.webURL.isGitLabMergeRequest(host: account.host, iid: $0.iid)
        }
        let nonterminalKeys = Set(otherRequests.lazy.filter { $0.state != .merged && $0.state != .closed }.map(Self.key))
        let boardFilter = glab.boardFilter
        baselines.reviews = baselines.reviews.filter { key, checkpoint in
            guard !ownedKeys.contains(key), !merged.contains(key) else { return false }
            return nonterminalKeys.contains(key) || failedDetailReads.contains(key)
                || !boardFilter.includes(path: checkpoint.projectPath ?? "")
                || (assigned == nil && !known.contains(key))
        }
        var events: [MergeWorkflowEvent] = []
        for request in otherRequests where request.isOpen {
            guard !Task.isCancelled else { return [] }
            guard automationScope.permits(request, host: account.host, username: username),
                  let head = request.sha, !head.isEmpty else { continue }
            let reviewers = try? await glab.fetchMergeRequestReviewers(projectID: request.projectID, iid: request.iid, host: account.host)
            let reviewer = reviewers?.first(where: { $0.user.id == account.userID })
            let key = Self.key(request)
            let reviewed = reviewer.map { [.reviewed, .approved, .requestedChanges].contains($0.state) } ?? false
            let discussions = try? await glab.fetchMergeRequestDiscussions(projectID: request.projectID, iid: request.iid, host: account.host)
            let replies = discussions.map { threads in
                Set(GitLabMergeRequestDiscussion.activeForReview(threads).flatMap { thread -> [Int] in
                    let firstMine = thread.notes.filter { $0.system != true && $0.author?.id == account.userID }.compactMap(\.id).min()
                    guard let firstMine else { return [] }
                    return thread.notes.filter { $0.system != true && $0.author?.id == request.author.id && ($0.id ?? 0) > firstMine }.compactMap(\.id)
                })
            }
            let hasReviewEvidence = reviewed || discussions?.contains(where: { $0.notes.contains { $0.system != true && $0.author?.id == account.userID } }) == true
            let target = MRAutomationScope.Target.mergeRequest(host: account.host, username: username,
                projectID: request.projectID, iid: request.iid)
            let approval = approvalBaselines[target]
            guard reviewer != nil || hasReviewEvidence || approval != nil else { continue }
            let firstObservation = baselines.reviews[key] == nil
            var previous = baselines.reviews[key] ?? ReviewCheckpoint(head: head, hasReviewed: hasReviewEvidence,
                reportedHeads: [head], seenAuthorReplies: replies)
            previous.projectPath = request.webURL.codeHostProjectPath
            guard let counts = try? await glab.fetchMergeRequestApprovalCounts(projectID: request.projectID,
                iid: request.iid, host: account.host), let approvers = counts.approverIDs else { continue }
            if approvers.contains(account.userID) {
                previous.hasReviewed = true
                if let approval, counts.progress(projectID: request.projectID, iid: request.iid)?.approvalDates[account.userID] == approval.approvedAt,
                   let event = await postApprovalUpdate(request, approval: approval, checkpoint: &previous,
                       discussions: discussions, glab: glab, account: account) {
                    events.append(event)
                }
                // Retain the checkpoint so changes observed during approval can be reviewed once it resets.
                baselines.reviews[key] = previous
                continue
            }
            guard reviewer != nil || hasReviewEvidence else { continue }
            previous.approvedDiff = nil
            let candidate = ReviewVerdictStore.verdict(host: account.host, projectID: request.projectID,
                iid: request.iid, user: .init(id: account.userID, username: username), in: verdictDirectory)
            let verdictRun = candidate.flatMap { verdict in
                reviewHistory.first {
                    $0.id == verdict.runID && $0.key.work.host == account.host && $0.key.username == username
                        && $0.key.work.projectID == request.projectID && $0.key.work.iid == request.iid
                }
            }
            let diagnosedHead = verdictRun.flatMap { run in
                AssistantAutomationRunner.isForeignPipelineDiagnosis(for: run, history: reviewHistory) ? candidate?.headSHA : nil
            }
            let verdict = diagnosedHead == nil ? candidate : nil
            if let diagnosedHead, EvidenceContext.sameHead(previous.reviewedHead, diagnosedHead) {
                previous.reviewedHead = nil
                previous.reviewedDiff = nil
                previous.reviewedNoteRevisions = nil
                previous.additionalTimelineRevisions = nil
                previous.lastObservedVerdictDigest = nil
            }
            let savedVerdictDigest: String? = {
                guard let verdict, verdict.version == 1 else { return nil }
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                return (try? encoder.encode(verdict)).map { UserAttentionSnapshot.digest(String(decoding: $0, as: UTF8.self)) }
            }()
            let verdictDigest = EvidenceContext.sameHead(verdict?.headSHA, head) ? savedVerdictDigest : nil
            let changedVerdict = verdictDigest.map {
                guard let previousDigest = previous.lastObservedVerdictDigest else { return false }
                return !EvidenceContext(savedVerdict: .init(previousDigest))
                    .binds(to: .init(savedVerdict: .init($0)), policy: .savedVerdict)
            } ?? false
            if previous.replay?.head != head || verdict?.headSHA == head { previous.replay = nil }
            let changedTarget = await changedReviewTarget(request, run: verdictRun, verdict: verdict, host: account.host, glab: glab)
            let updatingReview = verdict?.headSHA != head && previous.reviewedHead != nil
                && previous.reviewedHead == verdict?.headSHA
            let sameReview = previous.reviewedHead == verdict?.headSHA && !changedVerdict
            let targetChanged = changedTarget != nil || (sameReview && Self.targetChanged(request, since: previous))
            let covered = targetChanged ? false : reviewCoverage(request, discussions: discussions, account: account, verdict: verdict)
            if changedVerdict || (covered == true && previous.reviewWasCovered != true) {
                previous.reviewCoverageEpoch = (previous.reviewCoverageEpoch ?? 0) + 1
            }
            // Do not attribute comments from an older checkpoint to a review we never observed in full.
            if changedVerdict && covered != true { previous.additionalTimelineRevisions = nil }
            if let verdictDigest { previous.lastObservedVerdictDigest = verdictDigest }
            if let covered {
                previous.reviewWasCovered = covered
            }
            if covered == true, let discussions {
                let revisions = MergeRequestDiffDigest.noteRevisions(GitLabMergeRequestDiscussion.activeForReview(discussions),
                        excludingAuthor: account.userID)
                // A failed read leaves no digest, so a later head change is never mistaken for a rebase.
                if changedVerdict || previous.reviewedDiff?.rawDigest == nil || !EvidenceContext.sameHead(previous.reviewedDiff?.headSHA, head) {
                    previous.reviewedDiff = try? await glab.fetchReviewDiffSnapshot(for: request, host: account.host)
                }
                previous.reviewedHead = head
                previous.reviewedNoteRevisions = revisions
                previous.additionalTimelineRevisions = ReviewTimelineContext.Comments.additionalRevisions(
                    in: discussions, active: revisions)
            }
            // A review can finish between polls or while our approval is still
            // active. Only its authenticated result can recover a missing baseline.
            var recoveredReview = false
            if let verdict, verdict.version == 1, !EvidenceContext.sameHead(verdict.headSHA, head),
               previous.reviewedHead != verdict.headSHA,
               let verdictRun, verdictRun.execution?.state == .succeeded,
               AssistantJobJournal.reviewVerdict(for: verdictRun) == verdict {
                recoveredReview = (!previous.hasReviewed && !hasReviewEvidence) || previous.head != head
                previous.reviewedHead = verdict.headSHA
                previous.reviewedDiff = nil
                previous.reviewedNoteRevisions = nil
                previous.additionalTimelineRevisions = nil
                previous.replay = nil
            }
            let externallySuperseded = covered != true && reviewHistory.contains { job in
                guard job.key.work.host == account.host, job.key.username == username,
                      job.key.work.projectID == request.projectID, job.key.work.iid == request.iid,
                      job.manual != true, job.execution?.state == .failed, job.execution?.cancellationOrigin != .user,
                      job.execution?.remoteEffects?.isEmpty != false, job.execution?.pendingWorkerAudit == nil,
                      let change = job.execution?.sourceHeadChange, change.accountID == account.userID,
                      change.attributedToAnotherAccount, EvidenceContext.sameHead(job.expectedHeadSHA, change.previousSHA), EvidenceContext.sameHead(change.currentSHA, head)
                else { return false }
                return AssistantAutomationRunner.recordsReviewVerdict(for: job, history: reviewHistory)
            }
            let supersededInstructions = "Another \(glab.provider.name) account pushed during the previous review. Review the current diff and discussions at the new head."
            let epoch = previous.reviewCoverageEpoch ?? 0
            let changedActiveNotes = if let reviewedNotes = previous.reviewedNoteRevisions, let discussions {
                MergeRequestDiffDigest.changedNotes(from: reviewedNotes,
                    to: MergeRequestDiffDigest.noteRevisions(GitLabMergeRequestDiscussion.activeForReview(discussions),
                        excludingAuthor: account.userID))
            } else { [Int]() }
            // Returning to an already reported SHA can clear the replay marker.
            // Keep comparing text to the original review without transferring its verdict.
            let hasReviewBaseline = updatingReview || (recoveredReview && verdict?.semanticContextFingerprint != nil)
            let checkText = hasReviewBaseline && (previous.head != head || verdict?.semanticContextFingerprint != nil)
            let replayTextChange: String? = if checkText, let verdict, let discussions,
                let fingerprint = ReviewVerdict.fingerprint(discussions),
                verdict.requiresFreshReview(forSemanticContext: request.semanticContextFingerprint)
                    || !verdict.covers(head: verdict.headSHA, discussions: discussions, reviewerID: account.userID,
                        publishedDrafts: ReviewVerdictStore.seenDrafts(host: account.host, projectID: request.projectID,
                            iid: request.iid, in: verdictDirectory)) {
                UserAttentionSnapshot.digest([head, request.semanticContextFingerprint, fingerprint].joined(separator: "|"))
            } else { nil }
            let staleEvidence = if let changedTarget {
                "target-" + UserAttentionSnapshot.digest("\(changedTarget.targetProjectID)|\(changedTarget.targetBranch)|\(changedTarget.baseSHA)")
            } else if targetChanged {
                "target-" + UserAttentionSnapshot.digest("\(request.targetProjectID ?? 0)|\(request.targetBranch)|\(request.evidenceTarget?.base ?? "")|\(head)")
            } else if externallySuperseded {
                "external-push-" + head
            } else if let replayTextChange {
                replayTextChange
            } else {
                await staleReviewContext(request, discussions: discussions, glab: glab,
                    account: account, verdict: verdict, changedActiveNotes: changedActiveNotes)
            }
            let staleContext = staleEvidence.map { epoch == 0 ? $0 : $0 + "-coverage-\(epoch)" }
            let targetReviewInstructions = "The MR target or diff base changed. Review the entire current diff and discussions, including files previously reviewed, and record a fresh verdict."
            let metadataNeedsReview = staleContext != nil
                && verdict?.requiresFreshReview(forSemanticContext: request.semanticContextFingerprint) == true
            let staleReason: ReviewLaunchReason = if targetChanged {
                .targetChanged
            } else if externallySuperseded {
                .pushedDuringReview
            } else if metadataNeedsReview {
                verdict?.semanticContextFingerprint == nil ? .metadataCoverageMissing : .metadataChanged
            } else {
                verdict?.discussionFingerprint == nil ? .discussionCoverageMissing : .discussionsChanged
            }
            let hasReviewed = previous.hasReviewed || hasReviewEvidence || previous.reviewedHead != nil || staleContext != nil
            if firstObservation && !recoveredReview {
                previous.hasReviewed = hasReviewed
                previous.reportedEvidenceContexts = staleContext.map { Set([$0]) }
                baselines.reviews[key] = previous
                if let staleContext {
                    let observation = Observation(glab: glab, account: account, request: request)
                    events.append(observation.event(.reviewUpdate, token: head + "-context-" + staleContext,
                        context: targetChanged ? targetReviewInstructions
                            : externallySuperseded ? supersededInstructions
                            : metadataNeedsReview ? IncrementalReviewScope.metadataReviewInstructions
                            : "Your recorded review does not cover the current discussion content at this head. Recheck current discussions and record a fresh review verdict.",
                        reviewUpdateReasons: [staleReason]))
                }
                continue
            }
            var newReplies = replies.flatMap { current in previous.seenAuthorReplies.map { current.subtracting($0) } } ?? []
            // A review can finish between two polls and already cover the new replies.
            // Only a matching completed job can consume them without another review.
            if !newReplies.isEmpty, covered == true, let verdict, let verdictRun,
               verdict.evidenceContext.binds(to: request.evidenceContext(), policy: .requestText),
               verdictRun.execution?.state == .succeeded, AssistantJobJournal.reviewVerdict(for: verdictRun) == verdict {
                newReplies.removeAll()
            }
            if let replies { previous.seenAuthorReplies = (previous.seenAuthorReplies ?? []).union(replies) }
            let movedToUncoveredHead = hasReviewed && !EvidenceContext.sameHead(previous.head, head) && covered != true
            let firstHeadReport = recoveredReview || (movedToUncoveredHead && !previous.reportedHeads.contains(head))
            // A prior report at this SHA used older review evidence. A fresh event needs its own admission ID.
            let returnToken: String? = if movedToUncoveredHead, !firstHeadReport, !EvidenceContext.sameHead(verdict?.headSHA, head),
                let savedVerdictDigest,
                !EvidenceContext(savedVerdict: .init(savedVerdictDigest)).binds(
                    to: .init(savedVerdict: previous.reportedHeadVerdicts?[head].map(SavedVerdictDigest.init)), policy: .savedVerdict) {
                head + "-return-" + savedVerdictDigest
            } else { nil }
            let changedHead = firstHeadReport || returnToken != nil
            if changedHead {
                previous.reportedHeads.insert(head)
                if let savedVerdictDigest {
                    previous.reportedHeadVerdicts = previous.reportedHeadVerdicts ?? [:]
                    previous.reportedHeadVerdicts?[head] = savedVerdictDigest
                }
            }
            let staleUnreported = staleContext.map { !(previous.reportedEvidenceContexts ?? []).contains($0) } == true
            if hasReviewed && (changedHead || !newReplies.isEmpty || staleUnreported) {
                let observation = Observation(glab: glab, account: account, request: request)
                let ids = newReplies.sorted()
                let token: String
                if staleUnreported, !changedHead, ids.isEmpty {
                    token = "\(head)-context-\(staleContext ?? "")"
                } else if ids.isEmpty {
                    token = returnToken ?? head
                } else {
                    let replyIDs = ids.map { String($0) }.joined(separator: ",")
                    token = "\(returnToken ?? head)-replies-\(replyIDs)"
                }
                var scope = IncrementalReviewScope(currentHead: head)
                let observedReviewHead = EvidenceContext.sameHead(previous.head, diagnosedHead) ? nil : previous.head
                let reviewedBaseline = EvidenceContext.sameHead(previous.reviewedHead, head) ? observedReviewHead : previous.reviewedHead ?? observedReviewHead
                var reviewCheck: ReviewChangeCheck?
                var skipReplay = false
                if changedHead, !targetChanged, !externallySuperseded, let reviewed = reviewedBaseline {
                    scope.reviewedHead = reviewed
                    let prior = previous.reviewedDiff.flatMap { $0.headSHA == reviewed ? $0 : nil }
                    var base = request.evidenceTarget?.base
                    if let prior {
                        do {
                            let current = try await glab.fetchReviewDiffSnapshot(for: request, host: account.host)
                            scope.diffComparison = current.comparison(with: prior)
                            scope.changedPaths = scope.diffComparison == .changed
                                ? current.changedLocations(since: prior) : current.changedPaths(since: prior)
                            base = current.baseSHA
                        } catch AssistantJobExecutor.ExecutionError.headChanged {
                            // Leave the checkpoint intact. The next poll will see
                            // the new head, target or requirements as one change.
                            continue
                        } catch {
                            scope.diffComparison = .unavailable
                        }
                    }
                    // A code-only decision must never consume a separate reason to review.
                    if hasReviewBaseline, staleContext == nil, ids.isEmpty, changedActiveNotes.isEmpty,
                       let discussions, let fingerprint = ReviewVerdict.fingerprint(discussions),
                       verdict?.semanticContextFingerprint == request.semanticContextFingerprint,
                       scope.diffComparison != .changed, GlabService.isFullGitSHA(reviewed), GlabService.isFullGitSHA(head) {
                        previous.replay = Replay(head: head, targetBranch: request.targetBranch,
                            targetProjectID: request.targetProjectID, base: base)
                        if scope.diffComparison == .unchanged {
                            skipReplay = true
                        } else {
                            let reviewedBase = prior?.baseSHA ?? verdictRun.flatMap { AssistantJobJournal.targetForReviewUpdates(for: $0)?.baseSHA }
                            reviewCheck = ReviewChangeCheck(reviewedHead: reviewed, currentHead: head, reviewedBase: reviewedBase,
                                currentBase: base, paths: scope.changedPaths, discussionFingerprint: fingerprint)
                            // The decision supplies the most precise available locations.
                            scope.changedPaths = []
                        }
                    }
                } else if previous.replay != nil, !targetChanged, !externallySuperseded,
                          let pending = pendingReviewChecks.first(where: {
                              $0.reviewCheck?.approval == nil && $0.mergeRequest.webURL == request.webURL && $0.reviewCheck?.currentHead == head
                                  && $0.reviewCheck?.reviewedHead == previous.reviewedHead
                          })?.reviewCheck {
                    // A reply can supersede an in-flight check. Its review must
                    // still cover the unverified integration as well as the reply.
                    scope.reviewedHead = pending.reviewedHead
                    scope.changedPaths = pending.paths
                }
                scope.changedNoteIDs = changedActiveNotes
                var parts: [String] = []
                var reasons: [ReviewLaunchReason] = []
                if changedHead {
                    let sameEdits = scope.diffComparison == .unchanged || scope.diffComparison == .uncertain
                    let reason: ReviewLaunchReason = sameEdits ? .headChangedSameDiff : .headChanged
                    if skipReplay, let reviewed = scope.reviewedHead {
                        reasons.append(.noRelevantChanges)
                        parts.append("The reviewed patch at \(reviewed) is unchanged at \(head). No new review is required.")
                    } else {
                        reasons.append(externallySuperseded ? .pushedDuringReview : reason)
                        parts.append(scope.reviewedHead == nil
                            ? "The MR head changed. Review the current diff and discussions at this head."
                            : "The MR head changed after your recorded review.")
                    }
                }
                if !ids.isEmpty {
                    reasons.append(.authorReplied)
                    parts.append("The author replied after your review comments. Recheck reply note IDs: "
                        + ids.map(String.init).joined(separator: ", ") + ".")
                }
                if targetChanged {
                    parts.append(targetReviewInstructions)
                } else if externallySuperseded {
                    parts.append(supersededInstructions)
                } else if metadataNeedsReview {
                    parts.append(IncrementalReviewScope.metadataReviewInstructions)
                } else if staleUnreported {
                    parts.append("Your recorded review does not cover the current discussion content. Record a fresh verdict after checking what changed.")
                }
                let scoped = targetChanged || externallySuperseded || (metadataNeedsReview && scope.reviewedHead == nil)
                    ? "" : scope.instructions(for: glab.provider)
                if !scoped.isEmpty { parts.append(scoped) }
                let onlyOwnOrRemoved = staleUnreported && !targetChanged && !metadataNeedsReview && !changedHead
                    && scope.reviewedHead == nil && ids.isEmpty && scope.changedNoteIDs.isEmpty
                    && previous.reviewedNoteRevisions != nil
                if onlyOwnOrRemoved {
                    parts.append("No other participant's note was added or edited since your review. Do not review again; confirm your verdict for the current discussions.")
                }
                let discussionChangeIsAuthorReply = staleReason == .discussionsChanged && !newReplies.isEmpty
                    && changedActiveNotes.allSatisfy { newReplies.contains($0) }
                if staleUnreported, !discussionChangeIsAuthorReply, !reasons.contains(staleReason) {
                    reasons.append(staleReason)
                }
                let context = parts.joined(separator: " ")
                var event = observation.event(.reviewUpdate, token: token, context: context, noteIDs: ids,
                    reviewUpdateReasons: reasons, reviewCheck: reviewCheck)
                event.reviewTimeline = .init(head: head, comparisonHead: scope.reviewedHead,
                    comments: .init(discussions: discussions, reviewerID: account.userID,
                        active: previous.reviewedNoteRevisions, additional: previous.additionalTimelineRevisions,
                        replyIDs: newReplies))
                if onlyOwnOrRemoved {
                    event.reviewTimeline?.focus = .confirm
                } else if scope.diffComparison == .unchanged, !changedActiveNotes.isEmpty, !metadataNeedsReview {
                    event.reviewTimeline?.focus = .discussions
                }
                events.append(event)
                if let staleContext {
                    previous.reportedEvidenceContexts = (previous.reportedEvidenceContexts ?? []).union([staleContext])
                }
            }
            previous.head = head
            previous.hasReviewed = hasReviewed
            baselines.reviews[key] = previous
        }
        return events
    }

    private static func targetChanged(_ request: GitLabMergeRequest, since previous: ReviewCheckpoint) -> Bool {
        let branch = previous.replay?.targetBranch ?? previous.reviewedDiff?.targetBranch
        let project = previous.replay?.targetProjectID ?? previous.reviewedDiff?.targetProjectID
        if let branch, request.targetBranch != branch { return true }
        if let project, let current = request.targetProjectID, current != project { return true }
        let sameHeadBase = previous.reviewedDiff.flatMap { $0.headSHA == request.sha ? $0.baseSHA : nil }
        if let base = previous.replay?.base ?? sameHeadBase, let current = request.evidenceTarget?.base, current != base { return true }
        return false
    }

    private func changedReviewTarget(_ request: GitLabMergeRequest, run: AssistantAutomationRunner.Handoff?,
                                     verdict: ReviewVerdict?, host: String, glab: GlabService) async -> ReviewTargetBinding? {
        guard let run, let verdict, let head = request.sha,
              AssistantJobJournal.reviewVerdict(for: run) == verdict,
              let reviewed = AssistantJobJournal.targetForReviewUpdates(for: run) else { return nil }
        // A rebase can change both head and base while preserving the reviewed patch.
        // Moving to a different project or branch still requires a full review.
        let sameHead = EvidenceContext.sameHead(verdict.headSHA, head)
        func retargeted(_ request: GitLabMergeRequest) -> Bool {
            request.targetBranch != reviewed.targetBranch
                || request.targetProjectID.map { $0 != reviewed.targetProjectID } == true
        }
        guard sameHead || retargeted(request) else { return nil }
        let live: GitLabMergeRequest?
        if ReviewTargetBinding(request) != nil { live = request }
        else { live = try? await glab.fetchMergeRequest(projectID: request.projectID, iid: request.iid, host: host) }
        guard let live, live.isOpen, live.webURL == request.webURL, sameHead || retargeted(live),
              let current = ReviewTargetBinding(live), EvidenceContext.sameHead(head, current.headSHA),
              !reviewed.evidenceContext.binds(to: current.evidenceContext, policy: .approvalTarget) else { return nil }
        return current
    }

    private func reviewCoverage(_ request: GitLabMergeRequest, discussions: [GitLabMergeRequestDiscussion]?,
                                account: Account, verdict: ReviewVerdict?) -> Bool? {
        guard let head = request.sha, let discussions, ReviewVerdict.fingerprint(discussions) != nil else { return nil }
        guard verdict?.requiresFreshReview(forSemanticContext: request.semanticContextFingerprint) != true else { return false }
        return verdict?.covers(head: head, discussions: discussions, reviewerID: account.userID,
                publishedDrafts: ReviewVerdictStore.seenDrafts(host: account.host, projectID: request.projectID,
                    iid: request.iid, in: verdictDirectory)) == true
    }

    private func staleReviewContext(_ request: GitLabMergeRequest,
                                   discussions: [GitLabMergeRequestDiscussion]?, glab: GlabService,
                                   account: Account, verdict: ReviewVerdict?, changedActiveNotes: [Int]) async -> String? {
        guard let head = request.sha, let discussions, let fingerprint = ReviewVerdict.fingerprint(discussions),
              let verdict, verdict.version == 1, EvidenceContext.sameHead(verdict.headSHA, head),
              reviewCoverage(request, discussions: discussions, account: account, verdict: verdict) == false else { return nil }
        let metadataNeedsReview = verdict.requiresFreshReview(forSemanticContext: request.semanticContextFingerprint)
        let hasOwnOpenDiscussion = GitLabMergeRequestDiscussion.activeForReview(discussions).contains {
            $0.reviewRoot.map { $0.author?.id == account.userID && $0.resolvable == true } == true
        }
        guard metadataNeedsReview || !changedActiveNotes.isEmpty || !hasOwnOpenDiscussion,
              !AssistantAutomationRunner.isWorking(on: .init(host: account.host, projectID: request.projectID, iid: request.iid)),
              let draftCount = try? await glab.fetchOwnDraftNoteCount(projectID: request.projectID, iid: request.iid,
                  host: account.host, userID: account.userID), draftCount == 0 else { return nil }
        guard !Task.isCancelled,
              !AssistantAutomationRunner.isWorking(on: .init(host: account.host, projectID: request.projectID, iid: request.iid))
        else { return nil }
        return UserAttentionSnapshot.digest([head, request.semanticContextFingerprint, fingerprint,
            String(verdict.version), verdict.verdict.rawValue, verdict.discussionFingerprint ?? "legacy"].joined(separator: "|"))
    }

    private static func key(_ request: GitLabMergeRequest) -> String {
        "\(request.projectID)!\(request.iid)"
    }

    private static func parseDate(_ raw: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }
}
