import Foundation

extension SettingsManager {
    /// Standalone re-review and explicit merge/resolution checks also use the author verifier. Publish
    /// their business questions only after a fresh account, target and conversation check.
    func confirmBusinessAssessment(_ assessment: ReReviewAssessment, for target: MRAutomationScope.Target,
                                   request: GitLabMergeRequest, discussions: [GitLabMergeRequestDiscussion],
                                   user: GitLabAuthenticatedUser, glab: GlabService, isCurrent: () -> Bool) async throws
        -> ReReviewAssessment {
        let before = businessDecisions(for: target)
        guard !before.isEmpty || assessment.assessedNotes.contains(where: { $0.manualDecision?.business != nil }) else {
            return assessment
        }
        guard let key = agentContextKey(for: target), key.userID == user.id, key.provider == glab.provider,
              isCurrent() else { throw CancellationError() }
        let authenticated = try await glab.fetchAuthenticatedUser(host: target.host, expectedUsername: user.username,
            expectedUserID: user.id)
        let live = try await glab.fetchMergeRequest(projectID: request.projectID, iid: request.iid, host: target.host)
        let threads = try await glab.fetchMergeRequestDiscussions(projectID: request.projectID, iid: request.iid, host: target.host)
        guard isCurrent(), user == authenticated, key == agentContextKey(for: target), before == businessDecisions(for: target),
              owns(live, userID: user.id), live.author == request.author, live.isOpen,
              MergeRequestDependencySummary.Context(live) == .init(request), live.evidenceTarget == request.evidenceTarget,
              live.semanticContextFingerprint == request.semanticContextFingerprint,
              let revision = ManualDiscussionResolution.fingerprint(discussions),
              revision == ManualDiscussionResolution.fingerprint(threads) else { throw CancellationError() }
        return try reconcileBusinessDecisions(assessment, for: target, request: live, discussions: threads)
    }

    func businessDecisions(for target: MRAutomationScope.Target) -> [BusinessDecisionRecord] {
        guard let key = agentContextKey(for: target) else { return [] }
        return agentContexts.decisions(for: key)
    }

    func pendingBusinessNotes(for target: MRAutomationScope.Target) -> Set<Int> {
        Set(businessDecisions(for: target).filter(\.isPending).map(\.noteID))
    }

    func comparisonNoteIDs(for target: MRAutomationScope.Target) -> [Int] {
        businessDecisions(for: target).filter(\.needsComparison).map(\.noteID)
    }

    /// An unanswered question blocks its thread. A replacement answer invalidates older reply proofs.
    func businessReplyRevision(for target: MRAutomationScope.Target, discussionID: String?) -> String? {
        guard let discussionID else { return "" }
        let records = businessDecisions(for: target).filter { $0.evidence.discussionID == discussionID }
        guard !records.contains(where: \.isPending) else { return nil }
        return records.map { "|decision:" + $0.id.uuidString }.joined()
    }

    func decisionsAreCurrent(_ ids: [Int: UUID], for target: MRAutomationScope.Target,
                             request: GitLabMergeRequest, discussions: [GitLabMergeRequestDiscussion]) -> Bool {
        guard !ids.isEmpty else { return true }
        let records = businessDecisions(for: target)
        return ids.allSatisfy { noteID, id in
            guard let record = records.first(where: { $0.id == id && $0.noteID == noteID }),
                  !record.isPending, record.evidence.canVerify else { return false }
            return record.evidence == decisionEvidence(for: target, request: request, discussions: discussions, noteID: noteID)
        }
    }

    func businessDecisionIDs(for target: MRAutomationScope.Target, noteIDs: Set<Int>) -> [Int: UUID] {
        Dictionary(uniqueKeysWithValues: businessDecisions(for: target).filter {
            !$0.isPending && noteIDs.contains($0.noteID)
        }.map { ($0.noteID, $0.id) })
    }

    func businessChange(for target: MRAutomationScope.Target) -> UUID? {
        agentContextKey(for: target).flatMap { agentContexts.externalChanges[$0] }
    }

    func businessAssessmentKey(for target: MRAutomationScope.Target, request: GitLabMergeRequest) -> String {
        let instructions = automation.feedbackTemplateDigest.map { "|author-template:" + $0 } ?? ""
        let records = businessDecisions(for: target)
        guard !records.isEmpty else { return instructions }
        let ids = records.map { $0.id.uuidString }.joined(separator: ",")
        // Reassess legacy questions with no usable alternatives once. Cache even a genuine
        // written-only outcome under the new key so regular polls do not keep asking.
        let comparison = records.contains(where: \.needsComparison) ? "|compare-outcomes-v2" : ""
        return "\(instructions)|business:\(ids):\(request.sha ?? ""):\(request.targetBranch):\(request.evidenceTarget?.base ?? "")\(comparison)"
    }

