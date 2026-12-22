import Foundation
import Observation

/// Owns feedback preflight attempts only. Admitted execution and replay budgets remain durable owners' work.
@MainActor @Observable
final class MRFeedbackLaunchCoordinator {
    typealias Item = MergeRequestAttentionMonitor.Item
    typealias Outcome = TodoAutomationService.FeedbackPreparationOutcome
    struct Account: Hashable {
        let host: String
        let username: String
        let revision: UInt64
    }
    struct Context {
        let source: MergeRequestDependencySummary.Context
        let semanticContext: String
        let authorID: Int
        let authorUsername: String
        let assigneeIdentities: Set<GitLabAuthenticatedUser>
        let draft: Bool?
        let noteIDs: [Int]
        let discussionFingerprint: String?
        let noteRevisions: [Int: String]?
        let configuration: AutomationSettings
        let decisionRevision: String?

        init(request: GitLabMergeRequest, noteIDs: [Int], fingerprint: String?,
             notes: [GitLabMergeRequestDiscussion.Note]? = nil, configuration: AutomationSettings,
             decisionRevision: String? = nil) {
            source = .init(request); semanticContext = request.semanticContextFingerprint
            authorID = request.author.id; authorUsername = request.author.username; draft = request.draft
            assigneeIdentities = request.assigneeIdentities
            self.noteIDs = Array(Set(noteIDs)).sorted(); discussionFingerprint = fingerprint
            noteRevisions = notes.map { notes in
                Dictionary(notes.compactMap { note -> (Int, String)? in
                    guard let id = note.id, noteIDs.contains(id), let revision = IgnoredFeedbackSuggestion.revision(of: note) else { return nil }
                    return (id, revision)
                }, uniquingKeysWith: { first, _ in first })
            }
            self.configuration = configuration; self.decisionRevision = decisionRevision
        }
        func isSameOperation(as other: Context) -> Bool {
            guard source == other.source, semanticContext == other.semanticContext, authorID == other.authorID,
                  authorUsername == other.authorUsername, draft == other.draft, noteIDs == other.noteIDs,
                  discussionFingerprint == other.discussionFingerprint, configuration == other.configuration,
                  decisionRevision == other.decisionRevision else { return false }
            if let noteRevisions, let otherRevisions = other.noteRevisions { return noteRevisions == otherRevisions }
            // A known full snapshot has one identity across raw and verified entry points.
            return discussionFingerprint != nil || noteRevisions == other.noteRevisions
        }
        func matches(_ item: Item, configuration: AutomationSettings, decisionRevision: String?) -> Bool {
            guard let request = item.mergeRequest,
                  source == .init(request), semanticContext == request.semanticContextFingerprint,
                  authorID == request.author.id, authorUsername == request.author.username, assigneeIdentities == request.assigneeIdentities, draft == request.draft,
                  self.configuration == configuration, self.decisionRevision == decisionRevision,
                  discussionFingerprint == item.observedDiscussionFingerprint,
                  Set(noteIDs).isSubset(of: Set(item.feedback.compactMap(\.id))) else { return false }
            if let noteRevisions {
                return noteRevisions == Context(request: request, noteIDs: noteIDs, fingerprint: item.observedDiscussionFingerprint,
                    notes: item.feedback, configuration: configuration, decisionRevision: decisionRevision).noteRevisions
            }
            return true
        }
    }
    struct Failure {
        let account: Account
        let context: Context
        func matches(_ item: Item, host: String, username: String, revision: UInt64, configuration: AutomationSettings,
                     decisionRevision: String? = nil) -> Bool {
            account == .init(host: host, username: username, revision: revision)
                && context.matches(item, configuration: configuration, decisionRevision: decisionRevision)
        }
    }
    private struct Key: Hashable { let account: Account; let id: Item.ID }
    private struct Attempt { let id: UUID; let key: Key; let context: Context }
    private enum Phase { case preparing, failed }
    private struct Operation { let attempt: Attempt; var phase: Phase }
    private var operations: [Key: Operation] = [:]
    private var exhausted: [Key: Context] = [:]
    private var checking: Set<UUID> = []
    private let settings: SettingsManager
    private let glab: GlabService
    private let automation: TodoAutomationService
    private let inbox: InboxTodoStore
    private let providers: AssistantDependencyMonitor
    private let health: AssistantCLIHealthStore
    private let residualLookup: @MainActor (GitLabMergeRequest, String) -> AuthorFeedbackResidual?

