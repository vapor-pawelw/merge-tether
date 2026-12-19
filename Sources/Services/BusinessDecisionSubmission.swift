import Foundation

/// A comparison or answer applies only to the exact sheet, source note and account the owner saw.
@MainActor
struct BusinessDecisionSubmission {
    enum Error: Swift.Error, Equatable {
        case incomplete, busy, stale, unavailable, noOptions, comparisonUnavailable
    }

    struct Activity: Swift.Error, Equatable, Identifiable {
        let id: String
    }

    struct Confirmation {
        let activity: Activity
        let restart: Bool
    }

    struct Verified: Sendable {
        let request: GitLabMergeRequest
        let decision: BusinessDecisionRecord
        let needsWork: Bool
    }

    let target: MRAutomationScope.Target
    let record: BusinessDecisionRecord
    let settings: SettingsManager
    let glab: GlabService
    private let revision: UInt64
    private let configuration: AutomationSettings
    private let ignoredRevision: String
    private let contextRevision: UUID?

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
        contextRevision = settings.agentContextRevision(for: target)
        guard isStored(record) else { throw Error.stale }
    }

    var deferredCheck: BusinessDecisionRecord.DeferredCheck {
        .init(assistant: configuration.selectedAssistant,
              tools: configuration.permitsAssistantTools(project: record.evidence.request.url.gitLabProjectPath),
              push: configuration.permitsFollowUpPush(manual: true), ignoredRevision: ignoredRevision)
    }

    func isCurrent(_ expected: BusinessDecisionRecord) -> Bool {
        isStored(expected) && !expected.isContextOnly
            && settings.agentContextRevision(for: target) == contextRevision
            && (record.deferredCheck != nil || record.evidence.agentContextRevision == contextRevision)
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

    private struct Snapshot {
        let user: GitLabAuthenticatedUser
        let request: GitLabMergeRequest
        let discussions: [GitLabMergeRequestDiscussion]
        let evidence: BusinessDecisionRecord.Evidence
    }

    /// Only the first read of a queued answer may advance to a new revision. Both
    /// sides of the actual semantic check must still describe exactly the same MR.
    private func read(matching expected: BusinessDecisionRecord.Evidence?) async throws -> Snapshot {
        guard isCurrent(record) else { throw Error.stale }
        let source = record.key.request
        let user = try await glab.fetchAuthenticatedUser(host: target.host, expectedUsername: target.username,
                                                          expectedUserID: record.key.userID)
        let request = try await glab.fetchMergeRequest(projectID: source.projectID, iid: source.iid, host: target.host)
        let discussions = try await glab.fetchMergeRequestDiscussions(projectID: source.projectID, iid: source.iid, host: target.host)
        guard isCurrent(record), settings.owns(request, userID: user.id), request.projectID == source.projectID,
              request.iid == source.iid, request.webURL == record.evidence.request.url else { throw Error.stale }
        if expected == nil {
            settings.retireClosedDecisions(for: target, discussions: discussions)
        }
        guard isCurrent(record), let evidence = settings.decisionEvidence(for: target, request: request,
            discussions: discussions, noteID: record.noteID), evidence.canVerify else { throw Error.stale }
        if let expected {
            guard evidence == expected else { throw Error.stale }
        } else if !record.original.sameConcern(as: evidence) {
            try reopen(at: evidence, reason: String(localized: .BusinessDecisions.decisionReviewChange))
            throw Error.stale
        }
        return Snapshot(user: user, request: request, discussions: discussions, evidence: evidence)
    }

    private func reopen(at evidence: BusinessDecisionRecord.Evidence, reason: String,
                        question: BusinessDecisionRecord.Question? = nil) throws {
        var current = question ?? record.question
        if question == nil, let business = current.business {
            current.business = .init(requirement: business.requirement, consequence: business.consequence,
                                     options: [], sources: [])
        }
        try replace(record, with: .init(key: record.key, question: current, evidence: evidence,
                                        change: record.changed(reason: reason)))
    }

    func requestOptions(verify: @escaping ReReviewCoordinator.Verify) async throws -> BusinessDecisionRecord {
        guard record.needsComparison, record.answer == nil, record.evidence.canVerify else { throw Error.stale }
        let live = try await read(matching: record.evidence)
        let result = try await ManualFeedbackVerification.assess(request: live.request, discussions: live.discussions,
            user: live.user, host: target.host, settings: settings, glab: glab, purpose: .compare(record.noteID), verify: verify)
        _ = try await read(matching: live.evidence)
        let matches = result.assessment.assessedNotes.filter { $0.noteID == record.noteID }
        guard matches.count == 1, let verdict = matches.first, verdict.state == .uncertain,
              verdict.appliedBusinessDecisionID == nil, let question = verdict.manualDecision?.redacted,
              question.isValid, question.business?.availableOptions.isEmpty == false else { throw Error.noOptions }
        let updated = BusinessDecisionRecord(key: record.key, question: question, evidence: record.evidence, change: record.change)
        try replace(record, with: updated)
        return updated
    }

    func check(verify: @escaping ReReviewCoordinator.Verify) async throws -> Verified {
        guard record.deferredCheck == deferredCheck else { throw Error.stale }
        let before = try await read(matching: nil)
        let result = try await ManualFeedbackVerification.assess(request: before.request, discussions: before.discussions,
            user: before.user, host: target.host, settings: settings, glab: glab, purpose: .validate(record), verify: verify)
        let live = try await read(matching: before.evidence)
        guard let verdict = result.assessment.assessedNotes.first(where: { $0.noteID == record.noteID }),
              result.assessment.assessedNotes.filter({ $0.noteID == record.noteID }).count == 1 else { throw Error.stale }
        guard verdict.applies(record) else {
            guard let question = verdict.manualDecision?.redacted, question.business != nil, question.isValid else {
                throw Error.incomplete
            }
            try reopen(at: live.evidence, reason: verdict.reason, question: question)
            throw Error.stale
        }
        var confirmed = record
        confirmed.evidence = live.evidence
        confirmed.deferredCheck = nil
        let owed = result.assessment.missingPublishedReplyNoteIDs(in: live.discussions, authorID: live.user.id,
            excludedReplyAuthorIDs: settings.reviewParticipationPreferences.excludedIDs(host: target.host, username: live.user.username))
        return .init(request: live.request, decision: confirmed,
                     needsWork: result.assessment.automaticWorkNoteIDs.contains(record.noteID)
                        || (settings.automation.publicationMode != .disabled && owed.contains(record.noteID)))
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
