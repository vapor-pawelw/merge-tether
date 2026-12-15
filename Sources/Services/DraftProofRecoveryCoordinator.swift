import CryptoKit
import Foundation
import Observation

/// A read-only recovery is a separate assessment, never a replay of its original worker.
@MainActor @Observable
final class DraftProofRecoveryCoordinator {
    struct RejectedDraft: Sendable {
        let draftID: Int
        let state: DraftProofRecoveryVerifier.Assessment.State
        let reason: String
        let summary: String?
        let discussionRootNoteID: Int?
    }
    struct Snapshot: Sendable {
        var request: GitLabMergeRequest
        var discussions: [GitLabMergeRequestDiscussion]
        var drafts: [GitLabDraftNote]
        var user: GitLabAuthenticatedUser
        let host: String
        var branchHead: String
        var assessedStoppedRepairRunIDs: Set<UUID> = []
        var automaticRepairRecoveryOf: UUID? = nil
        var assessedWorkRevision: String? = nil
        var work: AssistantAutomationRunner.MergeRequestWork {
            .init(host: host, projectID: request.projectID, iid: request.iid)
        }
        var evidenceContext: EvidenceContext {
            var context = request.draftRecoveryEvidence
            context.account = user.account(on: host)
            return context
        }
    }
    typealias Fetch = @MainActor (Snapshot) async throws -> Snapshot
    typealias HashFile = @MainActor (Snapshot, FollowUpVerification.FileEvidence) async throws -> String
    typealias Verify = @MainActor (DraftProofRecoveryVerifier.Input, AutomationAssistant, String) async throws -> DraftProofRecoveryVerifier.Assessment
    typealias Repair = @MainActor (Snapshot, FollowUpVerification, DraftProofRecoveryVerifier.Assessment) async throws -> UUID?
    private struct AttemptContext: Codable {
        let key: String
        let discussionFingerprint: String
        let drafts: [FollowUpVerification.DraftEvidence]
        var originID: UUID? = nil
    }
    private struct PendingAssessment: Codable {
        let assessment: DraftProofRecoveryVerifier.Assessment
        let headSHA: String
        let files: [FollowUpVerification.FileEvidence]
        var authentication: Data? = nil
    }
    private struct PendingAssessmentBinding: Encodable {
        let host: String
        let projectID: Int
        let iid: Int
        let username: String
        let userID: Int
        let origin: FollowUpVerification
        let attemptID: String
        let context: AttemptContext
        let assessment: DraftProofRecoveryVerifier.Assessment
        let headSHA: String
        let files: [FollowUpVerification.FileEvidence]
    }
    private static let pendingAssessmentDomain = "draft-proof-recovery-pending-assessment-v1"
    private struct Attempt: Codable {
        enum Phase: String, Codable { case checking, repairing, verified, blocked }
        let id: String
        var phase: Phase
        var reason: String?
        var assessment: DraftProofRecoveryVerifier.Assessment? = nil
        var context: AttemptContext? = nil
        var retryAfter: Date? = nil
        var retryFailures: Int? = nil
        var verifierFailures: Int? = nil
        var repairTerminal: Bool? = nil
        var repairExhausted: Bool? = nil
        var repairRetryAfter: Date? = nil
        var repairCodingPolicy: String? = nil
        var repairDraftIDs: [Int]? = nil
        var pendingAssessment: PendingAssessment? = nil
    }
    private struct Request {
        let snapshot: Snapshot
        let origin: FollowUpVerification
        let draftIDs: [Int]
        let configuration: AutomationSettings
        let context: AttemptContext
        let id: String
        let stoppedRepairRunIDs: Set<UUID>
        let workRevision: String
    }
    private let settings: SettingsManager
    private let directory: URL
    private let verdictDirectory: URL
    private let canAutomate: @MainActor (AutomationAssistant) async -> Bool
    private let fetch: Fetch
    private let hashFile: HashFile
    private let verify: Verify
    private let accountIsCurrent: @MainActor (Snapshot) -> Bool
    private let retryWait: ReadOnlyAssessmentRetry.Wait
    private let now: ReadOnlyAssessmentRetry.Clock
    @ObservationIgnored private var tasks: [AssistantAutomationRunner.MergeRequestWork: Task<Void, Never>] = [:]
    @ObservationIgnored private var repairTasks: [AssistantAutomationRunner.MergeRequestWork: Task<Void, Never>] = [:]
    @ObservationIgnored private var pending: [AssistantAutomationRunner.MergeRequestWork: Request] = [:]
    private var states: [AssistantAutomationRunner.MergeRequestWork: Attempt] = [:]
    private var attemptAccounts: [AssistantAutomationRunner.MergeRequestWork: String] = [:]
    private var presentationContexts: [AssistantAutomationRunner.MergeRequestWork: String] = [:]
    private var discussionRoots: [AssistantAutomationRunner.MergeRequestWork: [Int: Int]] = [:]
    private var semanticCache: [AssistantAutomationRunner.MergeRequestWork: (String, DraftProofRecoveryVerifier.Assessment)] = [:]
    var onChange: (() -> Void)?
    var onNeedsRepair: Repair?

    init(settings: SettingsManager, directory: URL, verdictDirectory: URL? = nil,
         canAutomate: @escaping @MainActor (AutomationAssistant) async -> Bool,
         fetch: @escaping Fetch, hashFile: @escaping HashFile, verify: @escaping Verify,
         accountIsCurrent: @escaping @MainActor (Snapshot) -> Bool = { _ in true },
         retryWait: @escaping ReadOnlyAssessmentRetry.Wait = ReadOnlyAssessmentRetry.wait,
         now: @escaping ReadOnlyAssessmentRetry.Clock = { Date() }) {
        self.settings = settings; self.directory = directory; self.canAutomate = canAutomate
        self.verdictDirectory = verdictDirectory ?? directory.appending(path: "verdicts")
        self.fetch = fetch; self.hashFile = hashFile; self.verify = verify; self.accountIsCurrent = accountIsCurrent
        self.retryWait = retryWait
        self.now = now
    }