    init(settings: SettingsManager, glab: GlabService, automation: TodoAutomationService, inbox: InboxTodoStore,
         providers: AssistantDependencyMonitor, health: AssistantCLIHealthStore,
         residualLookup: @escaping @MainActor (GitLabMergeRequest, String) -> AuthorFeedbackResidual? = { _, _ in nil }) {
        self.settings = settings; self.glab = glab; self.automation = automation; self.inbox = inbox
        self.providers = providers; self.health = health; self.residualLookup = residualLookup
    }
    private var account: Account? {
        guard let host = glab.resolvedHost, let username = glab.currentUsername else { return nil }
        return .init(host: host, username: username, revision: glab.accountRevision)
    }
    var failures: [Failure] {
        operations.values.compactMap { operation in
            let attempt = operation.attempt
            guard attempt.key.account == account, case .failed = operation.phase,
                  attempt.context.configuration == settings.automation,
                  attempt.context.decisionRevision == decisionRevision(account: attempt.key.account, id: attempt.key.id) else { return nil }
            return .init(account: operation.attempt.key.account, context: operation.attempt.context)
        }
    }
    private func work(_ account: Account, _ id: Item.ID) -> AssistantAutomationRunner.MergeRequestWork {
        .init(host: account.host, projectID: id.projectID, iid: id.iid)
    }
    private func decisionRevision(account: Account, id: Item.ID) -> String? {
        AssistantAutomationRunner.feedbackDecisionRevision(work: work(account, id), username: account.username, settings: settings)
    }
    private func noteIDs(for item: Item, account: Account) -> [Int] {
        let notes = TodoAutomationEvent.feedbackWithoutTodo(item.verifiedFeedback.outstandingNotes, todos: inbox.allTodos,
            host: account.host, projectID: item.id.projectID, iid: item.id.iid, username: account.username).compactMap(\.id)
        var manualDecisions: Set<Int> = []
        if let status = item.authorFeedbackStatus, let request = item.authoredRequest,
           status.phase == .complete || status.phase == .waitingPublication,
           status.head == request.sha, status.semanticContextFingerprint == request.semanticContextFingerprint,
           status.fingerprint == item.observedDiscussionFingerprint {
            manualDecisions = Set(status.findings.compactMap {
                $0.manualDecision?.isValid == true ? ($0.sourceNoteID ?? $0.id) : nil
            })
        }
        return AssistantAutomationRunner.unhandledFeedback(notes.filter { !manualDecisions.contains($0) },
            work: work(account, item.id), username: account.username, settings: settings)
    }
    func automaticallyHandlesFeedback(_ item: Item) -> Bool {
        guard settings.automaticWritesAllowed, let account, let request = item.authoredRequest,
              request.isOpen, settings.owns(request, username: account.username),
              item.url.isGitLabMergeRequest(host: account.host, iid: item.id.iid),
              settings.effectiveAutomationScope.permits(request, host: account.host, username: account.username) else { return false }
        let rule = settings.automation.workflowRules[.newDiscussion], feedback = settings.automation.authorFeedback
        return feedback.runner == .assistant && feedback.isConfigured && feedback.includes(project: item.url.gitLabProjectPath)
            && (feedback.isEnabled || (rule.mode == .assistant && rule.includes(request)))
    }

