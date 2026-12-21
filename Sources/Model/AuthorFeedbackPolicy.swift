import Foundation
import MergeTetherRemote

struct AuthorFeedbackAttempt: Codable, Hashable {
    var target: MRAutomationScope.Target
    let noteID: Int
    let revision: String
    var recoveryRootID: UUID? = nil
    var decisionRevision: String? = nil
}

/// Source-bound work and private code questions from a fresh assessment. An optional
/// completed run fences recovery timing; its absence never grants a replay budget.
struct AuthorFeedbackResidual: Sendable {
    var assessedRunID: UUID? = nil
    let notes: [ReReviewAssessment.Note]
    var semanticContextFingerprint: String? = nil
    var codeReviewRequests: [ReReviewAssessment.CodeReviewRequest] = []
    /// App-observed terminal attempts present before this assessment's remote reads.
    var assessedStoppedRunIDs: Set<UUID> = []
    /// Proof of what the read-only verifier assessed, captured before queue admission.
    var verifiedFeedbackDigests: [Int: String]? = nil
}

/// Decides which external threads on the user's own MR may be resolved. A thread is ready only when
/// every actionable participant has no blocking or uncertain note in that thread and has consented
/// through a current approval or a later, verified acceptance comment. A separately proven purely
/// informational thread needs no approval and grants no consent for other concerns. The caller
/// supplies current evidence and rechecks live account/head/discussion/draft state before every write.
struct AuthorFeedbackPolicy {
    enum State: String, Codable, Sendable { case ready, needsChanges, needsVerification, needsReply, waitingAcceptance, waitingPublication, disabled }

    struct Finding: Identifiable, Equatable, Sendable {
        let id: Int
        let discussionID: String?
        let reviewerID: Int
        let reviewerUsername: String
        let state: State
        let reason: String?
        let waitingForReviewers: [String]
        var summary: String? = nil
        /// Exact assessment note whose explanation is displayed; the thread root can differ.
        var sourceNoteID: Int? = nil
        var manualDecision: ReReviewAssessment.Note.ManualDecision? = nil
        var automaticResolutionSuppressed = false
        var waitingForHumanResolution: [String] = []
        var isOwnReviewFinding = false
        /// A missing reply can also follow a rejected suggestion. Only an addressed note proves a fix.
        var verifiedFixAwaitingReply = false
        var canResolve: Bool { state == .ready && discussionID != nil && !automaticResolutionSuppressed }
        var threadResolutionHandles: [String] {
            guard !automaticResolutionSuppressed, [.waitingAcceptance, .ready, .disabled].contains(state) else { return [] }
            return AuthorFeedbackPolicy.normalizedHandles(waitingForHumanResolution)
        }
        func resolutionWaitPeopleMessage(people: PersonDirectory) -> RemotePeopleMessage? {
            .init(.AuthorFeedback.authorFeedbackThreadResolutionWait, people: threadResolutionHandles.map(people.person(username:)))
        }
        func waitingAcceptancePeopleMessage(people: PersonDirectory) -> RemotePeopleMessage? {
            .init(.AuthorFeedback.authorFeedbackWaitingAcceptancePrefix,
                  people: AuthorFeedbackPolicy.normalizedHandles(waitingForReviewers).map(people.person(username:)))
        }
    }

    struct InformationalAcknowledgement: Equatable {
        let discussionID: String?
        let noteIDs: [Int]
        let canResolve: Bool
    }

    /// Informational classification alone is not permission to acknowledge unrelated feedback.
    /// Every external note needs explicit proof that the entire thread has no remaining expectation.
    static func informationalAcknowledgements(discussions: [GitLabMergeRequestDiscussion], assessment: ReReviewAssessment,
                                              authorID: Int, enabled: Bool = true,
                                              pendingDraftCount: Int = 0,
                                              ignoredSuggestions: [IgnoredFeedbackSuggestion] = [], excludedReplyAuthorIDs: Set<Int> = []) -> [InformationalAcknowledgement] {
        guard enabled, pendingDraftCount == 0,
              let assessment = try? assessment.normalizingCoveredReviewSummaries(in: discussions,
                authorID: authorID, ignoredSuggestions: ignoredSuggestions, excludedReplyAuthorIDs: excludedReplyAuthorIDs) else { return [] }
        let verdicts = Dictionary(uniqueKeysWithValues: assessment.notes.map { ($0.noteID, $0) })
        let excluded = excludedReplyAuthorIDs.union(assessment.reviewerOptOutIDs(in: discussions, authorID: authorID))
        return discussions.compactMap { discussion in
            let relevant = discussion.notes.filter { $0.system != true }
            let external = relevant.filter { $0.author?.id != authorID }
            guard !discussion.isResolvedForReview, !external.isEmpty, relevant.allSatisfy({
                ($0.id ?? 0) > 0 && ($0.author?.id ?? 0) > 0 && $0.body != nil
            }), external.allSatisfy({ note in
                guard let verdict = verdicts[note.id ?? 0] else { return false }
                return verdict.state == .informational && verdict.informationalAcknowledgementSafe == true
                    && note.author.map { !excluded.contains($0.id) } == true
            }) else { return nil }
            let root = discussion.notes.first
            let canResolve = discussion.id?.isEmpty == false && root?.system == false
                && root?.author?.id != authorID && root?.resolvable == true && root?.resolved == false
            return .init(discussionID: discussion.id, noteIDs: external.compactMap(\.id), canResolve: canResolve)
        }
    }