    func isChecking(work: AssistantAutomationRunner.MergeRequestWork) -> Bool {
        states[work]?.phase == .checking || repairTasks[work] != nil
            || (states[work]?.phase == .repairing && stoppedRepairReason(work: work) == nil)
    }
    func isReadOnlyFailure(work: AssistantAutomationRunner.MergeRequestWork) -> Bool {
        guard let state = states[work], state.phase == .blocked else { return false }
        return state.retryAfter != nil || state.repairRetryAfter != nil
    }
    func retryNotice(work: AssistantAutomationRunner.MergeRequestWork) -> String? {
        guard let state = states[work], state.phase == .blocked else { return nil }
        if state.repairExhausted == true {
            return String(localized: .DraftProofRecovery.draftReplyRepairExhausted)
        }
        let failure = String(localized: RefreshFailure.Check.replyDrafts.title)
        if let retryAt = state.retryAfter ?? state.repairRetryAfter {
            return RefreshFailure.retryNotice(failure, retryAt: retryAt)
        }
        if let attempts = state.verifierFailures, attempts >= 2 {
            return RefreshFailure.retryNotice(failure, attempts: attempts)
        }
        return nil
    }
    func retryReadOnlyFailures(host: String, username: String) {
        for (work, saved) in states where work.host == host && attemptAccounts[work] == username
            && saved.phase == .blocked && (saved.retryAfter != nil || saved.repairRetryAfter != nil) {
            var state = saved
            if state.retryAfter != nil { state.retryAfter = .distantPast }
            if state.repairRetryAfter != nil { state.repairRetryAfter = .distantPast }
            states[work] = state
            persistAttempt(state, work: work, username: username)
        }
    }
    func failure(work: AssistantAutomationRunner.MergeRequestWork) -> String? {
        states[work]?.phase == .blocked ? states[work]?.reason : stoppedRepairReason(work: work)
    }

    private func stoppedRepairReason(work: AssistantAutomationRunner.MergeRequestWork) -> String? {
        guard let state = states[work], state.phase == .repairing,
              let job = settings.assistantHandoffs.filter({ job in
                  job.key.work == work && job.draftRepair.map { repair in
                      state.context?.drafts.contains { $0.id == repair.draftID && $0.bodySHA256 == repair.bodySHA256 } == true
                  } == true
              }).max(by: { $0.createdAt < $1.createdAt }), let execution = job.execution else { return nil }
        if execution.state.isActive { return nil }
        if execution.state == .succeeded {
            let origins = FollowUpVerificationStore.recoveryOrigins(work: work, username: job.key.username, settings: settings, in: directory)
            return origins.contains { $0.runID == job.id } ? nil : "The coding task finished without a current sealed reply correction. Its result still needs verified evidence."
        }
        return execution.attentionExplanation ?? "The coding agent could not finish repairing the prepared reply. Inspect its recorded result."
    }

    func summary(work: AssistantAutomationRunner.MergeRequestWork) -> String? {
        guard let state = states[work], state.phase == .blocked else { return nil }
        // A later stale-snapshot or transport error must not inherit an earlier claim's explanation.
        return state.assessment?.drafts.first {
            $0.state != .valid && GlabService.redactWorkflowEvidence($0.reason) == state.reason
        }.flatMap { AgentExplanation.summary($0.summary) }
    }

    func rejectedDrafts(work: AssistantAutomationRunner.MergeRequestWork, drafts: [GitLabDraftNote]) -> [RejectedDraft] {
        guard let state = states[work], state.repairRetryAfter == nil,
              state.phase == .blocked || stoppedRepairReason(work: work) != nil,
              let assessment = state.assessment,
              let owned = state.context?.drafts else { return [] }
        return assessment.drafts.filter { claim in
            claim.state != .valid && drafts.contains { draft in
                draft.id == claim.draftID && owned.contains {
                    $0.id == claim.draftID && $0.bodySHA256 == AICommentAssessmentStore.digest(draft.note ?? "")
                }
            }
        }.map {
            .init(draftID: $0.draftID, state: $0.state, reason: $0.reason,
                summary: AgentExplanation.summary($0.summary), discussionRootNoteID: discussionRoots[work]?[$0.draftID])
        }
    }

    func presentationIsCurrent(request: GitLabMergeRequest, host: String, fingerprint: String, configuration: AutomationSettings) -> Bool {
        let work = AssistantAutomationRunner.MergeRequestWork(host: host, projectID: request.projectID, iid: request.iid)
        guard let context = presentationContexts[work], let username = attemptAccounts[work],
              let workRevision = FollowUpVerificationStore.recoveryWorkRevision(work: work, username: username, settings: settings) else { return false }
        let target = MRAutomationScope.Target.mergeRequest(host: host, username: username, projectID: request.projectID, iid: request.iid)
        return configuration == settings.automation && configuration.allowFollowUpPush
            && (settings.publicationPolicy(for: target).hasAutomaticPublication
                || DraftReplyRepair.preparationAllowed(request, configuration: configuration))
            && context == presentationContext(request: request, fingerprint: fingerprint, configuration: configuration, workRevision: workRevision)
    }

    private func presentationContext(request: GitLabMergeRequest, fingerprint: String, configuration: AutomationSettings, workRevision: String) -> String? {
        var presentationPolicy = configuration
        presentationPolicy.scope = MRAutomationScope()
        guard let data = try? JSONEncoder.sorted.encode(presentationPolicy) else { return nil }
        return (request.sha ?? "") + "|" + request.draftProofRecoveryContextFingerprint + "|" + fingerprint + "|" + AICommentAssessmentStore.digest(String(decoding: data, as: UTF8.self)) + "|" + workRevision
    }