    func retryMessage(for item: Item) -> MRCardMessage? {
        guard let account, automaticallyHandlesFeedback(item),
              let context = exhausted[.init(account: account, id: item.id)],
              context.matches(item, configuration: settings.automation,
                decisionRevision: decisionRevision(account: account, id: item.id)) else { return nil }
        return .localized(.AssistantRetry.assistantRetryFollowUpExhausted)
    }
    func action(for item: Item) -> TodoAutomationService.ActionState? {
        guard let account, inbox.host == account.host, let request = item.authoredRequest,
              settings.owns(request, username: account.username), item.url.isGitLabMergeRequest(host: account.host, iid: item.id.iid),
              let assistant = settings.automation.selectedAssistant,
              providers.available.contains(assistant), health.hold(for: assistant) == nil else { return nil }
        let rule = settings.automation.authorFeedback
        guard rule.runner == .assistant, rule.isConfigured, rule.includes(project: item.url.gitLabProjectPath) else { return nil }
        let operation = operations[.init(account: account, id: item.id)]
        if let operation, case .preparing = operation.phase { return .running }
        guard !noteIDs(for: item, account: account).isEmpty else { return nil }
        let target = MRAutomationScope.Target.mergeRequest(host: account.host, username: account.username,
            projectID: item.id.projectID, iid: item.id.iid)
        if settings.hasDecisionCheck(for: target) { return .running }
        if let operation, case .failed = operation.phase,
           operation.attempt.context.matches(item, configuration: settings.automation,
               decisionRevision: decisionRevision(account: account, id: item.id)) { return .failed }
        return .ready(.assistant)
    }
    private func begin(account: Account, id: Item.ID, context: Context, manual: Bool) -> Attempt? {
        guard self.account == account else { return nil }
        let key = Key(account: account, id: id)
        if let operation = operations[key] {
            if case .preparing = operation.phase { return nil }
            if !manual, case .failed = operation.phase, operation.attempt.context.isSameOperation(as: context) { return nil }
        }
        // Command boundary only: reading ActionState never cleans or dispatches anything.
        operations = operations.filter { $0.key.account == account }
        exhausted = exhausted.filter { $0.key.account == account }
        let attempt = Attempt(id: UUID(), key: key, context: context)
        operations[key] = .init(attempt: attempt, phase: .preparing)
        return attempt
    }
    private func owns(_ attempt: Attempt) -> Bool {
        account == attempt.key.account && operations[attempt.key]?.attempt.id == attempt.id
    }
    private func discardPreparing(_ attempt: Attempt) {
        guard owns(attempt), let operation = operations[attempt.key], case .preparing = operation.phase else { return }
        operations[attempt.key] = nil
    }
    private func finish(_ attempt: Attempt, outcome: Outcome) {
        guard owns(attempt) else { return }
        if outcome == .notAdmitted(.retryBudgetExhausted), attempt.context.configuration == settings.automation,
           attempt.context.decisionRevision == decisionRevision(account: attempt.key.account, id: attempt.key.id) {
            let previous = exhausted.updateValue(attempt.context, forKey: attempt.key)
            if previous?.isSameOperation(as: attempt.context) != true {
                let account = attempt.key.account, id = attempt.key.id
                settings.recordAutomationEvent(target: .mergeRequest(host: account.host, username: account.username,
                    projectID: id.projectID, iid: id.iid), action: .retry, origin: .automatic, state: .blocked,
                    message: String(localized: .AssistantRetry.assistantRetryFollowUpExhausted))
            }
        } else {
            exhausted.removeValue(forKey: attempt.key)
        }
        // Neither admission nor a silent guard return is a new error or an admission cache.
        // Existing command sources and durable guards decide any later command.
        operations[attempt.key] = nil
    }
    private func fail(_ attempt: Attempt) {
        guard owns(attempt), settings.automation == attempt.context.configuration,
              attempt.context.decisionRevision == decisionRevision(account: attempt.key.account, id: attempt.key.id) else { return }
        operations[attempt.key]?.phase = .failed
    }

