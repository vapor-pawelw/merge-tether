import Foundation

extension SettingsManager {
    struct CommentReviewProgress: Codable, Equatable, Sendable {
        struct RegeneratedDraft: Codable, Hashable, Sendable {
            let id: Int
            let authorID: Int
            let bodyDigest: String

            init?(_ draft: GitLabDraftNote) {
                guard let id = draft.id, id > 0, draft.authorID > 0, let body = draft.note else { return nil }
                self.id = id
                authorID = draft.authorID
                bodyDigest = AICommentAssessmentStore.digest(body)
            }
        }

        struct ManualDraftIntent: Codable, Hashable, Sendable {
            let authorID: Int
            let discussionID: String?
            let bodyDigest: String

            init(authorID: Int, discussionID: String?, body: String) {
                self.init(authorID: authorID, discussionID: discussionID, bodyDigest: AICommentAssessmentStore.digest(body))
            }

            init(authorID: Int, discussionID: String?, bodyDigest: String) {
                self.authorID = authorID
                self.discussionID = discussionID
                self.bodyDigest = bodyDigest
            }
        }

        struct AutomaticPublication: Codable, Equatable, Sendable {
            let userID: Int
            let requestContext: String
            let snapshot: CommentReviewSnapshot
            var publishedBodyDigests: [Int: String] = [:]

            var evidenceContext: EvidenceContext { .init(recoveryContext: .init(requestContext)) }

            init?(request: GitLabMergeRequest?, snapshot: CommentReviewSnapshot?, userID: Int) {
                guard let request, let snapshot, snapshot.covers(request), userID > 0 else { return nil }
                self.userID = userID
                requestContext = request.draftProofRecoveryContextFingerprint
                self.snapshot = snapshot
            }
        }

        var observedDraftIDs: Set<Int> = []
        var confirmedPublishedDraftIDs: Set<Int> = []
        var automaticPublication: AutomaticPublication?
        var regeneratedDrafts: Set<RegeneratedDraft>?
        var manualDraftIntents: Set<ManualDraftIntent>?
        var manualReplies: ManualReplyCheckpoint?
        var confirmedReplies: ManualReplyCheckpoint?

        private enum CodingKeys: String, CodingKey {
            case observedDraftIDs, automaticPublication, regeneratedDrafts, manualDraftIntents, manualReplies, confirmedReplies
            case confirmedPublishedDraftIDs = "automaticallyPublishedDraftIDs"
        }
    }

    func holdDraftForManualPublication(_ draft: GitLabDraftNote, for target: MRAutomationScope.Target,
                                       completing intent: CommentReviewProgress.ManualDraftIntent? = nil) -> Bool {
        guard target.iid != nil, let held = CommentReviewProgress.RegeneratedDraft(draft) else { return false }
        pendingCommentReviews.insert(target)
        var progress = commentReviewProgress[target] ?? .init()
        progress.observedDraftIDs.insert(held.id)
        progress.confirmedPublishedDraftIDs.remove(held.id)
        progress.automaticPublication = nil
        var regenerated = progress.regeneratedDrafts ?? []
        regenerated.insert(held)
        progress.regeneratedDrafts = regenerated
        if let intent { progress.manualDraftIntents?.remove(intent) }
        commentReviewProgress[target] = progress
        return save() && persistenceDegraded.isEmpty
    }

    func requiresManualPublication(_ draft: GitLabDraftNote, for target: MRAutomationScope.Target) -> Bool {
        guard let held = CommentReviewProgress.RegeneratedDraft(draft) else { return false }
        let progress = commentReviewProgress[target]
        if progress?.regeneratedDrafts?.contains(held) == true { return true }
        let intent = CommentReviewProgress.ManualDraftIntent(authorID: held.authorID,
            discussionID: draft.discussionID, bodyDigest: held.bodyDigest)
        return progress?.manualDraftIntents?.contains(intent) == true
    }

    func reserveManualDraft(_ intent: CommentReviewProgress.ManualDraftIntent, for target: MRAutomationScope.Target) -> Bool {
        var progress = commentReviewProgress[target] ?? .init()
        var intents = progress.manualDraftIntents ?? []
        intents.insert(intent)
        progress.manualDraftIntents = intents
        commentReviewProgress[target] = progress
        return save() && persistenceDegraded.isEmpty
    }