    /// GitLab's regular account type does not prove who operated it. Explicit automated-report
    /// provenance therefore remains a separate content classification, independent of AI assistance.
    enum AccountKind: Equatable, Sendable {
        case regular, automation, unknown

        static func classify(bot: Bool?, userType: String?) -> Self {
            if bot == true || userType.map(automatedTypes.contains) == true { return .automation }
            if bot == false, userType == nil || userType == "human" { return .regular }
            return .unknown
        }

        // GitLab's BOT_USER_TYPES, retaining the existing group_bot compatibility alias.
        private static let automatedTypes: Set<String> = ["alert_bot", "project_bot", "group_bot", "support_bot", "visual_review_bot",
            "security_bot", "automation_bot", "security_policy_bot", "admin_bot", "service_account", "duo_code_review_bot", "orbit_bot"]
    }

    static func normalizedHandles(_ values: [String]) -> [String] {
        var handles: [String: String] = [:]
        for value in values {
            let name = String(value.trimmingCharacters(in: .whitespacesAndNewlines).drop(while: { $0 == "@" }))
            guard !name.isEmpty else { continue }
            handles[name.lowercased()] = name
        }
        return handles.values.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    static func permitsInformationalReaction(_ note: ReReviewAssessment.Note, accountKind: AccountKind) -> Bool {
        guard note.state == .informational, note.informationalAcknowledgementSafe == true,
              let purpose = note.informationalPurpose, purpose != .automatedReviewReport else { return false }
        switch accountKind {
        case .regular: return purpose == .concreteCodeReviewFeedback || purpose == .reviewSummary
        case .automation: return purpose == .concreteCodeReviewFeedback
        case .unknown: return false
        }
    }

    private typealias Note = GitLabMergeRequestDiscussion.Note
    private typealias Verdict = ReReviewAssessment.Note

    static func evaluate(discussions: [GitLabMergeRequestDiscussion], assessment: ReReviewAssessment?, authorID: Int,
                         approvedReviewerIDs: Set<Int>, enabled: Bool = true, pendingDraftCount: Int = 0,
                         ignoredSuggestions: [IgnoredFeedbackSuggestion] = [], excludedReplyAuthorIDs: Set<Int> = [],
                         accountKinds: [Int: AccountKind] = [:], confirmedReplyNoteIDs: Set<Int> = []) -> [Finding] {
        let gate: State? = !enabled ? .disabled : pendingDraftCount > 0 ? .waitingPublication : nil
        let verified = assessment.flatMap { try? $0.normalizingCoveredReviewSummaries(in: discussions,
            authorID: authorID, ignoredSuggestions: ignoredSuggestions, excludedReplyAuthorIDs: excludedReplyAuthorIDs) }
        let missingReplies = verified?.missingPublishedReplyNoteIDs(in: discussions, authorID: authorID,
            excludedReplyAuthorIDs: excludedReplyAuthorIDs).subtracting(confirmedReplyNoteIDs) ?? []
        let informationalThreads = Set(verified.map {
            informationalAcknowledgements(discussions: discussions, assessment: $0, authorID: authorID,
                ignoredSuggestions: ignoredSuggestions, excludedReplyAuthorIDs: excludedReplyAuthorIDs)
                .filter(\.canResolve).compactMap(\.discussionID)
        } ?? [])
        let discussions = GitLabMergeRequestDiscussion.activeForReview(discussions)
        let verdicts = Dictionary(uniqueKeysWithValues: (verified?.notes ?? []).map { ($0.noteID, $0) })
        let pureOptOuts = verified?.pureReviewerOptOutNoteIDs(in: discussions, authorID: authorID) ?? []
        let published = discussions.flatMap(\.notes).filter { $0.system == false }
        let notesByID = Dictionary(published.compactMap { note in note.id.map { ($0, note) } }, uniquingKeysWith: { first, _ in first })
        func accepted(_ concern: Note) -> Bool {
            guard let id = concern.id, let reviewer = concern.author?.id, let ackID = verdicts[id]?.acceptanceNoteID,
                  ackID > id, let ack = notesByID[ackID], ack.system == false, ack.author?.id == reviewer,
                  let edited = date(concern.updatedAt ?? concern.createdAt), let posted = date(ack.createdAt)
            else { return false }
            return posted > edited
        }

        var findings: [Finding] = []
        var represented: Set<Int> = []
        for (index, discussion) in discussions.enumerated() {
            guard let discussionID = discussion.id, !discussionID.isEmpty, let root = discussion.notes.first,
                  let rootID = root.id, rootID > 0, let owner = root.author, owner.id > 0, owner.id != authorID,
                  root.system == false, root.resolvable == true, root.resolved == false else { continue }
            represented.insert(index)
            let thread = discussion.notes.filter {
                $0.system == false && $0.author.map { $0.id != authorID } == true && $0.id.map(pureOptOuts.contains) != true
            }
            guard !thread.isEmpty else { continue }
            var participants = pureOptOuts.contains(rootID) ? [] : [owner]
            for note in thread where note.id != rootID {
                guard let author = note.author, verdicts[note.id ?? 0]?.state != .informational,
                      !participants.contains(where: { $0.id == author.id }) else { continue }
                participants.append(author)
            }
            let purelyInformational = informationalThreads.contains(discussionID)
            let remaining = thread.compactMap { verdicts[$0.id ?? 0] }.filter(isBlocking)
            let blocked = purelyInformational ? [] : participants.filter { participant in
                thread.contains { $0.author?.id == participant.id && verdicts[$0.id ?? 0].map(isBlocking) == true }
            }
            // A user decision retires local suggestion work. It is neither reviewer
            // consent nor permission to resolve the original GitLab discussion.
            if blocked.isEmpty, thread.contains(where: { !(verdicts[$0.id ?? 0]?.ignoredDecisionIDs ?? []).isEmpty }) { continue }
            let waiting = purelyInformational ? [] : participants.filter { participant in
                if blocked.contains(where: { $0.id == participant.id }) { return true }
                guard accountKinds[participant.id] != .automation,
                      !approvedReviewerIDs.contains(participant.id) else { return false }
                let feedback = thread.filter { note in
                    guard note.author?.id == participant.id else { return false }
                    if note.id == rootID { return true }
                    guard let state = verdicts[note.id ?? 0]?.state else { return false }
                    return state == .addressed || state == .rejected
                }
                return !feedback.allSatisfy(accepted)
            }
            let localConcern = remaining.first { $0.state == .blocking } ?? remaining.first
            let explanation = blocked.isEmpty ? verdicts[rootID]
                : localConcern
            let semanticState: State = verified == nil ? .needsVerification
                : !blocked.isEmpty ? (explanation?.state == .blocking ? .needsChanges : .needsVerification)
                : thread.contains(where: { missingReplies.contains($0.id ?? 0) }) ? .needsReply
                : !waiting.isEmpty ? .waitingAcceptance : .ready
            let state = pendingDraftCount > 0 ? .waitingPublication
                : semanticState == .ready ? (gate ?? .ready) : semanticState
            var finding = Finding(id: rootID, discussionID: discussionID, reviewerID: owner.id,
                                    reviewerUsername: handle(owner), state: state, reason: explanation?.reason,
                                    waitingForReviewers: verified == nil ? [] : waiting.map(handle), summary: explanation?.summary,
                                    sourceNoteID: explanation?.noteID, manualDecision: explanation?.manualDecision)
            if pendingDraftCount == 0, verified != nil, [.waitingAcceptance, .ready].contains(semanticState),
               !thread.contains(where: { missingReplies.contains($0.id ?? 0) }) {
                finding.waitingForHumanResolution = Self.normalizedHandles(participants.filter {
                    accountKinds[$0.id] == .regular && !excludedReplyAuthorIDs.contains($0.id)
                }.map(handle))
            }
            findings.append(finding)
        }

        for (index, discussion) in discussions.enumerated() where !represented.contains(index) {
            for note in discussion.notes {
                guard let id = note.id, let author = note.author, let verdict = verdicts[id],
                      isBlocking(verdict) || missingReplies.contains(id) && discussion.id?.isEmpty == false else { continue }
                findings.append(Finding(id: id, discussionID: note.resolvable == true ? discussion.id : nil,
                                        reviewerID: author.id, reviewerUsername: handle(author),
                                        state: pendingDraftCount > 0 ? .waitingPublication
                                            : missingReplies.contains(id) ? .needsReply
                                            : verdict.state == .blocking ? .needsChanges : .needsVerification,
                                        reason: verdict.reason, waitingForReviewers: [handle(author)], summary: verdict.summary, sourceNoteID: verdict.noteID, manualDecision: verdict.manualDecision))
            }
        }
        let excluded = excludedReplyAuthorIDs.union(verified?.reviewerOptOutIDs(in: discussions, authorID: authorID) ?? [])
        let own = Dictionary(uniqueKeysWithValues: (verified?.ownReviewFindings ?? []).map { ($0.noteID, $0) })
        for discussion in discussions {
            guard let root = discussion.reviewRoot, root.author?.id == authorID, root.resolvable == true,
                  root.resolved == false, let id = root.id, let verdict = own[id], let author = root.author else { continue }
            let state: State = switch verdict.state {
            case .blocking: .needsChanges
            case .uncertain: .needsVerification
            default: pendingDraftCount > 0 ? .waitingPublication : .ready
            }
            findings.append(.init(id: id, discussionID: discussion.id, reviewerID: authorID,
                reviewerUsername: handle(author), state: state, reason: verdict.reason, waitingForReviewers: [],
                summary: verdict.summary, sourceNoteID: id, manualDecision: verdict.manualDecision,
                automaticResolutionSuppressed: true, isOwnReviewFinding: true))
        }
        return findings.map { finding in
            var result = finding
            result.verifiedFixAwaitingReply = finding.state == .needsReply && missingReplies == [finding.id]
                && verdicts[finding.id]?.state == .addressed
            result.automaticResolutionSuppressed = finding.automaticResolutionSuppressed || discussions.contains { discussion in
                (discussion.id == finding.discussionID || discussion.notes.contains { $0.id == finding.id })
                    && discussion.notes.contains { $0.author.map { excluded.contains($0.id) } == true }
            }
            return result
        }
    }

    private static func isBlocking(_ verdict: Verdict) -> Bool {
        verdict.state == .blocking || verdict.state == .uncertain
    }

    /// Closed threads still carry consent, so a later poll does not ask the same
    /// reviewer to re-review a fix they have already explicitly accepted.
    static func acceptedReviewers(discussions: [GitLabMergeRequestDiscussion], assessment: ReReviewAssessment,
                                  authorID: Int, approvedReviewerIDs: Set<Int>,
                                  ignoredSuggestions: [IgnoredFeedbackSuggestion] = [], excludedReplyAuthorIDs: Set<Int> = [],
                                  accountKinds: [Int: AccountKind] = [:]) -> Set<Int> {
        guard let active = try? assessment.normalizingCoveredReviewSummaries(in: discussions,
            authorID: authorID, ignoredSuggestions: ignoredSuggestions, excludedReplyAuthorIDs: excludedReplyAuthorIDs) else { return [] }
        let closedIDs = Set(discussions.filter(\.isResolvedForReview).flatMap(\.notes).compactMap(\.id))
        let earlierAcceptance = assessment.notes.filter {
            closedIDs.contains($0.noteID) && [.addressed, .rejected].contains($0.state)
        }
        let verdicts = Dictionary((active.notes + earlierAcceptance).map { ($0.noteID, $0) },
            uniquingKeysWith: { first, _ in first })
        let external = discussions.flatMap(\.notes).filter { $0.system == false && $0.author?.id != authorID }
        let byID = Dictionary(uniqueKeysWithValues: external.compactMap { note in note.id.map { ($0, note) } })
        return Set(Dictionary(grouping: external, by: { $0.author!.id }).compactMap { reviewer, notes in
            guard accountKinds[reviewer] != .automation, !notes.contains(where: {
                verdicts[$0.id ?? 0].map(isBlocking) == true
            }) else { return nil }
            let actionable = notes.filter { verdicts[$0.id ?? 0].map { [.addressed, .rejected].contains($0.state) } == true }
            guard !actionable.isEmpty else { return nil }
            if approvedReviewerIDs.contains(reviewer) { return reviewer }
            return actionable.allSatisfy { concern in
                guard let ackID = verdicts[concern.id ?? 0]?.acceptanceNoteID, ackID > (concern.id ?? 0),
                      let ack = byID[ackID], ack.author?.id == reviewer,
                      let edited = date(concern.updatedAt ?? concern.createdAt), let posted = date(ack.createdAt) else { return false }
                return posted > edited
            } ? reviewer : nil
        })
    }

    private static func handle(_ user: GitLabWorkflowUser) -> String {
        user.username ?? user.name ?? String(user.id)
    }

    private static func date(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }
}