    func runAttentionFeedback(for item: Item, manual: Bool = true) async {
        guard manual || settings.automaticWritesAllowed,
              let action = action(for: item), action == .ready(.assistant) || action == .failed,
              let account, let request = item.authoredRequest else { return }
        let notes = noteIDs(for: item, account: account)
        let context = Context(request: request, noteIDs: notes, fingerprint: item.observedDiscussionFingerprint,
            notes: item.feedback, configuration: settings.automation,
            decisionRevision: decisionRevision(account: account, id: item.id))
        guard let attempt = begin(account: account, id: item.id, context: context, manual: manual) else { return }
        defer { discardPreparing(attempt) }
        do {
            let outcome = try await automation.prepareFeedback(work: work(account, item.id), noteIDs: notes,
                username: account.username, settings: settings, glab: glab, manual: manual) {
                    self.owns(attempt) && self.inbox.host == account.host
                        && self.noteIDs(for: item, account: account) == notes
                        && (manual || self.automaticallyHandlesFeedback(item))
                }
            finish(attempt, outcome: outcome)
        } catch {
            fail(attempt)
            Log.monitor.error("Could not prepare MR feedback: \(String(describing: error), privacy: .private)")
        }
    }

    func runVerifiedAuthorFeedback(request: GitLabMergeRequest, noteIDs: Set<Int>, fingerprint: String,
                                  residual: AuthorFeedbackResidual? = nil, manual: Bool = true) async {
        _ = await prepareVerified(request: request, noteIDs: noteIDs, fingerprint: fingerprint, residual: residual, manual: manual)
    }

    private func prepareVerified(request: GitLabMergeRequest, noteIDs: Set<Int>, fingerprint: String,
                                 residual: AuthorFeedbackResidual?, manual: Bool,
                                 submissionIsCurrent: (@MainActor () -> Bool)? = nil) async -> Outcome? {
        guard manual || settings.automaticWritesAllowed, let account,
              settings.owns(request, username: account.username), !noteIDs.isEmpty,
              request.webURL.isGitLabMergeRequest(host: account.host, iid: request.iid) else { return nil }
        let target = MRAutomationScope.Target.mergeRequest(host: account.host, username: account.username,
            projectID: request.projectID, iid: request.iid)
        let noteIDs = noteIDs.subtracting(settings.pendingBusinessNotes(for: target))
        guard !noteIDs.isEmpty else { return nil }
        if submissionIsCurrent == nil, settings.hasDecisionCheck(for: target) { return nil }
        let configuration = settings.automation, rule = configuration.authorFeedback
        let workflow = configuration.workflowRules[.newDiscussion]
        guard rule.runner == .assistant, rule.isConfigured, rule.includes(project: request.webURL.gitLabProjectPath),
              manual || (configuration.hasAutomaticActionConsent
                  && configuration.scope.permits(request, host: account.host, username: account.username)
                  && (rule.isEnabled || (workflow.mode == .assistant && workflow.includes(request)))) else { return nil }
        let id = Item.ID(projectID: request.projectID, iid: request.iid)
        guard !automation.hasAssistantWork(on: work(account, id)) else { return nil }
        let context = Context(request: request, noteIDs: noteIDs.sorted(), fingerprint: fingerprint, configuration: configuration,
            decisionRevision: decisionRevision(account: account, id: id))
        guard let attempt = begin(account: account, id: id, context: context, manual: manual) else { return nil }
        defer { discardPreparing(attempt) }
        do {
            let outcome = try await automation.prepareFeedback(work: work(account, id), noteIDs: noteIDs.sorted(),
                username: account.username, settings: settings, glab: glab, manual: manual, verifiedFingerprint: fingerprint,
                expectedHeadSHA: request.sha, verifiedResidual: residual ?? residualLookup(request, fingerprint)) {
                    self.owns(attempt) && self.settings.automation == configuration
                        && (manual || self.settings.automaticWritesAllowed)
                        && (submissionIsCurrent?() ?? true)
                }
            finish(attempt, outcome: outcome)
            return outcome
        } catch AssistantAutomationRunner.HandoffError.mergeRequestBusy where submissionIsCurrent != nil {
            // A worker or pipeline reservation may have won the slot during the final reads.
            return .notAdmitted(.deferredDecision)
        } catch {
            fail(attempt)
            Log.monitor.error("Could not handle verified author feedback: \(String(describing: error), privacy: .private)")
            return nil
        }
    }