    func commentReviewRevision(for target: MRAutomationScope.Target) -> UInt64 {
        commentReviewRevisions[target, default: 0]
    }

    func observeCommentReview(_ drafts: [GitLabDraftNote], for target: MRAutomationScope.Target, revision: UInt64) {
        if recordCommentReview(drafts, for: target, revision: revision) { save() }
    }

    /// Polls group observations into their refresh checkpoint. Publication still saves immediately.
    @discardableResult
    func recordCommentReview(_ drafts: [GitLabDraftNote], for target: MRAutomationScope.Target, revision: UInt64) -> Bool {
        guard !drafts.isEmpty, target.iid != nil, commentReviewRevision(for: target) == revision else { return false }
        // Even a no-op in-place mutation wakes Observation and marks the archive dirty.
        let inserted = !pendingCommentReviews.contains(target)
        let previous = commentReviewProgress[target]
        var progress = previous ?? .init()
        progress.observedDraftIDs.formUnion(drafts.compactMap(\.id))
        guard inserted || progress != previous else { return false }
        if inserted { pendingCommentReviews.insert(target) }
        if progress != previous { commentReviewProgress[target] = progress }
        return true
    }

    func recordConfirmedCommentPublication(_ drafts: [GitLabDraftNote], for target: MRAutomationScope.Target,
                                           revision: UInt64? = nil, evidence: CommentReviewProgress.AutomaticPublication? = nil) {
        guard pendingCommentReviews.contains(target),
              revision == nil || revision == commentReviewRevision(for: target) else { return }
        let previous = commentReviewProgress[target]
        var progress = previous ?? .init()
        if let evidence {
            // Keep the context from before the first successful write, including across batches.
            if progress.confirmedPublishedDraftIDs.isEmpty { progress.automaticPublication = evidence }
            if let publication = progress.automaticPublication, publication.userID == evidence.userID,
               publication.evidenceContext.binds(to: evidence.evidenceContext, policy: .recoveryDigest) {
                for draft in drafts {
                    guard let id = draft.id, let body = draft.note, draft.authorID == evidence.userID else { continue }
                    progress.automaticPublication?.publishedBodyDigests[id] = AICommentAssessmentStore.digest(body)
                }
            }
        }
        progress.confirmedPublishedDraftIDs.formUnion(drafts.compactMap(\.id))
        guard progress != previous else { return }
        commentReviewProgress[target] = progress
        save()
    }

    func automaticCommentReviewCompletion(for target: MRAutomationScope.Target) -> CommentReviewProgress.AutomaticPublication? {
        guard canAutomaticallyFinishCommentReview(for: target), let progress = commentReviewProgress[target],
              let evidence = progress.automaticPublication,
              progress.observedDraftIDs.isSubset(of: Set(evidence.publishedBodyDigests.keys)) else { return nil }
        return evidence
    }

    func invalidateAutomaticCommentReviewCompletion(for target: MRAutomationScope.Target) {
        guard commentReviewProgress[target]?.automaticPublication != nil else { return }
        commentReviewProgress[target]?.automaticPublication = nil
        save()
    }

    func canAutomaticallyFinishCommentReview(for target: MRAutomationScope.Target) -> Bool {
        guard pendingCommentReviews.contains(target), let progress = commentReviewProgress[target],
              pendingManualReplies(for: target) == nil,
              !progress.observedDraftIDs.isEmpty else { return false }
        return progress.observedDraftIDs.isSubset(of: progress.confirmedPublishedDraftIDs)
    }

    func beginCommentReview(for target: MRAutomationScope.Target) {
        guard target.iid != nil, !pendingCommentReviews.contains(target) else { return }
        pendingCommentReviews.insert(target)
        save()
    }

    func pendingManualReplies(for target: MRAutomationScope.Target) -> ManualReplyCheckpoint? {
        guard automation.publicationMode == .disabled, pendingCommentReviews.contains(target) else { return nil }
        return commentReviewProgress[target]?.manualReplies
    }

