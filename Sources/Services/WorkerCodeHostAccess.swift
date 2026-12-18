import Foundation

/// A full-tool worker can ask the app for the same normalized snapshots as the UI.
/// Each invocation is bound to the original account and request. The read-only review
/// listener never gets this capability. There is deliberately no publication command.
@MainActor
final class WorkerCodeHostAccess {
    private let service: CodeHostService
    private let settings: SettingsManager
    private let job: AssistantAutomationRunner.Handoff
    private let original: ChangeRequest
    private let user: CodeHostUser
    private let revision: UInt64
    private let directory: URL
    private let temporary: URL
    private var active = true
    private var saving = false
    private var host: String { job.key.work.host }

    init(service: CodeHostService, settings: SettingsManager, job: AssistantAutomationRunner.Handoff,
         original: ChangeRequest, user: CodeHostUser, directory: URL, temporary: URL) {
        self.service = service
        self.settings = settings
        self.job = job
        self.original = original
        self.user = user
        revision = service.accountRevision
        self.directory = directory
        self.temporary = temporary
    }

    func stop() { active = false }

    func environment(endpoint: ReviewToolSession.Endpoint) -> [String: String] {
        var env = AssistantCLI.environment
        env.merge(GitHubProvider.environment) { _, selected in selected }
        env["PATH"] = AssistantCLI.environment["PATH"]
        env["GH_HOST"] = host
        env["MERGETETHER_REVIEW_PORT"] = String(endpoint.port)
        env["MERGETETHER_REVIEW_SESSION"] = endpoint.token
        env["MERGETETHER_CODE_HOST"] = service.provider.rawValue
        env["MERGETETHER_WORK_HOST"] = host
        env["MERGETETHER_WORK_PROJECT"] = String(original.projectID)
        env["MERGETETHER_WORK_NUMBER"] = String(original.iid)
        env["MERGETETHER_PROVIDER_CLI"] = Bundle.main.resourceURL?.appending(path: "Automation/mergetether").path
        return env
    }

    private var currentJob: AssistantAutomationRunner.Handoff? {
        guard active, !Task.isCancelled, service.accountRevision == revision, service.resolvedHost == host,
              service.currentUsername == user.username, service.authenticatedUserID == user.id,
              settings.isEnabled(service.provider), settings.host(for: service.provider) == host,
              service.provider == original.webURL.requestProvider,
              job.key.work.projectID == original.projectID, job.key.work.iid == original.iid,
              job.key.username == user.username, job.accountUserID == nil || job.accountUserID == user.id,
              let index = AssistantWorkerAudit.activeRunIndex(job, in: settings) else { return nil }
        let current = settings.assistantHandoffs[index]
        guard current.execution?.cancellationOrigin == nil, !settings.ignoredMergeRequests.contains(job.key.automationTarget),
              current.manual == true || (settings.automaticWritesAllowed &&
                  settings.effectiveAutomationScope.resolve(job.key.automationTarget).active) else { return nil }
        return current
    }

    private func liveRequest() async throws -> ChangeRequest {
        let live = try await service.fetchMergeRequest(projectID: original.projectID, iid: original.iid, host: host)
        guard live.webURL == original.webURL, live.isOpen, live.author.id == original.author.id,
              live.sourceProjectID == original.sourceProjectID, live.sourceBranch == original.sourceBranch,
              live.targetProjectID == original.targetProjectID, live.targetBranch == original.targetBranch,
              live.evidenceTarget == original.evidenceTarget,
              live.sha == original.sha || job.followUpPushAllowed == true, currentJob != nil else { throw CancellationError() }
        return live
    }

    func perform(_ arguments: [String]) async throws -> String {
        guard let command = arguments.first, currentJob != nil else { throw CancellationError() }
        let account = try await service.fetchAuthenticatedUser(host: host, expectedUsername: user.username, expectedUserID: user.id)
        guard account == user, currentJob != nil else { throw CancellationError() }
        func encode(_ value: some Encodable) throws -> String {
            let bytes = try JSONEncoder().encode(value)
            guard bytes.count < 2_500_000, currentJob != nil else { throw CancellationError() }
            return String(decoding: bytes, as: UTF8.self)
        }
        let project = original.projectID, iid = original.iid
        if arguments == ["user"] { return try encode(user) }
        let live = try await liveRequest()
        switch (command, arguments.count) {
        case ("request", 1): return try encode(live)
        case ("drafts", 1):
            return try await encode(service.fetchOwnDraftNotes(projectID: project, iid: iid, host: host, userID: user.id))
        case ("discussions", 1):
            return try await encode(service.fetchMergeRequestDiscussions(projectID: project, iid: iid, host: host))
        case ("approvers", 1):
            return try await encode(service.fetchMergeRequestApproverIDs(projectID: project, iid: iid, host: host).sorted())
        case ("branch", 3):
            guard let source = live.sourceProjectID, String(source) == arguments[1], live.sourceBranch == arguments[2] else {
                throw CancellationError()
            }
            let sha = try await service.fetchBranchHeadSHA(projectID: source, branch: live.sourceBranch, host: host)
            return try encode(["commit": ["id": sha]])
        case ("file", 4):
            guard let source = live.sourceProjectID, String(source) == arguments[1], live.sha == arguments[3],
                  ReviewCommand.validPath(arguments[2]) else { throw CancellationError() }
            let data = try await service.fetchReviewSourceFile(projectID: source, path: arguments[2], head: arguments[3], host: host)
            return try encode(["file_path": arguments[2], "encoding": "base64", "content": data.base64EncodedString()])
        case ("save", 2):
            guard !saving, job.permitsCommentDrafts(under: settings.automation) else { throw CancellationError() }
            saving = true
            defer { saving = false }
            let entry = try JSONDecoder().decode(Save.self, from: Data(arguments[1].utf8))
            return try await encode(save(entry, live: live))
        default: throw CancellationError()
        }
    }