    func isChecking(_ record: BusinessDecisionRecord) -> Bool {
        checking.contains(record.id)
    }

    func isPreparing(_ key: MRAgentContextStore.Key) -> Bool {
        if settings.agentContextVerifications.decisions[key] != nil { return true }
        guard let account, case .preparing = operations[Key(account: account, id: key.request)]?.phase else { return false }
        return true
    }

    private func hasOtherWork(_ submission: BusinessDecisionSubmission) -> Bool {
        guard let account else { return true }
        let id = submission.record.key.request
        let work = work(account, id)
        if case .preparing = operations[Key(account: account, id: id)]?.phase { return true }
        return automation.hasAssistantWork(on: work) || automation.hasActiveAction(for: submission.target)
            || settings.assistantHandoffs.contains {
                $0.key.work == work && settings.handoffMatchesAccount($0, host: account.host, username: account.username)
                    && ($0.operationalExecution?.state.isActive == true || $0.execution?.pendingWorkerAudit?.blocksManualWorker == true)
            }
    }

    func removeDecision(_ record: BusinessDecisionRecord) throws {
        guard !record.isPending else { throw BusinessDecisionSubmission.Error.incomplete }
        let submission = try BusinessDecisionSubmission(record, settings: settings, glab: glab)
        // Removing the answer must not silently clear an unresolved product question.
        let pending = record.isContextOnly ? nil : BusinessDecisionRecord(key: record.key,
            question: record.question, evidence: record.evidence)
        try submission.replace(record, with: pending)
        discardQueuedCheck(for: record)
    }

    func requestOptions(for record: BusinessDecisionRecord,
                        verify: @escaping ReReviewCoordinator.Verify = ManualFeedbackVerification.verifier) async throws -> BusinessDecisionRecord {
        let submission = try BusinessDecisionSubmission(record, settings: settings, glab: glab)
        guard settings.agentContextVerifications.reserveDecision(record) else { throw BusinessDecisionSubmission.Error.busy }
        defer { settings.agentContextVerifications.releaseDecision(record) }
        return try await submission.requestOptions(verify: verify)
    }

    func saveDecision(_ record: BusinessDecisionRecord, selection: BusinessDecision.Selection) throws {
        guard let candidate = record.answering(selection) else { throw BusinessDecisionSubmission.Error.incomplete }
        let submission = try BusinessDecisionSubmission(record, settings: settings, glab: glab)
        if record.isContextOnly {
            try submission.replace(record, with: candidate)
        } else {
            try enqueue(candidate, replacing: record, submission: submission)
            discardQueuedCheck(for: record)
        }
    }

    private func discardQueuedCheck(for record: BusinessDecisionRecord) {
        guard let account, settings.agentContextVerifications.decisions[record.key] == record.id else { return }
        automation.assistantJobs.cancelQueuedVerification(on: work(account, record.key.request))
    }

    private func enqueue(_ candidate: BusinessDecisionRecord, replacing previous: BusinessDecisionRecord,
                         submission: BusinessDecisionSubmission) throws {
        var saved = candidate
        saved.deferredCheck = submission.deferredCheck
        try submission.replace(previous, with: saved)
    }

    func retryDeferredDecision(_ record: BusinessDecisionRecord) throws {
        guard !record.isPending, !record.isContextOnly, record.deferredCheck?.requiresRetry == true else {
            throw BusinessDecisionSubmission.Error.stale
        }
        let submission = try BusinessDecisionSubmission(record, settings: settings, glab: glab)
        try enqueue(record, replacing: record, submission: submission)
    }