    func schedule(snapshot: Snapshot, origin: FollowUpVerification, draftIDs: [Int]? = nil, configuration: AutomationSettings) {
        let proposed = draftIDs ?? origin.drafts.map(\.id)
        // A stopped worker changes the evidence epoch; publication settings never grant another attempt.
        let stoppedRepairs = stoppedRepairRuns(snapshot: snapshot, draftIDs: proposed)
        let stoppedIDs = Set(stoppedRepairs.map(\.id))
        let stoppedRevision = stoppedRepairs.map {
            "\($0.id.uuidString):\($0.execution?.state.rawValue ?? ""):\($0.execution?.finishedAt?.timeIntervalSince1970 ?? 0)"
                + ($0.execution?.cancellationOrigin.map { "|cancellation:\($0.rawValue)" } ?? "")
        }.joined(separator: "|")
        guard FollowUpVerificationStore.validRecoveryScope(proposed, origin: origin),
              permitted(snapshot, configuration: configuration), matchesOwnership(snapshot, origin: origin, draftIDs: proposed),
              FollowUpVerificationStore.recoveryOrigins(work: snapshot.work, username: snapshot.user.username,
                  settings: settings, in: directory).contains(origin),
              FollowUpVerificationStore.recoveryWorkIsSettled(origin: origin, work: snapshot.work,
                  username: snapshot.user.username, settings: settings),
              let workRevision = FollowUpVerificationStore.recoveryWorkRevision(work: snapshot.work,
                  username: snapshot.user.username, settings: settings),
              let fingerprint = ReviewVerdict.fingerprint(snapshot.discussions),
              let key = try? verdictContextKey(snapshot, origin: origin, configuration: configuration,
                  stoppedRepairRevision: stoppedRevision, workRevision: workRevision),
              let legacyKey = try? verdictContextKey(snapshot, origin: origin, configuration: configuration,
                  stoppedRepairRevision: stoppedRevision, workRevision: nil) else { return }
        attemptAccounts[snapshot.work] = snapshot.user.username
        let presentation = presentationContext(request: snapshot.request, fingerprint: fingerprint, configuration: configuration, workRevision: workRevision)
        discussionRoots[snapshot.work] = Dictionary(snapshot.drafts.compactMap { draft -> (Int, Int)? in
            guard let id = draft.id, let discussionID = draft.discussionID,
                  let root = snapshot.discussions.first(where: { $0.id == discussionID })?.notes.first?.id else { return nil }
            return (id, root)
        }, uniquingKeysWith: { first, _ in first })
        if (states[snapshot.work]?.phase == .checking || repairTasks[snapshot.work] != nil),
           presentationContexts[snapshot.work] == presentation { return }
        presentationContexts[snapshot.work] = presentation
        let previous = priorAttempts(snapshot: snapshot, origin: origin, configuration: configuration, key: key)
        guard permitted(snapshot, configuration: configuration) else { return }
        let knownOrigins = FollowUpVerificationStore.recoveryOrigins(work: snapshot.work,
            username: snapshot.user.username, settings: settings, in: directory)
        let matching = previous.filter { attempt in
            let legacyNegative = attempt.context?.key == legacyKey && attempt.phase != .verified
                && (attempt.assessment == nil || attempt.assessment?.drafts.contains { $0.state != .valid } == true)
                && attempt.context.map {
                    legacyRejectionIsCurrent($0, snapshot: snapshot, origins: knownOrigins)
                } == true
            return !(attempt.assessment == nil && attempt.retryAfter.map { $0 <= now() } == true)
                && (attempt.context?.key == key || legacyNegative) && attempt.context.map {
                discussionMatches(.init($0.discussionFingerprint), snapshot: snapshot)
                    // A failure without a semantic verdict is scoped to its evidence origin.
                    // Preserve in-flight checks across normalized publication of our own replies.
                    && (attempt.phase == .checking || attempt.assessment != nil
                        || $0.originID == nil || $0.originID == origin.verificationID)
            } == true
        }
        let known = matching.flatMap { $0.context?.drafts ?? [] }
        let selected = proposed.filter { id in
            guard let evidence = origin.drafts.first(where: { $0.id == id }) else { return false }
            return !known.contains(evidence)
        }.sorted()
        guard !selected.isEmpty else {
            if let running = states[snapshot.work], running.phase == .checking,
               tasks[snapshot.work]?.isCancelled == false,
               matching.contains(where: { $0.id == running.id && $0.phase == .checking }) {
                return
            }
            let requested = Set(proposed)
            let blocked = matching.first { attempt in
                attempt.context?.drafts.contains { requested.contains($0.id) } == true
            }
            let reason = ((blocked?.repairTerminal == true || blocked?.repairRetryAfter != nil) ? blocked?.reason : nil)
                ?? blocked?.assessment?.drafts.first { requested.contains($0.draftID) && $0.state != .valid }?.reason
                ?? blocked?.reason ?? String(localized: .DraftProofRecovery.draftProofRecoveryInterrupted)
            var restored = blocked ?? .init(id: key, phase: .blocked)
            restored.phase = .blocked; restored.reason = reason
            states[snapshot.work] = restored
            if let assessment = blocked?.assessment, assessment.drafts.contains(where: { $0.state != .valid }),
               let context = blocked?.context {
                let request = Request(snapshot: snapshot, origin: origin, draftIDs: proposed,
                    configuration: configuration, context: context, id: blocked?.id ?? key, stoppedRepairRunIDs: stoppedIDs, workRevision: workRevision)
                scheduleRepair(request, assessment: assessment)
            }
            return
        }
        let context = AttemptContext(key: key, discussionFingerprint: fingerprint,
            drafts: origin.drafts.filter { selected.contains($0.id) }, originID: origin.verificationID)
        let id = AICommentAssessmentStore.digest(key + "|" + fingerprint + "|" + selected.map(String.init).joined(separator: ",")
            + "|" + origin.verificationID.uuidString)
        let request = Request(snapshot: snapshot, origin: origin, draftIDs: selected,
            configuration: configuration, context: context, id: id, stoppedRepairRunIDs: stoppedIDs, workRevision: workRevision)
        let prior = previous.first {
            $0.id == id && $0.context?.key == context.key && $0.context?.originID == context.originID
                && $0.context?.drafts == context.drafts && $0.context?.discussionFingerprint == context.discussionFingerprint
        }
        tasks[snapshot.work]?.cancel()
        states[snapshot.work] = .init(id: id, phase: .checking, reason: prior?.reason, context: context,
            retryFailures: prior?.retryFailures, verifierFailures: prior?.verifierFailures,
            pendingAssessment: prior?.pendingAssessment)
        pending[snapshot.work] = request
        startNext()
    }