    func decisionEvidence(for target: MRAutomationScope.Target, request: GitLabMergeRequest,
                          discussions: [GitLabMergeRequestDiscussion], noteID: Int) -> BusinessDecisionRecord.Evidence? {
        guard target.projectID == request.projectID, target.iid == request.iid,
              request.webURL.isGitLabMergeRequest(host: target.host, iid: request.iid) else { return nil }
        return .init(request: request, discussions: discussions, noteID: noteID,
                     agentContextRevision: agentContextRevision(for: target), template: automation.authorFeedback.promptTemplate)
    }

    func decisionProposals(for target: MRAutomationScope.Target, request: GitLabMergeRequest,
                           discussions: [GitLabMergeRequestDiscussion], replacing candidate: BusinessDecisionRecord? = nil)
        -> [BusinessDecisionRecord.Proposal] {
        businessDecisions(for: target).compactMap { saved in
            let record = candidate.flatMap { $0.noteID == saved.noteID && $0.key == saved.key ? $0 : nil } ?? saved
            guard let current = decisionEvidence(for: target, request: request, discussions: discussions, noteID: record.noteID)
            else { return nil }
            return record.proposal(for: current)
        }
    }

    /// Only confirmed, active threads can keep an answer. Missing reads never call this method.
    func retireClosedDecisions(for target: MRAutomationScope.Target, discussions: [GitLabMergeRequestDiscussion]) {
        guard let key = agentContextKey(for: target) else { return }
        let current = agentContexts.decisions(for: key)
        guard !current.isEmpty else { return }
        let closed = Set(discussions.filter(\.isResolvedForReview).flatMap(\.notes).compactMap(\.id))
        agentContexts.saveDecisions(current.filter { !closed.contains($0.noteID) }, for: key)
    }

    /// Reconcile after the live account, MR and discussions have been checked. A missing model verdict
    /// leaves an existing hold in force, including one discovered late by a coding worker.
    func reconcileBusinessDecisions(_ assessment: ReReviewAssessment, for target: MRAutomationScope.Target,
                                    request: GitLabMergeRequest, discussions: [GitLabMergeRequestDiscussion],
                                    fromAssessment: Bool = false) throws -> ReReviewAssessment {
        guard let key = agentContextKey(for: target) else { return assessment }
        let current = agentContexts.decisions(for: key)
        guard !current.isEmpty || assessment.assessedNotes.contains(where: { $0.manualDecision?.business != nil }) else {
            return assessment
        }
        let closed = Set(discussions.filter(\.isResolvedForReview).flatMap(\.notes).compactMap(\.id))
        var records = Dictionary(uniqueKeysWithValues: current.filter { !closed.contains($0.noteID) }.map { ($0.noteID, $0) })
        var held: Set<Int> = []
        func reconcile(_ note: ReReviewAssessment.Note) throws -> ReReviewAssessment.Note {
            let previous = records[note.noteID]
            let fresh = note.manualDecision.flatMap { $0.business != nil && $0.isValid ? $0.redacted : nil }
            guard previous != nil || fresh != nil else { return note }
            guard let evidence = decisionEvidence(for: target, request: request, discussions: discussions, noteID: note.noteID)
            else { throw ReReviewVerifier.VerificationError.incompleteEvidence }
            if var previous, previous.proposal(for: evidence)?.id == previous.id,
               note.applies(previous), fresh == nil {
                previous.evidence = evidence
                records[note.noteID] = previous
                return note
            }
            guard var question = fresh ?? previous?.question else { throw ReReviewVerifier.VerificationError.incompleteEvidence }
            if let previous, previous.isPending, previous.evidence == evidence, previous.question == question {
                records[note.noteID] = previous
            } else {
                // An absent confirmation must not turn stale alternatives into new choices.
                if fresh == nil, let business = question.business {
                    question.business = .init(requirement: business.requirement, consequence: business.consequence,
                                              options: [], sources: business.sources)
                }
                let difference = previous.flatMap { old in
                    if old.needsComparison, old.answer == nil, old.evidence == evidence,
                       question.business?.availableOptions.isEmpty == false { return old.change }
                    return old.isPending && old.evidence.sameConcern(as: evidence) && old.question == question
                        ? old.change : old.changed(reason: note.reason)
                }
                records[note.noteID] = .init(key: key, question: question, evidence: evidence, change: difference)
            }
            held.insert(note.noteID)
            return .init(noteID: note.noteID, state: .uncertain, reason: note.reason,
                         summary: note.summary, manualDecision: question)
        }
        let notes = try assessment.notes.map(reconcile)
        let own = try assessment.ownReviewFindings?.map(reconcile)
        guard agentContexts.saveDecisions(Array(records.values), for: key, fromAssessment: fromAssessment) else {
            throw AssistantJobExecutor.PersistenceUnavailable()
        }
        guard !held.isEmpty else { return assessment }
        return .init(notes: notes, completedBlockedRunIDs: nil,
                     codeReviewRequests: assessment.codeReviewRequests?.filter { !held.contains($0.sourceNoteID) },
                     ownReviewFindings: own)
    }
}

extension ReReviewAssessment.Note {
    func applies(_ record: BusinessDecisionRecord) -> Bool {
        record.noteID == noteID && record.answer != nil && appliedBusinessDecisionID == record.id
            && manualDecision == nil && state != .uncertain && state != .ignoredByUser
    }
}
