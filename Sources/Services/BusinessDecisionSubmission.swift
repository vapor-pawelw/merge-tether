import Foundation

/// A comparison or answer applies only to the exact sheet, source note and account the owner saw.
@MainActor
struct BusinessDecisionSubmission {
    enum Error: Swift.Error, Equatable {
        case incomplete, busy, stale, unavailable, noOptions, conflict(String)
    }

    struct Verified {
        let request: GitLabMergeRequest
        let needsWork: Bool
    }

    let target: MRAutomationScope.Target
    let record: BusinessDecisionRecord
    let settings: SettingsManager
    let glab: GlabService
    private let revision: UInt64
    private let configuration: AutomationSettings
    private let ignoredRevision: String

    init(_ record: BusinessDecisionRecord, settings: SettingsManager, glab: GlabService) throws {
        guard let username = glab.currentUsername else { throw Error.stale }
        target = .mergeRequest(host: record.key.host, username: username, projectID: record.key.request.projectID,
                               iid: record.key.request.iid)
        self.record = record
        self.settings = settings
        self.glab = glab
        revision = glab.accountRevision
        configuration = settings.automation
        ignoredRevision = settings.feedbackSuggestionDecisions.revision(for: target)
        guard isStored(record) else { throw Error.stale }
    }

    func isCurrent(_ expected: BusinessDecisionRecord) -> Bool {
        isStored(expected) && !expected.isContextOnly
            && settings.agentContextRevision(for: target) == record.evidence.agentContextRevision
    }

    /// A purely local edit or removal needs the same owner and record, even if private
    /// instructions have since changed. Starting or validating work also needs isCurrent.
    private func isStored(_ expected: BusinessDecisionRecord) -> Bool {
        !Task.isCancelled && glab.accountRevision == revision && glab.resolvedHost == target.host
            && glab.currentUsername == target.username && glab.provider == expected.key.provider
            && settings.agentContextKey(for: target) == expected.key && settings.accountReadyForWrites(target)
            && settings.automaticActionsAllowed && settings.automation == configuration
            && settings.feedbackSuggestionDecisions.revision(for: target) == ignoredRevision
            && !settings.ignoredMergeRequests.contains(target) && !settings.mrLifecycleLedger.isSuppressed(target)
            && settings.storedBusinessDecisions(for: target).contains(expected)
    }

    private func read() async throws -> (GitLabAuthenticatedUser, GitLabMergeRequest, [GitLabMergeRequestDiscussion]) {
        guard isCurrent(record) else { throw Error.stale }
        let source = record.key.request
        let user = try await glab.fetchAuthenticatedUser(host: target.host, expectedUsername: target.username,
                                                          expectedUserID: record.key.userID)
        let request = try await glab.fetchMergeRequest(projectID: source.projectID, iid: source.iid, host: target.host)
        let discussions = try await glab.fetchMergeRequestDiscussions(projectID: source.projectID, iid: source.iid, host: target.host)
        guard isCurrent(record), settings.owns(request, userID: user.id),
              settings.decisionEvidence(for: target, request: request, discussions: discussions, noteID: record.noteID) == record.evidence
        else { throw Error.stale }
        return (user, request, discussions)
    }

    func requestOptions(verify: @escaping ReReviewCoordinator.Verify) async throws -> BusinessDecisionRecord {
        guard record.needsComparison, record.answer == nil, record.evidence.canVerify else { throw Error.stale }
        let (user, request, discussions) = try await read()
        let result = try await ManualFeedbackVerification.assess(request: request, discussions: discussions,
            user: user, host: target.host, settings: settings, glab: glab, purpose: .compare(record.noteID), verify: verify)
        _ = try await read()
        let matches = result.assessment.assessedNotes.filter { $0.noteID == record.noteID }
        guard matches.count == 1, let verdict = matches.first, verdict.state == .uncertain,
              verdict.appliedBusinessDecisionID == nil, let question = verdict.manualDecision?.redacted,
              question.isValid, question.business?.availableOptions.isEmpty == false else { throw Error.noOptions }
        let updated = BusinessDecisionRecord(key: record.key, question: question, evidence: record.evidence, change: record.change)
        try replace(record, with: updated)
        return updated
    }

    func check(_ candidate: BusinessDecisionRecord, verify: @escaping ReReviewCoordinator.Verify) async throws -> Verified {
        let (user, request, discussions) = try await read()
        let result = try await ManualFeedbackVerification.assess(request: request, discussions: discussions,
            user: user, host: target.host, settings: settings, glab: glab, purpose: .validate(candidate), verify: verify)
        let (_, live, _) = try await read()
        guard let verdict = result.assessment.assessedNotes.first(where: { $0.noteID == record.noteID }),
              result.assessment.assessedNotes.filter({ $0.noteID == record.noteID }).count == 1 else { throw Error.stale }
        guard verdict.applies(candidate) else {
            guard verdict.manualDecision?.business != nil else { throw Error.incomplete }
            throw Error.conflict(String(GlabService.redactWorkflowEvidence(verdict.reason).prefix(600)))
        }
        let owed = result.assessment.missingPublishedReplyNoteIDs(in: discussions, authorID: user.id,
            excludedReplyAuthorIDs: settings.reviewParticipationPreferences.excludedIDs(host: target.host, username: user.username))
        return .init(request: live, needsWork: result.assessment.automaticWorkNoteIDs.contains(record.noteID)
            || owed.contains(record.noteID))
    }

    func replace(_ previous: BusinessDecisionRecord, with updated: BusinessDecisionRecord?) throws {
        let store = settings.agentContexts
        var entries = store.decisions(for: previous.key)
        guard let index = entries.firstIndex(of: previous) else { throw Error.stale }
        if let updated { entries[index] = updated }
        else { entries.remove(at: index) }
        guard store.saveDecisions(entries, for: previous.key) else { throw Error.unavailable }
    }
}