    /// The saved answer is the durable queue entry. A running check holds the
    /// same MR slot as review and follow-up workers, without persisting a prompt.
    var waitingDecisions: [BusinessDecisionRecord] {
        guard let account, let userID = settings.authenticatedAccountID(host: account.host, username: account.username) else { return [] }
        return settings.agentContexts.deferredDecisions(provider: glab.provider, host: account.host, userID: userID)
            .filter { glab.boardFilter.includes($0.evidence.request.url) }
    }

    func resumeDeferredDecisions(on key: MRAgentContextStore.Key? = nil, verify: @escaping ReReviewCoordinator.Verify,
                                 whenReady: (BusinessDecisionSubmission) -> Bool = { _ in true }) async {
        guard let account else { return }
        for record in waitingDecisions where key == nil || key == record.key {
            guard !Task.isCancelled, self.account == account else { return }
            guard let submission = try? BusinessDecisionSubmission(record, settings: settings, glab: glab),
                  whenReady(submission), !hasOtherWork(submission),
                  settings.agentContextVerifications.reserveDecision(record) else { continue }
            defer { settings.agentContextVerifications.releaseDecision(record) }
            let target = submission.target
            let change = settings.businessChange(for: target)
            settings.recordAutomationEvent(target: target, action: .verification, origin: .manual, state: .queued)
            do {
                let verified = try await automation.assistantJobs.withVerificationSlot(
                    on: work(account, record.key.request), settings: settings
                ) { [self] in
                    guard glab.boardFilter.includes(record.evidence.request.url), submission.isCurrent(record)
                    else { throw BusinessDecisionSubmission.Error.stale }
                    checking.insert(record.id)
                    defer { checking.remove(record.id) }
                    return try await submission.check(verify: verify)
                }
                try await resumeVerified(verified, submission: submission)
                settings.recordAutomationEvent(target: target, action: .verification, origin: .manual, state: .completed)
            } catch {
                // A close, edit or conflicting assessment may have superseded the answer.
                guard !Task.isCancelled, self.account == account, submission.isCurrent(record),
                      !hasOtherWork(submission) else { continue }
                if error is CancellationError, settings.businessChange(for: target) != change { continue }
                var paused = record
                paused.deferredCheck?.requiresRetry = true
                try? submission.replace(record, with: paused)
                settings.recordAutomationEvent(target: target, action: .verification, origin: .manual, state: .failed)
            }
        }
    }

    private func resumeVerified(_ verified: BusinessDecisionSubmission.Verified,
                                submission: BusinessDecisionSubmission) async throws {
        let record = submission.record
        guard submission.isCurrent(record) else { throw BusinessDecisionSubmission.Error.stale }
        let confirmed = verified.decision
        if verified.needsWork && hasOtherWork(submission) {
            return try enqueue(confirmed, replacing: record, submission: submission)
        }
        try submission.replace(record, with: confirmed)
        guard verified.needsWork else { return }
        let result = await prepareVerified(request: verified.request, noteIDs: [record.noteID],
            fingerprint: confirmed.evidence.fingerprint,
            residual: .init(notes: [], semanticContextFingerprint: confirmed.evidence.semanticContext),
            manual: true, submissionIsCurrent: { submission.isCurrent(confirmed) })
        guard let result, case .admitted = result else {
            if submission.isCurrent(confirmed), result == .notAdmitted(.deferredDecision) || hasOtherWork(submission) {
                return try enqueue(confirmed, replacing: confirmed, submission: submission)
            }
            try submission.replace(confirmed, with: record)
            if result == .notAdmitted(.contextChanged) { throw BusinessDecisionSubmission.Error.stale }
            throw BusinessDecisionSubmission.Error.unavailable
        }
    }
}