    func waitForManualReplies(_ checkpoint: ManualReplyCheckpoint, for target: MRAutomationScope.Target) {
        guard automation.publicationMode == .disabled, target.iid != nil,
              pendingManualReplies(for: target) != checkpoint else { return }
        pendingCommentReviews.insert(target)
        var progress = commentReviewProgress[target] ?? .init()
        progress.manualReplies = checkpoint
        progress.automaticPublication = nil
        commentReviewProgress[target] = progress
        save()
    }

    /// Keep the ordinary review hold when its old reply request no longer describes the MR.
    /// A new assessment may ask for replies again. The old button can no longer confirm them.
    func invalidateChangedReplyRequest(for target: MRAutomationScope.Target, request: GitLabMergeRequest,
                                       discussions: [GitLabMergeRequestDiscussion], userID: Int) {
        guard let pending = pendingManualReplies(for: target), pending.userID == userID,
              request.projectID == target.projectID, request.iid == target.iid,
              request.webURL.isGitLabMergeRequest(host: target.host, iid: request.iid),
              !pending.matches(request, discussions: discussions, userID: userID) else { return }
        commentReviewProgress[target]?.manualReplies = nil
        commentReviewRevisions[target, default: 0] &+= 1
        save()
    }

    func confirmedManualReplies(for target: MRAutomationScope.Target, request: GitLabMergeRequest,
                                discussions: [GitLabMergeRequestDiscussion], userID: Int) -> Set<Int> {
        guard automation.publicationMode == .disabled, request.projectID == target.projectID, request.iid == target.iid,
              request.webURL.isGitLabMergeRequest(host: target.host, iid: request.iid),
              owns(request, userID: userID), let confirmed = commentReviewProgress[target]?.confirmedReplies,
              confirmed.matches(request, discussions: discussions, userID: userID) else { return [] }
        return confirmed.noteIDs
    }

    /// Only the explicit, live-checked continue action may convert a pending handoff into a confirmation.
    func confirmManualReplies(_ checkpoint: ManualReplyCheckpoint, for target: MRAutomationScope.Target) -> Bool {
        guard pendingManualReplies(for: target) == checkpoint, let previous = commentReviewProgress[target] else { return false }
        pendingCommentReviews.remove(target)
        commentReviewProgress[target] = .init(confirmedReplies: checkpoint)
        commentReviewRevisions[target, default: 0] &+= 1
        guard save() else {
            pendingCommentReviews.insert(target)
            commentReviewProgress[target] = previous
            save()
            return false
        }
        return true
    }

    func completeCommentReview(for target: MRAutomationScope.Target) {
        if removePendingCommentReview(for: target) { save() }
    }

    @discardableResult
    func removePendingCommentReview(for target: MRAutomationScope.Target) -> Bool {
        guard pendingCommentReviews.contains(target) else { return false }
        pendingCommentReviews.remove(target)
        if commentReviewProgress[target] != nil { commentReviewProgress.removeValue(forKey: target) }
        commentReviewRevisions[target, default: 0] &+= 1
        return true
    }

    func storedActionPreference(_ action: MRAutomaticAction, for target: MRAutomationScope.Target) -> MRAutomationPreference {
        if action == .approval, let independent = independentApprovalPreferences[target] { return independent }
        let optedOut = switch action {
        case .commentPublication: autoPublishOptOuts.contains(target)
        case .merge: autoMergeOptOuts.contains(target)
        case .approval: autoApproveOptOuts.contains(target)
        }
        if optedOut { return .off }
        let optedIn = action == .merge ? autoMergeOptIns.contains(target) : automaticActionOptIns[action]?.contains(target) == true
        return optedIn ? .on : .default
    }

    func actionPreference(_ action: MRAutomaticAction, for target: MRAutomationScope.Target) -> MRAutomationPreference {
        if automation.scope[target] == .paused { return .off }
        if action == .approval, let independent = independentApprovalPreferences[target] { return independent }
        if automation.scope.followsActionDefaults(for: target) { return .default }
        return storedActionPreference(action, for: target)
    }

