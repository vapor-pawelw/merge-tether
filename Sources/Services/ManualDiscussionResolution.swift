import Foundation

/// Manual consent replaces reviewer acceptance, but never semantic verification or
/// the author's published-reply obligation. Automatic resolution keeps its policy.
enum ManualDiscussionResolution {
    struct Plan: Sendable {
        let eligibleIDs: [String]
        let heldIDs: [String]
        let discussions: [GitLabMergeRequestDiscussion]
        var fingerprint: String? { ManualDiscussionResolution.fingerprint(discussions) }
        var confirmationDetails: String {
            func labels(_ ids: [String]) -> String {
                ids.map { id in
                    guard let root = discussions.first(where: { $0.id == id })?.reviewRoot else { return id }
                    let body = (root.body ?? "").replacingOccurrences(of: "\n", with: " ")
                    return "#\(root.id ?? 0) · " + String(body.prefix(160))
                }.joined(separator: "\n")
            }
            var details: [String] = []
            if !eligibleIDs.isEmpty { details.append(String(localized: .MergeActions.mergeActionsResolveReadyThreads(labels(eligibleIDs)))) }
            if !heldIDs.isEmpty { details.append(String(localized: .MergeActions.mergeActionsResolveHeldThreads(labels(heldIDs)))) }
            return details.joined(separator: "\n\n")
        }
        func matches(_ discussions: [GitLabMergeRequestDiscussion]) -> Bool {
            EvidenceContext(discussionState: ManualDiscussionResolution.discussionStateDigest(self.discussions))
                .binds(to: .init(discussionState: ManualDiscussionResolution.discussionStateDigest(discussions)),
                       policy: .discussionState)
        }
        func acceptingResolution(_ resolved: GitLabMergeRequestDiscussion) -> Self? {
            guard let index = discussions.firstIndex(where: { $0.id == resolved.id }), resolved.reviewRoot?.resolved == true,
                  ManualDiscussionResolution.discussionStateDigest([discussions[index]], includeRevisions: false)
                    == ManualDiscussionResolution.discussionStateDigest([resolved], includeRevisions: false) else { return nil }
            var next = discussions
            next[index] = resolved
            return .init(eligibleIDs: eligibleIDs, heldIDs: heldIDs, discussions: next)
        }
    }
    struct Prepared {
        let request: GitLabMergeRequest
        let user: GitLabAuthenticatedUser
        let host: String
        let revision: UInt64
        let configuration: String
        let plan: Plan
        var reviewFingerprint: String? = nil
        var reviewParticipationRevision = ""
        var agentContextRevision: UUID? = nil

        @MainActor func hasCurrentAgentContext(in settings: SettingsManager) -> Bool {
            let target = MRAutomationScope.Target.mergeRequest(host: host, username: user.username,
                projectID: request.projectID, iid: request.iid)
            return settings.agentContextRevision(for: target) == agentContextRevision
        }
    }
    struct Result {
        let resolved: Int
        let selected: Int
        let held: Int
        var isComplete: Bool { resolved == selected && held == 0 }
    }

    static func plan(discussions: [GitLabMergeRequestDiscussion], assessment: ReReviewAssessment?,
                     authorID: Int, pendingDraftCount: Int,
                     ignoredSuggestions: [IgnoredFeedbackSuggestion] = [], excludedReplyAuthorIDs: Set<Int> = [],
                     ownReviewFindingIDs: Set<Int> = [], confirmedReplyNoteIDs: Set<Int> = []) -> Plan {
        let open = discussions.filter { $0.reviewRoot?.resolvable == true && $0.reviewRoot?.resolved == false }
        let valid = assessment.flatMap {
            (try? $0.reviewers(in: discussions, authorID: authorID, ignoredSuggestions: ignoredSuggestions,
                excludedReplyAuthorIDs: excludedReplyAuthorIDs)) != nil ? $0 : nil
        }
        let missingReplies = valid?.missingPublishedReplyNoteIDs(in: discussions, authorID: authorID,
            excludedReplyAuthorIDs: excludedReplyAuthorIDs).subtracting(confirmedReplyNoteIDs) ?? []
        let verdicts = Dictionary((valid?.notes ?? []).map { ($0.noteID, $0) }, uniquingKeysWith: { first, _ in first })
        let own = Dictionary((valid?.ownReviewFindings ?? []).map { ($0.noteID, $0) }, uniquingKeysWith: { first, _ in first })
        let hasEvidence = fingerprint(discussions) != nil && pendingDraftCount == 0 && valid != nil
        var eligible: [String] = [], held: [String] = []
        for thread in open {
            guard let id = thread.id, !id.isEmpty else { continue }
            let external = thread.notes.filter { $0.system != true && $0.author?.id != authorID }
            let earlierFinding = thread.reviewRoot?.author?.id == authorID ? thread.reviewRoot?.id.flatMap { own[$0] } : nil
            let expectsOwnFinding = thread.reviewRoot?.id.map(ownReviewFindingIDs.contains) == true
            let ownReady = earlierFinding.map { [.addressed, .rejected, .informational].contains($0.state) }
                ?? (!expectsOwnFinding && !external.isEmpty)
            let ready = hasEvidence && ownReady && external.allSatisfy { note in
                guard let noteID = note.id, let verdict = verdicts[noteID],
                      !missingReplies.contains(noteID), (verdict.ignoredDecisionIDs ?? []).isEmpty,
                      !valid!.reviewRequests.contains(where: { $0.sourceNoteID == noteID }) else { return false }
                return verdict.state == .addressed || verdict.state == .rejected || verdict.state == .informational && verdict.informationalAcknowledgementSafe == true
            }
            if ready { eligible.append(id) } else { held.append(id) }
        }
        return .init(eligibleIDs: eligible.sorted(), heldIDs: held.sorted(), discussions: discussions)
    }