    func retry(work: AssistantAutomationRunner.MergeRequestWork, username: String) {
        _ = storedAttempts(work: work, username: username)
        guard !settings.persistenceDegraded.contains("draftProofRecoveryAttempts") else { return }
        settings.recordAutomationEvent(target: .mergeRequest(host: work.host, username: username, projectID: work.projectID, iid: work.iid),
            action: .verification, origin: .manual, state: .requested,
            message: String(localized: .DraftProofRecovery.draftProofRecoveryRetryRequested))
        tasks[work]?.cancel(); repairTasks[work]?.cancel(); pending.removeValue(forKey: work)
        states.removeValue(forKey: work); presentationContexts.removeValue(forKey: work); discussionRoots.removeValue(forKey: work)
        semanticCache.removeValue(forKey: work)
        do {
            let folders = attemptFolders(work: work, username: username)
            let generation = try JSONEncoder().encode(UUID())
            for folder in folders {
                if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
            }
            for folder in attemptWriteFolders(work: work, username: username) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try generation.write(to: folder.appending(path: "retry-generation.json"), options: .atomic)
            }
        } catch {
            markPersistenceFailure(work: work)
        }
    }

    func cancel(outsideScope scope: MRAutomationScope? = nil) {
        for work in Set(tasks.keys).union(repairTasks.keys).union(pending.keys).union(states.keys) {
            guard let username = pending[work]?.snapshot.user.username ?? settings.assistantHandoffs.first(where: { $0.key.work == work })?.key.username,
                  scope.map({ !$0.resolve(.mergeRequest(host: work.host, username: username, projectID: work.projectID, iid: work.iid)).active }) ?? true else { continue }
            tasks[work]?.cancel(); repairTasks[work]?.cancel(); pending.removeValue(forKey: work)
            states.removeValue(forKey: work); presentationContexts.removeValue(forKey: work); discussionRoots.removeValue(forKey: work)
            attemptAccounts.removeValue(forKey: work)
            semanticCache.removeValue(forKey: work)
        }
    }

    private func startNext() {
        while tasks.count < 2, let (work, request) = pending.first(where: { tasks[$0.key] == nil }) {
            pending.removeValue(forKey: work)
            tasks[work] = Task { [weak self] in
                guard let self else { return }
                defer { tasks.removeValue(forKey: work); startNext(); onChange?() }
                do {
                    // Persist before invoking the verifier; a restart cannot silently repeat it.
                    try Task.checkCancellation()
                    let attempt = states[work] ?? .init(id: request.id, phase: .checking)
                    try writeAttempt(attempt, request: request)
                    if attempt.reason == nil {
                        record(request, state: .queued, message: String(localized: .DraftProofRecovery.draftProofRecoveryChecking))
                    }
                    try await process(request)
                } catch {
                    guard !Task.isCancelled, let prior = states[work], prior.id == request.id else { return }
                    let reason: String
                    if let blocked = error as? Blocked { reason = blocked.reason }
                    else { reason = GlabService.redactWorkflowEvidence(String(localized: .DraftProofRecovery.draftProofRecoveryFailed) + " " + String(describing: error)) }
                    let priorFailures = prior.reason == reason ? prior.retryFailures ?? 0 : 0
                    let failureCount = min(max(priorFailures, 0), 3) + 1
                    var verifierFailures = prior.verifierFailures
                    if case DraftProofRecoveryVerifier.Failure.failed = error {
                        verifierFailures = min(max(verifierFailures ?? 0, 0), 1) + 1
                    }
                    let delay = canRetry(error, verifierFailures: verifierFailures ?? 0) ? Self.retryDelay(for: failureCount) : nil
                    states[work] = .init(id: request.id, phase: .blocked, reason: reason,
                        assessment: nil, context: request.context,
                        retryAfter: delay.map { now().addingTimeInterval($0) }, retryFailures: delay.map { _ in failureCount },
                        verifierFailures: verifierFailures, pendingAssessment: prior.pendingAssessment)
                    saveAttempt(states[work]!, request: request)
                    if reason != prior.reason { record(request, state: .failed, message: reason) }
                }
            }
        }
    }

    private func record(_ input: Request, state: MRAutomationEvent.State, message: String) {
        let snapshot = input.snapshot
        settings.recordAutomationEvent(target: .mergeRequest(host: snapshot.host, username: snapshot.user.username,
            projectID: snapshot.request.projectID, iid: snapshot.request.iid), action: .verification,
            origin: .automatic, state: state, message: message, jobID: input.origin.runID)
    }

    private struct Blocked: Error { let reason: String }
    private struct EvidenceAuthenticationUnavailable: Error {}
    private struct VerifierUnavailable: Error, CustomStringConvertible {
        var description: String { String(localized: .DraftProofRecovery.draftProofRecoveryUnavailable) }
    }

    private func canRetry(_ error: any Error, verifierFailures: Int) -> Bool {
        switch error {
        case let read as GlabError: read.isTransientReadFailure
        case is VerifierUnavailable, is EvidenceAuthenticationUnavailable, is AssistantUsageRunner.AccessError: true
        case DraftProofRecoveryVerifier.Failure.unavailable, ProcessRunner.RunError.timedOut: true
        case DraftProofRecoveryVerifier.Failure.failed: verifierFailures == 1
        default: false
        }
    }

    private static func retryDelay(for failures: Int) -> TimeInterval {
        ReadOnlyAssessmentRetry.cooldown * Double(1 << (min(max(failures, 1), 4) - 1))
    }
    private struct Prepared {
        let snapshot: Snapshot
        let files: [FollowUpVerification.FileEvidence]
        let assessment: DraftProofRecoveryVerifier.Assessment
        let model: String
        let head: String
        let fingerprint: String
    }

    private func scheduleRepair(_ input: Request, assessment: DraftProofRecoveryVerifier.Assessment) {
        guard settings.automaticWritesAllowed, repairTasks[input.snapshot.work] == nil, onNeedsRepair != nil,
              DraftReplyRepair.preparationAllowed(input.snapshot.request, configuration: input.configuration) else { return }
        let work = input.snapshot.work
        let policy = input.configuration.codingPolicy
        let scope = input.draftIDs.sorted()
        if let previous = states[work], previous.repairCodingPolicy == policy, previous.repairDraftIDs == scope,
           previous.repairTerminal == true || previous.repairRetryAfter.map({ $0 > now() }) == true {
            return
        }
        states[work]?.repairTerminal = nil
        states[work]?.repairExhausted = nil
        states[work]?.repairRetryAfter = nil
        states[work]?.repairCodingPolicy = policy
        states[work]?.repairDraftIDs = scope
        states[work]?.phase = .repairing
        repairTasks[work] = Task { [weak self] in
            guard let self else { return }
            var notify = false
            defer {
                let superseded = states[work].map { $0.id != input.id } == true
                repairTasks.removeValue(forKey: work)
                if notify || superseded { onChange?() }
            }
            do {
                guard current(input), let launch = onNeedsRepair else { throw CancellationError() }
                var live = try await ReadOnlyAssessmentRetry.run(isCurrent: { current(input) }, wait: retryWait) {
                    try await fetch(input.snapshot)
                }
                guard current(input), sameContext(input.snapshot, live),
                      matchesOwnership(live, origin: input.origin, draftIDs: input.draftIDs) else {
                    throw Blocked(reason: String(localized: .DraftProofRecovery.draftProofRecoveryChanged))
                }
                live.assessedStoppedRepairRunIDs = input.stoppedRepairRunIDs
                live.assessedWorkRevision = input.workRevision
                let scoped = DraftProofRecoveryVerifier.Assessment(drafts: assessment.drafts.filter { input.draftIDs.contains($0.draftID) })
                let result = await DraftReplyRepair.dispatch(snapshot: live, origin: input.origin, assessment: scoped,
                    settings: settings, directory: directory, launch: launch)
                guard !Task.isCancelled, states[work]?.id == input.id,
                      permitted(input.snapshot, configuration: input.configuration) else { return }
                switch result {
                case .working: states[work]?.phase = .repairing
                case .blocked(let reason):
                    states[work]?.phase = .blocked; states[work]?.reason = reason
                    states[work]?.repairTerminal = true
                    if let state = states[work] { saveAttempt(state, request: input) }
                    notify = true
                case .exhausted:
                    let reason = String(localized: .DraftProofRecovery.draftReplyRepairExhausted)
                    states[work]?.phase = .blocked
                    states[work]?.reason = reason
                    states[work]?.repairTerminal = true
                    states[work]?.repairExhausted = true
                    if let state = states[work] { saveAttempt(state, request: input) }
                    record(input, state: .failed, message: reason)
                    notify = true
                }
            } catch {
                guard !Task.isCancelled, states[work]?.id == input.id else { return }
                states[work]?.phase = .blocked
                states[work]?.reason = (error as? Blocked)?.reason ?? GlabService.redactWorkflowEvidence(String(describing: error))
                states[work]?.repairTerminal = error is Blocked || error is CancellationError
                states[work]?.repairRetryAfter = error is Blocked || error is CancellationError
                    ? nil : now().addingTimeInterval(ReadOnlyAssessmentRetry.cooldown)
                if let state = states[work] { saveAttempt(state, request: input) }
                notify = true
            }
        }
    }

    private func retryEvidenceReads<Value>(_ input: Request, read: @MainActor () async throws -> Value) async throws -> Value {
        let result: Result<Value, any Error> = try await ReadOnlyAssessmentRetry.run(isCurrent: { current(input) }, wait: retryWait) {
            do { return .success(try await read()) }
            catch let error as GlabError where error.isTransientReadFailure { throw error }
            catch { return .failure(error) }
        }
        return try result.get()
    }

    private func evidenceHash(_ snapshot: Snapshot, file: FollowUpVerification.FileEvidence) async throws -> String {
        do { return try await hashFile(snapshot, file) }
        catch let error as GlabError where error.isNotFound {
            throw Blocked(reason: String(localized: .DraftProofRecovery.draftProofRecoveryFileMissing))
        }
    }

    private func readCurrentEvidence(_ input: Request) async throws -> (Snapshot, [FollowUpVerification.FileEvidence], String) {
        let snapshot = input.snapshot
        let live = try await fetch(snapshot)
        guard current(input), sameContext(snapshot, live), pipelineEvidence(snapshot.request) == pipelineEvidence(live.request),
              matchesOwnership(live, origin: input.origin, draftIDs: input.draftIDs) else {
            throw Blocked(reason: String(localized: .DraftProofRecovery.draftProofRecoveryChanged))
        }
        var files: [FollowUpVerification.FileEvidence] = []
        for file in input.origin.files {
            let hash = try await evidenceHash(live, file: file)
            guard current(input) else { throw CancellationError() }
            files.append(.init(path: file.path, sha256: hash))
        }
        guard let head = live.request.sha,
              FollowUpVerificationStore.validRecoveryEvidence(headSHA: head, files: files, origin: input.origin) else {
            throw Blocked(reason: String(localized: .DraftProofRecovery.draftProofRecoverySourceChanged))
        }
        return (live, files, head)
    }

    private func prepare(_ input: Request) async throws -> Prepared {
        let snapshot = input.snapshot
        let (live, files, head) = try await retryEvidenceReads(input) { try await readCurrentEvidence(input) }
        let model = input.configuration.assistant == .codex
            ? input.configuration.codexVerificationModel.rawValue : input.configuration.claudeVerificationModel.rawValue
        guard await AssistantJobJournal.loadKey() else { throw EvidenceAuthenticationUnavailable() }
        guard current(input) else { throw CancellationError() }
        let assessment: DraftProofRecoveryVerifier.Assessment
        if let pending = states[snapshot.work]?.pendingAssessment,
           let authentication = pending.authentication,
           AssistantJobJournal.authenticatedEvidence(authentication, context: Self.pendingAssessmentDomain)
            == (try pendingAssessmentDigest(pending, request: input)) {
            guard pending.headSHA == head, pending.files == files else {
                throw Blocked(reason: String(localized: .DraftProofRecovery.draftProofRecoverySourceChanged))
            }
            try DraftProofRecoveryVerifier.validate(pending.assessment, draftIDs: input.draftIDs)
            assessment = pending.assessment
        } else if let cached = semanticCache[snapshot.work], cached.0 == input.id { assessment = cached.1 }
        else {
            let available = if let assistant = input.configuration.selectedAssistant { await canAutomate(assistant) } else { false }
            guard current(input) else { throw CancellationError() }
            guard available else { throw VerifierUnavailable() }
            let target = MRAutomationScope.Target.mergeRequest(host: live.host, username: live.user.username,
                projectID: live.request.projectID, iid: live.request.iid)
            // Restart the active read only. An edit cannot solicit a second vote on a completed proof.
            assessment = try await settings.agentContextVerifications.run(for: target) { [self] _ in
                guard current(input) else { throw CancellationError() }
                return try await verify(.init(snapshot: live, origin: input.origin, draftIDs: input.draftIDs,
                    currentFiles: files, thinking: input.configuration.verificationThinking,
                    configuration: settings.automation, agentContext: settings.agentContextText(for: target)),
                    input.configuration.assistant, model)
            }
            try DraftProofRecoveryVerifier.validate(assessment, draftIDs: input.draftIDs)
            guard current(input) else { throw CancellationError() }
            semanticCache[snapshot.work] = (input.id, assessment)
        }
        guard current(input) else { throw CancellationError() }
        // A verifier response is durable before final I/O, but is not a completed proof or rejection yet.
        var pending = PendingAssessment(assessment: assessment, headSHA: head, files: files)
        pending.authentication = try AssistantJobJournal.sealEvidence(pendingAssessmentDigest(pending, request: input),
            context: Self.pendingAssessmentDomain)
        states[snapshot.work]?.pendingAssessment = pending
        try writeAttempt(states[snapshot.work]!, request: input)
        let (final, fingerprint) = try await retryEvidenceReads(input) { try await revalidate(input, files: files) }
        return Prepared(snapshot: final, files: files, assessment: assessment, model: model, head: head, fingerprint: fingerprint)
    }

    private func revalidate(_ input: Request, files: [FollowUpVerification.FileEvidence]) async throws -> (Snapshot, String) {
        let snapshot = input.snapshot
        let final = try await fetch(snapshot)
        guard current(input), sameContext(snapshot, final), matchesOwnership(final, origin: input.origin, draftIDs: input.draftIDs),
              pipelineEvidence(snapshot.request) == pipelineEvidence(final.request),
              let fingerprint = ReviewVerdict.fingerprint(final.discussions) else {
            throw Blocked(reason: String(localized: .DraftProofRecovery.draftProofRecoveryChanged))
        }
        for file in files {
            guard try await evidenceHash(final, file: file) == file.sha256, current(input) else {
                throw Blocked(reason: String(localized: .DraftProofRecovery.draftProofRecoverySourceChanged))
            }
        }
        return (final, fingerprint)
    }

    private func pendingAssessmentDigest(_ pending: PendingAssessment, request: Request) throws -> Data {
        let snapshot = request.snapshot
        let payload = try JSONEncoder.sorted.encode(PendingAssessmentBinding(host: snapshot.host,
            projectID: snapshot.request.projectID, iid: snapshot.request.iid,
            username: snapshot.user.username, userID: snapshot.user.id, origin: request.origin,
            attemptID: request.id, context: request.context, assessment: pending.assessment,
            headSHA: pending.headSHA, files: pending.files))
        return Data(SHA256.hash(data: payload))
    }

    private func process(_ input: Request) async throws {
        let snapshot = input.snapshot
        let prepared = try await prepare(input)
        let assessment = prepared.assessment
        states[snapshot.work]?.assessment = assessment
        try writeAttempt(states[snapshot.work]!, request: input)
        let valid = assessment.drafts.filter { $0.state == .valid }.map(\.draftID)
        let rejection = assessment.drafts.first { $0.state != .valid }
        guard !valid.isEmpty else {
            let reason = rejection.map { GlabService.redactWorkflowEvidence($0.reason) }
                ?? String(localized: .DraftProofRecovery.draftProofRecoveryFailed)
            states[snapshot.work] = .init(id: input.id, phase: .blocked, reason: reason, assessment: assessment, context: input.context)
            try writeAttempt(states[snapshot.work]!, request: input)
            record(input, state: .failed, message: reason)
            scheduleRepair(input, assessment: assessment)
            return
        }
        let final = prepared.snapshot
        let assessmentID = UUID()
        let proof = FollowUpVerificationStore.recoveredProof(origin: input.origin, assessmentID: assessmentID,
            fingerprint: prepared.fingerprint, semanticContext: final.request.semanticContextFingerprint,
            recoveryContext: final.request.draftProofRecoveryContextFingerprint, draftIDs: valid, headSHA: prepared.head, files: prepared.files)
        _ = await AssistantJobJournal.loadKey()
        guard current(input) else { throw CancellationError() }
        try FollowUpVerificationStore.persistRecovery(.init(version: 3, attemptID: input.id, assessmentID: assessmentID,
            assistant: input.configuration.assistant, model: prepared.model, origin: input.origin, proof: proof,
            assessment: assessment, requestedDraftIDs: input.draftIDs, workRevision: input.workRevision),
            work: snapshot.work, username: snapshot.user.username, in: directory)
        if let rejection {
            let reason = GlabService.redactWorkflowEvidence(rejection.reason)
            states[snapshot.work] = .init(id: input.id, phase: .blocked, reason: reason, assessment: assessment, context: input.context)
            try writeAttempt(states[snapshot.work]!, request: input)
            record(input, state: .blocked, message: reason)
            scheduleRepair(input, assessment: assessment)
        } else {
            states[snapshot.work] = .init(id: input.id, phase: .verified, assessment: assessment, context: input.context)
            try writeAttempt(states[snapshot.work]!, request: input)
            record(input, state: .completed, message: String(localized: .DraftProofRecovery.draftProofRecoveryCompleted))
        }
    }

    private func current(_ input: Request) -> Bool {
        !Task.isCancelled && states[input.snapshot.work]?.id == input.id
            && permitted(input.snapshot, configuration: input.configuration)
            && FollowUpVerificationStore.recoveryWorkRevision(work: input.snapshot.work,
                username: input.snapshot.user.username, settings: settings) == input.workRevision
            && FollowUpVerificationStore.recoveryWorkIsSettled(origin: input.origin, work: input.snapshot.work,
                username: input.snapshot.user.username, settings: settings)
            && FollowUpVerificationStore.recoveryOrigins(work: input.snapshot.work, username: input.snapshot.user.username,
                settings: settings, in: directory).contains(input.origin)
    }

    private func permitted(_ snapshot: Snapshot, configuration: AutomationSettings) -> Bool {
        let target = MRAutomationScope.Target.mergeRequest(host: snapshot.host, username: snapshot.user.username,
            projectID: snapshot.request.projectID, iid: snapshot.request.iid)
        return settings.automaticWritesAllowed && accountIsCurrent(snapshot)
            && configuration.preservingScope(from: settings.automation) == settings.automation
            && settings.automation.hasAutomaticActionConsent
            && settings.automation.allowFollowUpPush
            && (settings.publicationPolicy(for: target).hasAutomaticPublication
                || DraftReplyRepair.preparationAllowed(snapshot.request, configuration: settings.automation))
            && settings.automation.scope.permits(snapshot.request, host: snapshot.host, username: snapshot.user.username)
            && !settings.ignoredMergeRequests.contains(target)
    }

    private func matchesOwnership(_ snapshot: Snapshot, origin: FollowUpVerification, draftIDs: [Int]) -> Bool {
        settings.automation.scope.permits(snapshot.request, host: snapshot.host, username: snapshot.user.username)
            && snapshot.request.webURL.isGitLabMergeRequest(host: snapshot.host, iid: snapshot.request.iid)
            && snapshot.request.isOpen && settings.owns(snapshot.request, userID: snapshot.user.id)
            && snapshot.branchHead == snapshot.request.sha && draftIDs.allSatisfy { draftID in
                let matching = snapshot.drafts.filter { $0.id == draftID }
                return matching.count == 1 && AutomaticPublicationPolicy.safeForAutomaticPublication(matching[0])
                    && origin.owns(matching[0], request: snapshot.request, host: snapshot.host, user: snapshot.user)
            }
    }

    private func sameContext(_ original: Snapshot, _ live: Snapshot) -> Bool {
        let recorded = original.evidenceContext
        let current = live.evidenceContext
        return recorded.binds(to: current, policy: .accountAndRequest)
            && recorded.binds(to: current, policy: .draftRecovery)
            && live.user.id == original.user.id && live.request.webURL == original.request.webURL
            && live.branchHead == original.branchHead && live.request.isOpen && settings.owns(live.request, userID: original.user.id)
            && live.request.sourceProjectID == original.request.sourceProjectID
            && live.request.sourceBranch == original.request.sourceBranch
            && ReviewVerdict.discussionContentDigest(original.discussions).map { discussionMatches($0, snapshot: live) } == true
    }

    private func attemptFolder(work: AssistantAutomationRunner.MergeRequestWork, username: String) -> URL {
        FollowUpVerificationStore.recordURL(kind: "follow-up-proof-recovery-attempts", work: work, username: username, in: directory).deletingPathExtension()
    }

    private func attemptFolders(work: AssistantAutomationRunner.MergeRequestWork, username: String) -> [URL] {
        let id = settings.authenticatedAccountID(host: work.host, username: username)
        let account = GitLabAccountIdentity(host: work.host, username: username, userID: id)
        let aliases = settings.unambiguousLegacyUsernames(for: account).sorted()
        return ((id.map { ["id:\($0)"] } ?? []) + aliases).map { attemptFolder(work: work, username: $0) }
    }

    private func attemptWriteFolders(work: AssistantAutomationRunner.MergeRequestWork, username: String) -> [URL] {
        let id = settings.authenticatedAccountID(host: work.host, username: username)
        return ((id.map { ["id:\($0)"] } ?? []) + [username]).map { attemptFolder(work: work, username: $0) }
    }

    private func retryGeneration(work: AssistantAutomationRunner.MergeRequestWork, username: String) -> Data? {
        for folder in attemptFolders(work: work, username: username) {
            if let data = try? Data(contentsOf: folder.appending(path: "retry-generation.json")) { return data }
        }
        return nil
    }
    private func pipelineEvidence(_ request: GitLabMergeRequest) -> String {
        (try? JSONEncoder.sorted.encode(request.headPipeline)).map { String(decoding: $0, as: UTF8.self) } ?? "unknown"
    }

    private func stoppedRepairRuns(snapshot: Snapshot, draftIDs: [Int]) -> [AssistantAutomationRunner.Handoff] {
        settings.assistantHandoffs.filter { job in
            guard job.key.work == snapshot.work,
                  settings.handoffMatchesAccount(job, host: snapshot.host, username: snapshot.user.username),
                  job.workflow == .followUp, job.followUpPushAllowed == true,
                  let repair = job.draftRepair, job.key.assistant == repair.assistant,
                  job.expectedHeadSHA == repair.headSHA, let execution = job.execution,
                  DraftReplyRepair.canAutomaticallyRecover(execution),
                  execution.finishedAt != nil, draftIDs.contains(repair.draftID) else { return false }
            return snapshot.drafts.contains { draft in
                draft.id == repair.draftID && AICommentAssessmentStore.digest(draft.note ?? "") == repair.bodySHA256
                    && repair.origin.owns(draft, request: snapshot.request, host: snapshot.host, user: snapshot.user)
            }
        }.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    private func verdictContextKey(_ snapshot: Snapshot, origin: FollowUpVerification, configuration: AutomationSettings,
                                   stoppedRepairRevision: String, workRevision: String?) throws -> String {
        let epoch = retryGeneration(work: snapshot.work, username: snapshot.user.username) ?? Data()
        let model = configuration.assistant == .codex ? configuration.codexVerificationModel.rawValue : configuration.claudeVerificationModel.rawValue
        // Publication policy and unrelated scope adoption do not alter a claim's truth.
        return AICommentAssessmentStore.digest("draft-verdict-v1|\(snapshot.host)|\(snapshot.user.id)|\(origin.username)"
            + "|\(snapshot.request.sha ?? "")|\(snapshot.branchHead)|\(snapshot.request.draftProofRecoveryContextFingerprint)"
            + "|\(configuration.assistant.rawValue)|\(model)|\(DraftProofRecoveryVerifier.criteriaVersion)"
            + "|" + pipelineEvidence(snapshot.request) + "|" + AICommentAssessmentStore.digest(String(decoding: epoch, as: UTF8.self))
            + (workRevision.map { "|work:" + $0 } ?? "")
            + (stoppedRepairRevision.isEmpty ? "" : "|stopped-repairs:" + AICommentAssessmentStore.digest(stoppedRepairRevision)))
    }

    private func discussionMatches(_ fingerprint: DiscussionContentDigest, snapshot: Snapshot) -> Bool {
        ReviewVerdict(version: 1, host: snapshot.host, projectID: snapshot.request.projectID, iid: snapshot.request.iid,
            headSHA: snapshot.request.sha ?? "", verdict: .noObjections, discussionFingerprint: fingerprint.rawValue)
            .covers(head: snapshot.request.sha ?? "", discussions: snapshot.discussions, reviewerID: snapshot.user.id,
                publishedDrafts: ReviewVerdictStore.seenDrafts(host: snapshot.host, projectID: snapshot.request.projectID,
                    iid: snapshot.request.iid, in: verdictDirectory))
    }

    private func markPersistenceFailure(work: AssistantAutomationRunner.MergeRequestWork) {
        var state = states[work] ?? .init(id: "persistence", phase: .blocked)
        state.phase = .blocked
        state.reason = String(localized: .Settings.settingsPersistenceActionBlocked)
        state.retryAfter = nil
        state.repairRetryAfter = nil
        state.repairTerminal = true
        states[work] = state
        settings.recordPersistenceFailure("draftProofRecoveryAttempts")
        onChange?()
    }

    private func storedAttempts(work: AssistantAutomationRunner.MergeRequestWork, username: String) -> [Attempt] {
        var seen: Set<String> = []
        return attemptFolders(work: work, username: username).flatMap { folder in
            storedAttempts(work: work, in: folder)
        }.filter { seen.insert($0.id).inserted }
    }

    private func storedAttempts(work: AssistantAutomationRunner.MergeRequestWork, in folder: URL) -> [Attempt] {
        let paths: [URL]
        do {
            let values = try folder.resourceValues(forKeys: [.isSymbolicLinkKey])
            guard values.isSymbolicLink == false else { throw CocoaError(.coderReadCorrupt) }
            paths = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return []
        } catch {
            markPersistenceFailure(work: work)
            return []
        }
        do {
            var attempts: [Attempt] = []
            for path in paths.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where path.pathExtension == "json" {
                let values = try path.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
                guard values.isSymbolicLink == false, values.isRegularFile == true,
                      let size = values.fileSize, size < 250_000 else { throw CocoaError(.coderReadCorrupt) }
                let data = try Data(contentsOf: path)
                if path.lastPathComponent == "retry-generation.json" {
                    _ = try JSONDecoder().decode(UUID.self, from: data)
                    continue
                }
                let record = try JSONDecoder().decode(Attempt.self, from: data)
                guard record.id == path.deletingPathExtension().lastPathComponent else { throw CocoaError(.coderReadCorrupt) }
                attempts.append(record)
            }
            return attempts
        } catch {
            // Do not reinterpret an unreadable rejection/reservation as a fresh attempt.
            markPersistenceFailure(work: work)
            return []
        }
    }

    private func legacyRejectionIsCurrent(_ context: AttemptContext, snapshot: Snapshot,
                                          origins: [FollowUpVerification]) -> Bool {
        let candidates = origins.filter { origin in
            if let id = context.originID { return origin.verificationID == id }
            return context.drafts.contains { origin.drafts.contains($0) }
        }
        // An old rejection must not borrow the timestamp of a newer seal of the same body.
        return !candidates.isEmpty && candidates.allSatisfy {
            FollowUpVerificationStore.legacyRecoveryIsCurrent(origin: $0, work: snapshot.work,
                username: snapshot.user.username, settings: settings, in: directory)
        }
    }

    private func priorAttempts(snapshot: Snapshot, origin: FollowUpVerification, configuration: AutomationSettings, key: String) -> [Attempt] {
        var attempts = storedAttempts(work: snapshot.work, username: snapshot.user.username)
        guard retryGeneration(work: snapshot.work, username: snapshot.user.username) == nil else { return attempts }
        let model = configuration.assistant == .codex ? configuration.codexVerificationModel.rawValue : configuration.claudeVerificationModel.rawValue
        for record in FollowUpVerificationStore.recoveryRecords(work: snapshot.work, username: snapshot.user.username,
            settings: settings, in: directory) {
            guard attempts.first(where: { $0.id == record.attemptID })?.context == nil,
                  record.assistant == configuration.assistant, record.model == model,
                  record.proof.userID == snapshot.user.id,
                  record.proof.evidenceContext.binds(to: snapshot.evidenceContext, policy: .draftRecovery),
                  let fingerprint = record.proof.evidenceContext.discussionContent,
                  discussionMatches(fingerprint, snapshot: snapshot) else { continue }
            let scope = record.requestedDraftIDs ?? record.origin.drafts.map(\.id)
            let rejected = record.assessment.drafts.first { $0.state != .valid }
            let context = AttemptContext(key: key, discussionFingerprint: fingerprint.rawValue,
                drafts: record.origin.drafts.filter { scope.contains($0.id) })
            let imported = Attempt(id: record.attemptID, phase: rejected == nil ? .verified : .blocked,
                reason: rejected?.reason, assessment: record.assessment, context: context)
            persistAttempt(imported, work: snapshot.work, username: snapshot.user.username)
            attempts.removeAll { $0.id == record.attemptID }; attempts.append(imported)
        }
        // Old failed/interrupted records lacked scope and context metadata. Migrate
        // them conservatively once; never turn missing historical evidence into another try.
        let knownOrigins = FollowUpVerificationStore.recoveryOrigins(work: snapshot.work,
            username: snapshot.user.username, settings: settings, in: directory)
        for legacy in attempts where legacy.context == nil && snapshot.request.sha == origin.headSHA {
            let context = AttemptContext(key: key, discussionFingerprint: ReviewVerdict.fingerprint(snapshot.discussions) ?? "",
                drafts: origin.drafts)
            guard legacyRejectionIsCurrent(context, snapshot: snapshot, origins: knownOrigins) else { continue }
            var imported = legacy; imported.context = context
            persistAttempt(imported, work: snapshot.work, username: snapshot.user.username)
            if let index = attempts.firstIndex(where: { $0.id == legacy.id }) { attempts[index] = imported }
        }
        return attempts
    }

    @discardableResult
    private func persistAttempt(_ attempt: Attempt, work: AssistantAutomationRunner.MergeRequestWork, username: String) -> Bool {
        // Recheck before every replacement, including corruption arriving after scheduling.
        _ = storedAttempts(work: work, username: username)
        guard !settings.persistenceDegraded.contains("draftProofRecoveryAttempts") else { return false }
        do {
            let data = try JSONEncoder().encode(attempt)
            for folder in attemptWriteFolders(work: work, username: username) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try data.write(to: folder.appending(path: "\(attempt.id).json"), options: .atomic)
            }
            return true
        } catch {
            markPersistenceFailure(work: work)
            return false
        }
    }

    @discardableResult
    private func saveAttempt(_ attempt: Attempt, request: Request) -> Bool {
        var bound = attempt
        bound.context = request.context
        if bound.phase == .checking, bound.assessment == nil {
            bound.retryAfter = now().addingTimeInterval(Self.retryDelay(for: bound.retryFailures ?? 1))
        }
        return persistAttempt(bound, work: request.snapshot.work, username: request.snapshot.user.username)
    }

    private func writeAttempt(_ attempt: Attempt, request: Request) throws {
        guard saveAttempt(attempt, request: request) else {
            throw Blocked(reason: String(localized: .Settings.settingsPersistenceActionBlocked))
        }
    }

}

private extension JSONEncoder {
    static var sorted: JSONEncoder { let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]; return encoder }
}