    private struct Save: Decodable {
        let body: String
        let path: String?
        let line: Int?
        let discussionID: String?
        let replacingDraftID: Int?
    }

    private func save(_ entry: Save, live: ChangeRequest) async throws -> ReviewDraft {
        let project = live.projectID, iid = live.iid
        let draft = ReadOnlyReviewResult.Draft(body: entry.body, path: entry.path, line: entry.line, discussionID: entry.discussionID)
        guard draft.isValid, let current = currentJob else { throw CancellationError() }
        let followUp = job.workflow == .followUp
        let owns = service.owns(live, userID: user.id)
        let discussions = try await service.fetchMergeRequestDiscussions(projectID: project, iid: iid, host: host)
        if let thread = entry.discussionID {
            guard let discussion = discussions.first(where: { $0.id == thread }), !discussion.isResolvedForReview else {
                throw CancellationError()
            }
            if followUp && !job.selectedFollowUpNotes.isEmpty {
                guard discussion.notes.contains(where: { note in
                    note.id.map(job.selectedFollowUpNotes.contains) == true
                }) else { throw CancellationError() }
            }
        }
        let before = try await service.fetchOwnDraftNotes(projectID: project, iid: iid, host: host, userID: user.id)
        guard !before.contains(where: { $0.note == entry.body && $0.discussionID == entry.discussionID &&
                $0.position?.newPath == entry.path && $0.position?.newLine == entry.line }) else { throw CancellationError() }
        var proof: FollowUpVerification?
        if followUp {
            guard owns, entry.discussionID != nil, FollowUpVerificationStore.canPush(current, configuration: settings.automation),
                  let receipt = FollowUpVerificationStore.deliveryPreflight(work: job.key.work, username: user.username, in: directory),
                  !receipt.sealed, receipt.version == 1, receipt.runID == job.id, receipt.headSHA == live.sha,
                  receipt.sourceProjectID == live.sourceProjectID, receipt.sourceBranch == live.sourceBranch,
                  receipt.host == host, receipt.projectID == project, receipt.iid == iid, receipt.userID == user.id,
                  receipt.username == user.username, let fingerprint = ReviewVerdict.fingerprint(discussions),
                  fingerprint == receipt.discussionFingerprint, (1...20).contains(receipt.files.count),
                  try await service.fetchBranchHeadSHA(projectID: receipt.sourceProjectID, branch: receipt.sourceBranch,
                    host: host) == receipt.headSHA else { throw CancellationError() }
            for file in receipt.files {
                guard try await service.fetchFileSHA256(projectID: receipt.sourceProjectID, path: file.path,
                    ref: receipt.headSHA, host: host) == file.sha256 else { throw CancellationError() }
            }
            proof = receipt
        } else {
            guard !owns, live.author.id != user.id, job.taskIntent != .pipelineDiagnosis, !job.allowsPush,
                  job.draftRepair == nil, entry.replacingDraftID == nil,
                  try await !service.hasCurrentApproval(projectID: project, iid: iid, host: host, userID: user.id)
            else { throw CancellationError() }
        }
        let expected = proof
        let authorized: CodeHostAuthorization = { [weak self] in
            guard let self, let current = self.currentJob, self.job.permitsCommentDrafts(under: self.settings.automation)
            else { return false }
            if let expected {
                return FollowUpVerificationStore.canPush(current, configuration: self.settings.automation) &&
                    FollowUpVerificationStore.deliveryPreflight(work: self.job.key.work, username: self.user.username,
                                                               in: self.directory) == expected
            }
            return true
        }
        if let repair = job.draftRepair {
            guard let id = entry.replacingDraftID, id == repair.draftID,
                  let original = before.first(where: { $0.id == id }), original.discussionID == entry.discussionID,
                  AICommentAssessmentStore.digest(original.note ?? "") == repair.bodySHA256,
                  expected?.repairIntent?.draftID == id, expected?.repairIntent?.bodySHA256 == AICommentAssessmentStore.digest(entry.body)
            else { throw CancellationError() }
            return try await service.updateDraftNote(original, body: entry.body, projectID: project, iid: iid,
                                                      host: host, shouldProceed: authorized)
        }
        guard entry.replacingDraftID == nil else { throw CancellationError() }
        var diff: ReviewDiff?
        var refs: ReviewDiffRefs?
        if let path = entry.path {
            refs = try await service.reviewDiffRefs(projectID: project, iid: iid, host: host)
            diff = try await service.reviewDiffs(projectID: project, iid: iid, host: host).first { $0.newPath == path }
        }
        return try await service.createReviewDraft(draft, position: diff, refs: refs, target: live, userID: user.id,
            host: host, temporaryDirectory: temporary, shouldProceed: authorized)
    }
}