    static func fingerprint(_ discussions: [GitLabMergeRequestDiscussion], includeRevisions: Bool = true) -> String? {
        discussionStateDigest(discussions, includeRevisions: includeRevisions)?.rawValue
    }

    /// Bind IDs, topology and edit revisions as well as text. Resolution flags
    /// are intentionally excluded so completing one selected ID preserves the rest.
    static func discussionStateDigest(_ discussions: [GitLabMergeRequestDiscussion],
                                      includeRevisions: Bool = true) -> DiscussionStateDigest? {
        struct Row: Encodable {
            let discussion: String
            let note: Int
            let author: Int
            let body: String
            let created: String?
            let updated: String?
            let resolvable: Bool?
            let position: GitLabDraftNote.Position?
        }
        var discussionIDs: Set<String> = [], noteIDs: Set<Int> = []
        var rows: [Row] = []
        for thread in discussions {
            let notes = thread.notes.filter { $0.system != true }
            guard !notes.isEmpty else { continue }
            guard let id = thread.id, !id.isEmpty, discussionIDs.insert(id).inserted else { return nil }
            for note in notes {
                guard let noteID = note.id, noteID > 0, noteIDs.insert(noteID).inserted,
                      let author = note.author?.id, author > 0, let body = note.body else { return nil }
                rows.append(.init(discussion: id, note: noteID, author: author, body: body,
                    created: includeRevisions ? note.createdAt : nil, updated: includeRevisions ? note.updatedAt : nil,
                    resolvable: note.resolvable, position: note.position))
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(rows.sorted { ($0.discussion, $0.note) < ($1.discussion, $1.note) }) else { return nil }
        return .init(UserAttentionSnapshot.digest(String(decoding: data, as: UTF8.self)))
    }

    @MainActor static func prepare(_ expected: GitLabMergeRequest, monitor: TodoMonitorService,
                                   expectedFingerprint: String? = nil) async throws -> Prepared {
        let glab = monitor.glab
        let settings = monitor.settings
        guard let host = glab.resolvedHost, let username = glab.currentUsername else { throw GlabError.notAuthenticated }
        let revision = glab.accountRevision
        let configuration = try MergeSubmissionFingerprint.configuration(settings)
        let participationRevision = settings.reviewParticipationPreferences.revision(host: host, username: username)
        let user = try await glab.fetchAuthenticatedUser(host: host, expectedUsername: username)
        let request = try await glab.fetchMergeRequest(projectID: expected.projectID, iid: expected.iid, host: host)
        guard settings.owns(request, userID: user.id), request.isOpen,
              request.webURL.isGitLabMergeRequest(host: host, iid: request.iid),
              MergeRequestDependencySummary.Context(request) == .init(expected),
              request.semanticContextFingerprint == expected.semanticContextFingerprint else { throw CancellationError() }
        let threads = try await glab.fetchMergeRequestDiscussions(projectID: request.projectID, iid: request.iid, host: host)
        guard let fingerprint = ReviewVerdict.fingerprint(threads),
              expectedFingerprint == nil || expectedFingerprint == fingerprint else { throw CancellationError() }
        let drafts = try await glab.fetchOwnDraftNoteCount(projectID: request.projectID, iid: request.iid, host: host, userID: user.id)
        let coordinator = monitor.attention.authorFeedbackCoordinator
        let target = MRAutomationScope.Target.mergeRequest(host: host, username: username, projectID: request.projectID, iid: request.iid)
        var agentContextRevision = settings.agentContextRevision(for: target)
        var assessment = coordinator?.assessment(for: request, fingerprint: fingerprint)
        if assessment == nil, drafts == 0 {
            let verified = try await ManualFeedbackVerification.assess(request: request, discussions: threads,
                user: user, host: host, settings: settings, glab: glab)
            assessment = verified.assessment
            agentContextRevision = verified.agentContextRevision
        }
        let plan = plan(discussions: threads, assessment: assessment, authorID: user.id, pendingDraftCount: drafts,
            ignoredSuggestions: settings.feedbackSuggestionDecisions.applicable(in: threads, for: target),
            excludedReplyAuthorIDs: settings.reviewParticipationPreferences.excludedIDs(host: host, username: username),
            ownReviewFindingIDs: Set(GitLabMergeRequestDiscussion.ownReviewFindings(in: threads, request: request, userID: user.id).compactMap(\.id)),
            confirmedReplyNoteIDs: settings.confirmedManualReplies(for: target, request: request,
                discussions: threads, userID: user.id))
        guard glab.accountRevision == revision, glab.resolvedHost == host, glab.currentUsername == username,
              settings.agentContextRevision(for: target) == agentContextRevision,
              try MergeSubmissionFingerprint.configuration(settings) == configuration,
              settings.reviewParticipationPreferences.revision(host: host, username: username) == participationRevision else { throw CancellationError() }
        return .init(request: request, user: user, host: host, revision: revision, configuration: configuration, plan: plan,
            reviewFingerprint: fingerprint, reviewParticipationRevision: participationRevision, agentContextRevision: agentContextRevision)
    }

    @MainActor static func resolve(_ prepared: Prepared, glab: GlabService, settings: SettingsManager) async -> Result {
        var resolved = 0
        var checked = prepared.plan
        let request = prepared.request
        let target = MRAutomationScope.Target.mergeRequest(host: prepared.host, username: prepared.user.username,
            projectID: request.projectID, iid: request.iid)
        for id in prepared.plan.eligibleIDs {
            guard let decision = settings.businessReplyRevision(for: target, discussionID: id) else { continue }
            do {
                let checkSession: @MainActor @Sendable () throws -> Void = {
                    guard glab.accountRevision == prepared.revision, glab.resolvedHost == prepared.host,
                          glab.currentUsername == prepared.user.username, prepared.hasCurrentAgentContext(in: settings),
                          settings.businessReplyRevision(for: target, discussionID: id) == decision,
                          settings.reviewParticipationPreferences.revision(host: prepared.host, username: prepared.user.username) == prepared.reviewParticipationRevision,
                          try MergeSubmissionFingerprint.configuration(settings) == prepared.configuration else { throw CancellationError() }
                    let work = AssistantAutomationRunner.MergeRequestWork(host: prepared.host, projectID: request.projectID, iid: request.iid)
                    guard !AssistantAutomationRunner.isWorking(on: work), !settings.assistantHandoffs.contains(where: {
                        $0.key.work == work && $0.key.username == prepared.user.username && $0.operationalExecution?.state.isActive == true
                    }) else { throw CancellationError() }
                    try Task.checkCancellation()
                }
                try checkSession()
                let user = try await glab.fetchAuthenticatedUser(host: prepared.host, expectedUsername: prepared.user.username)
                let live = try await glab.fetchMergeRequest(projectID: request.projectID, iid: request.iid, host: prepared.host)
                let drafts = try await glab.fetchOwnDraftNoteCount(projectID: request.projectID, iid: request.iid,
                    host: prepared.host, userID: prepared.user.id)
                let threads = try await glab.fetchMergeRequestDiscussions(projectID: request.projectID, iid: request.iid, host: prepared.host)
                guard user == prepared.user, settings.owns(live, userID: user.id), live.isOpen, drafts == 0,
                      MergeRequestDependencySummary.Context(live) == .init(request),
                      live.semanticContextFingerprint == request.semanticContextFingerprint,
                      checked.matches(threads), let thread = threads.first(where: { $0.id == id }),
                      thread.reviewRoot?.resolvable == true else { break }
                if thread.reviewRoot?.resolved == true { resolved += 1; continue }
                let final = try await glab.fetchMergeRequest(projectID: request.projectID, iid: request.iid, host: prepared.host)
                guard settings.owns(final, userID: user.id), MergeRequestDependencySummary.Context(final) == .init(request),
                      final.semanticContextFingerprint == request.semanticContextFingerprint else { break }
                try checkSession()
                let response = try await glab.resolveAcceptedDiscussion(projectID: request.projectID, iid: request.iid, discussionID: id, host: prepared.host) {
                    do { try checkSession(); return true } catch { return false }
                }
                guard let next = checked.acceptingResolution(response) else { break }
                checked = next
                let updated = try await glab.fetchMergeRequestDiscussions(projectID: request.projectID, iid: request.iid, host: prepared.host)
                if let current = updated.first(where: { $0.id == id }), current.reviewRoot?.resolved == true,
                   let expected = checked.discussions.first(where: { $0.id == id }),
                   fingerprint([current]) == fingerprint([expected]) { resolved += 1 }
                if !checked.matches(updated) { break }
            } catch is CancellationError { break }
            catch { continue }
        }
        var held = prepared.plan.heldIDs.count + prepared.plan.eligibleIDs.count - resolved
        if let current = try? await glab.fetchMergeRequestDiscussions(projectID: request.projectID, iid: request.iid, host: prepared.host) {
            held = max(held, current.filter { $0.reviewRoot?.resolvable == true && $0.reviewRoot?.resolved == false }.count)
        }
        return .init(resolved: resolved, selected: prepared.plan.eligibleIDs.count, held: held)
    }
}

extension ManualDiscussionResolution {
    static func actionID(_ discussionIDs: [String]) -> String { "resolveThreads:" + discussionIDs.sorted().joined(separator: ",") }

}