    func autoMergePreference(for target: MRAutomationScope.Target) -> MRAutomationPreference {
        actionPreference(.merge, for: target)
    }

    func setAutoMergePreference(_ preference: MRAutomationPreference, for target: MRAutomationScope.Target) {
        setActionPreference(preference, for: .merge, target: target)
    }

    func setActionPreference(_ preference: MRAutomationPreference, for action: MRAutomaticAction, target: MRAutomationScope.Target) {
        guard target.iid != nil else { return }
        if action == .approval, independentApprovalPreferences[target] != nil {
            independentApprovalPreferences[target] = preference == .default ? nil : preference
        }
        func update(_ targets: inout Set<MRAutomationScope.Target>, when selected: MRAutomationPreference) {
            if preference == selected { targets.insert(target) }
            else { targets.remove(target) }
        }
        switch action {
        case .commentPublication: update(&autoPublishOptOuts, when: .off)
        case .approval: update(&autoApproveOptOuts, when: .off)
        case .merge:
            update(&autoMergeOptOuts, when: .off)
            update(&autoMergeOptIns, when: .on)
            return
        }
        var optedIn = automaticActionOptIns[action] ?? []
        update(&optedIn, when: .on)
        automaticActionOptIns[action] = optedIn.isEmpty ? nil : optedIn
    }

    func isReviewPausedByRule(_ target: MRAutomationScope.Target) -> Bool {
        automation.scope[target] == .paused && reviewAssignments.incomingReviewFilter.entries[target]?.outcome == .paused
    }

    /// An intake rule can only narrow the current policy. In particular, setting the MR
    /// to On to edit individual actions would also opt a draft or excluded repository in.
    func saveIncomingReviewRestrictions(paused: Set<MRAutomationScope.Target>,
                                        disabledActions: [MRAutomationScope.Target: [MRAutomaticAction]]) -> Bool {
        guard automaticActionsAllowed else { return false }
        let previousScope = automation.scope
        let previousApproval = autoApproveOptOuts
        let previousMerge = autoMergeOptOuts
        let previousPublication = autoPublishOptOuts
        for target in paused {
            automation.scope[target] = .paused
            // Direct intake normally skips paused targets. Track these without adding
            // the temporary hold that would be lifted by starting a manual review.
            if addNewReviewsToReviewed, let entry = reviewAssignments.incomingReviewFilter.entries[target] {
                automation.scope.adoptAutomatically(target)
                automation.scope.rememberRepository(entry.url.gitLabProjectPath, for: target)
            }
        }
        for (target, actions) in disabledActions {
            for action in actions where storedActionPreference(action, for: target) == .default {
                setActionPreference(.off, for: action, target: target)
            }
        }
        guard save(), automaticActionsAllowed else {
            automation.scope = previousScope
            autoApproveOptOuts = previousApproval
            autoMergeOptOuts = previousMerge
            autoPublishOptOuts = previousPublication
            save()
            return false
        }
        return true
    }

    func hasAutoMergeOptIn(host: String?, username: String?) -> Bool {
        guard let host, let username else { return false }
        return autoMergeOptIns.contains {
            $0.account == .init(host: host, username: username) && $0.iid != nil && actionPreference(.merge, for: $0) == .on
        }
    }

    func hasAutomaticActionOptIn(host: String? = nil, username: String? = nil) -> Bool {
        MRAutomaticAction.allCases.contains { action in
            var optedIn = action == .merge ? autoMergeOptIns : automaticActionOptIns[action] ?? []
            if action == .approval { optedIn.formUnion(independentApprovalPreferences.keys) }
            return optedIn.contains { target in
                target.iid != nil && (host == nil || host == target.host)
                    && (username == nil || (target.userID == nil && username == target.username))
                    && actionPreference(action, for: target) == .on
            }
        }
    }

    func hasConfiguredAutomation(for target: MRAutomationScope.Target) -> Bool {
        configuredAutomation.hasEnabledAutomation || (configuredAutomation.hasAutomaticPublicActionConsent
            && MRAutomaticAction.allCases.contains { actionPreference($0, for: target) == .on })
    }

    /// Action preference only. Automatic writes also require consent, scope and fresh evidence.
    func actionIsAutomatic(_ action: MRAutomaticAction, for target: MRAutomationScope.Target) -> Bool {
        actionPreference(action, for: target) != .off
    }

    func setActionAutomatic(_ action: MRAutomaticAction, enabled: Bool, for target: MRAutomationScope.Target) {
        setActionPreference(enabled ? .default : .off, for: action, target: target)
    }

    func publicationPolicy(for target: MRAutomationScope.Target) -> AutomaticPublicationPolicy {
        if automation.publicationMode == .disabled { return automation.automaticPublicationPolicy }
        let preference = actionPreference(.commentPublication, for: target)
        let effectiveMode: AutomationPublicationMode = switch preference {
        case .default: configuredAutomation.hasGlobalPublicationConsent ? automation.publicationMode : .manual
        case .on: .all
        case .off: .manual
        }
        var restrictions = automation.publicationRestrictions
        let hasAccountPublication = effectiveMode == .aiReplies && restrictions.accountRules.contains {
            $0.identity.host == target.host && $0.canPublish
        }
        if hasAccountPublication { restrictions.requireAI = true }
        return .init(mode: hasAccountPublication ? .filtered : effectiveMode, restrictions: restrictions,
                     aiCommentCriteriaOverride: automation.aiCommentCriteriaOverride,
                     treatAssignedMergeRequestsAsOwn: treatAssignedMergeRequestsAsOwn,
                     allowsOtherReviewThreadReplies: automation.publishOtherReviewThreadReplies,
                     threadPreferences: threadPublicationPermissions(for: target))
    }

    func confirmAssignedOwnership(_ request: GitLabMergeRequest, target: MRAutomationScope.Target) -> Bool {
        guard automaticActionsAllowed, configuredAutomation.hasEnabledAutomation,
              automation.scope.awaitsAssignmentClaim(request, target: target) else { return false }
        let previous = automation.scope
        automation.scope.claimAssignment(for: target)
        if save() { return true }
        automation.scope = previous
        save()
        return false
    }

    /// A pending audit affects automatic execution for this account and MR until its reads recover.
    var effectiveAutomationScope: MRAutomationScope {
        var scope = automation.scope
        for handoff in handoffsAwaitingAudit {
            scope[scopedTarget(for: handoff)] = .paused
        }
        for target in ignoredMergeRequests { scope[target] = .paused }
        return scope
    }

    /// Policy admission only. Action executors retain their current fresh evidence checks.
    /// Presentation passes `ignoringGlobalSuspension` so the killswitch does not change how MRs look.
    func permitsAutomaticAction(_ action: MRAutomaticAction, for request: GitLabMergeRequest,
                                target: MRAutomationScope.Target, ignoringGlobalSuspension: Bool = false) -> Bool {
        let automation = ignoringGlobalSuspension ? configuredAutomation : automation
        guard automaticActionsAllowed, ignoringGlobalSuspension || accountReadyForWrites(target),
              permitsBoardAutomation(request.webURL, target: target),
              automation.hasAutomaticActionConsent,
              action == .commentPublication || automation.hasAutomaticPublicActionConsent,
              effectiveAutomationScope[target] != .paused else { return false }
        if action != .commentPublication, pendingCommentReviews.contains(target) { return false }
        guard request.projectID == target.projectID, request.iid == target.iid,
              request.webURL.isGitLabMergeRequest(host: target.host, iid: request.iid),
              action == .commentPublication || actionIsAutomatic(action, for: target),
              automation.scope.permits(request, host: target.host, username: target.username) else { return false }
        return switch action {
        case .commentPublication: publicationPolicy(for: target).hasAutomaticPublication
        case .merge:
            owns(request, username: target.username) && request.draft == false
                && request.detailedMergeStatus != .draftStatus
                && automation.permitsAutoMerge(project: request.webURL.gitLabProjectPath,
                    optedIn: autoMergePreference(for: target) == .on,
                    hasOtherAssignees: request.hasOtherAssignees(than: target.username),
                    isAuthor: request.author.username == target.username)
        case .approval: automation.autoApproveEnabled || actionPreference(.approval, for: target) == .on
        }
    }
}
