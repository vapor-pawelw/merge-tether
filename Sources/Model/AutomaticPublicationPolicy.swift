import Foundation
import MergeTetherRemote

/// How one source comment affects automatic publication of a reply in AI-reply modes.
enum AIReplyTrustLane: Equatable, Sendable {
    /// Definite AI signal: automation account, generation footer or the user's per-comment AI label.
    case definite
    /// AI-looking comment from an author whose replies the user lets MergeTether publish.
    case trustedAuthor
    /// AI-looking comment from an author the user has not decided about yet; the draft asks once.
    case unconfirmed
    /// The user chose to be asked about every reply to this author.
    case authorAsks
    /// The comment is written to the user personally.
    case personal
    /// The reply could publish, but the AI check has not yet answered whether the comment is personal.
    case checkingPersonal
    case humanOrUncertain

    /// `personal` is nil until the comment's AI check answers; an unanswered check never publishes.
    init(override: AICommentOriginOverride.Classification?, automationAccount: Bool, declaredFooter: Bool,
         styleSaysAI: Bool, authorChoice: ReviewParticipationPreferences.AIReplyTrust.Choice?, personal: Bool?) {
        switch `override` {
        case .ai: self = .definite
        case .human, .uncertain: self = .humanOrUncertain
        case nil:
            // A per-comment label and an automation account are explicit; every other signal
            // yields to the author choice and to a message written to the user personally.
            if automationAccount { self = .definite }
            else if authorChoice == .alwaysAsk { self = .authorAsks }
            else if personal == true { self = .personal }
            else if declaredFooter { self = personal == nil ? .checkingPersonal : .definite }
            else if styleSaysAI, authorChoice == .replyAutomatically { self = personal == nil ? .checkingPersonal : .trustedAuthor }
            else if styleSaysAI { self = .unconfirmed }
            else { self = .humanOrUncertain }
        }
    }

    var permitsAutomaticReply: Bool { self == .definite || self == .trustedAuthor }
}

/// Stable GitLab identity; the label is presentation only.
struct PublicationIdentity: Codable, Equatable, Sendable, Identifiable {
    let host: String
    let entityID: Int
    let label: String
    var id: String { "\(host)/\(entityID)" }
}

struct PublicationAccountRule: Codable, Equatable, Identifiable, Sendable {
    enum ReplyMode: String, Codable, CaseIterable, Sendable {
        case `default`, privateDrafts, aiLooking, always
    }

    let accountID: Int
    let identity: PublicationIdentity
    var reviewFindings: MRAutomationPreference = .default
    var replies: ReplyMode = .default
    var isBot = false

    var id: String { "\(accountID)/\(identity.id)" }
    var canPublish: Bool { (!isBot && reviewFindings == .on) || replies == .aiLooking || replies == .always }

    func belongs(to accountID: Int, host: String) -> Bool {
        self.accountID == accountID && identity.host == host
    }
}

struct PublicationAccountDefaults: Equatable {
    enum Action { case disabled, draft, aiLooking, publish }
    let findings: Action
    let replies: Action
}

/// Conditional publication uses these restrictions; all mode ignores them. Empty lists add no condition.
struct AutomaticPublicationRestrictions: Codable, Equatable, Sendable {
    var repositories: [PublicationIdentity] = []
    var mergeRequestAuthors: [PublicationIdentity] = []
    var sourceCommentAuthors: [PublicationIdentity] = []
    var requireAI = false
    var allowBotReplies = false
    var accountRules: [PublicationAccountRule] = []
    // Missing in older settings, where a filter alone could grant publication.
    var publishWithinFilters: Bool? = nil

    var hasIdentityConditions: Bool {
        !repositories.isEmpty || !mergeRequestAuthors.isEmpty || !sourceCommentAuthors.isEmpty
    }
    var publishesWithinFilters: Bool { hasIdentityConditions && (publishWithinFilters ?? true) }
    var hasDefaultConditions: Bool { requireAI || allowBotReplies || publishesWithinFilters }
    var hasConditions: Bool { hasDefaultConditions || accountRules.contains(where: \.canPublish) }
    var conditionalMode: AutomationPublicationMode {
        requireAI ? .aiReplies : hasConditions ? .filtered : .manual
    }

    static func defaults(for preset: AutomationPreset?) -> Self {
        .init(requireAI: preset == .full || preset == .checkpoints || preset == .trusted,
              allowBotReplies: preset == .full || preset == .trusted)
    }
}

extension AutomaticPublicationRestrictions {
    private enum CodingKeys: String, CodingKey {
        case repositories, mergeRequestAuthors, sourceCommentAuthors, requireAI, allowBotReplies, accountRules, publishWithinFilters
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(repositories: try values.decodeIfPresent([PublicationIdentity].self, forKey: .repositories) ?? [],
                  mergeRequestAuthors: try values.decodeIfPresent([PublicationIdentity].self, forKey: .mergeRequestAuthors) ?? [],
                  sourceCommentAuthors: try values.decodeIfPresent([PublicationIdentity].self, forKey: .sourceCommentAuthors) ?? [],
                  requireAI: try values.decodeIfPresent(Bool.self, forKey: .requireAI) ?? false,
                  allowBotReplies: try values.decodeIfPresent(Bool.self, forKey: .allowBotReplies) ?? false,
                  accountRules: try values.decodeIfPresent([PublicationAccountRule].self, forKey: .accountRules) ?? [],
                  publishWithinFilters: try values.decodeIfPresent(Bool.self, forKey: .publishWithinFilters))
    }
}

struct AutomaticPublicationPolicy: Equatable, Sendable {
    let mode: AutomationPublicationMode
    let restrictions: AutomaticPublicationRestrictions
    var aiCommentCriteriaOverride: String? = nil
    var treatAssignedMergeRequestsAsOwn = true
    var allowsOtherReviewThreadReplies = false
    var threadPreferences: [String: MRAutomationPreference] = [:]

    func allows(_ draft: GitLabDraftNote, request: GitLabMergeRequest,
                discussions: [GitLabMergeRequestDiscussion]?, userID: Int, host: String,
                aiNoteIDs: Set<Int>, botNoteIDs: Set<Int> = []) -> Bool {
        guard couldAllow(draft, request: request, userID: userID, host: host) else { return false }
        let ownsRequest = request.isOwned(by: userID, includingAssignee: treatAssignedMergeRequestsAsOwn)
        let targetDiscussion = draft.discussionID.flatMap { id in discussions?.first(where: { $0.id == id }) }
        if draft.discussionID?.isEmpty == false, !ownsRequest, !allowsOtherReviewThreadReplies {
            guard targetDiscussion?.reviewRoot?.author?.id == userID else { return false }
        }
        if let discussion = targetDiscussion {
            guard !discussion.isResolvedForReview else { return false }
            let coAssignees = Set((request.assignees ?? []).map(\.id)).subtracting([userID])
            let body = DuplicateReplyDrafts.normalized(draft.note)
            if !body.isEmpty, discussion.notes.contains(where: { note in
                note.system != true && note.author.map { coAssignees.contains($0.id) } == true
                    && DuplicateReplyDrafts.normalized(note.body) == body
            }) { return false }
        }
        guard draft.discussionID?.isEmpty == false else { return true }
        let threadPreference = threadPublicationPreference(for: draft)
        let configuredReplies = usesAccountRules && restrictions.accountRules.contains {
            $0.belongs(to: userID, host: host) && $0.replies != .default
        }
        guard defaultRequiresSources || threadPreference == .on || ownsRequest || configuredReplies else {
            return mode == .all || hasDefaultPublication
        }
        guard let sources = Self.sourceNotes(for: draft, discussions: discussions, userID: userID),
              !sources.isEmpty else { return false }
        if threadPreference == .on || mode == .all { return true }
        return sources.allSatisfy { note in
            guard let authorID = note.author?.id, let noteID = note.id else { return false }
            guard matches(restrictions.sourceCommentAuthors, host: host, id: authorID) else { return false }
            switch replyMode(authorID: authorID, host: host, userID: userID) {
            case .privateDrafts: return false
            case .always: return true
            case .aiLooking: return aiNoteIDs.contains(noteID)
            case .default:
                return hasDefaultPublication && (!(defaultRequiresAI || allowsBotReplies)
                    || (defaultRequiresAI && aiNoteIDs.contains(noteID))
                    || (allowsBotReplies && botNoteIDs.contains(noteID)))
            }
        }
    }

    var hasAutomaticPublication: Bool {
        guard mode != .disabled else { return false }
        return (mode != .manual && (mode != .filtered || restrictions.hasConditions)) || threadPreferences.values.contains(.on)
    }

    func threadPublicationPreference(for draft: GitLabDraftNote) -> MRAutomationPreference {
        guard let id = draft.discussionID, !id.isEmpty else { return .default }
        return threadPreferences[id] ?? .default
    }

    /// A cheap necessary-condition check for proof warnings. It can prove that
    /// a draft is excluded without guessing missing discussion/AI evidence.
    func couldAllow(_ draft: GitLabDraftNote, request: GitLabMergeRequest, userID: Int, host: String) -> Bool {
        guard mode != .disabled else { return false }
        let preference = threadPublicationPreference(for: draft)
        guard preference != .off, userID > 0, (draft.id ?? 0) > 0, draft.authorID == userID,
              Self.safeForAutomaticPublication(draft), request.projectID > 0, request.iid > 0,
              request.author.id > 0, request.webURL.isGitLabMergeRequest(host: host, iid: request.iid) else { return false }
        guard mode == .all || draft.note?.contains(SafeMarkdown.publishAllOnlyMarker) != true else { return false }
        // A standalone status report becomes an unresolved self-discussion in GitLab.
        let owned = request.isOwned(by: userID, includingAssignee: treatAssignedMergeRequestsAsOwn)
        if (owned || request.author.id == userID), draft.discussionID?.isEmpty != false { return false }
        if preference == .on { return true }
        guard covers(request, host: host) else { return false }
        if draft.discussionID?.isEmpty == false || mode == .all { return true }
        switch reviewPreference(for: request, host: host, userID: userID) {
        case .on: return true
        case .off: return false
        case .default: return hasDefaultPublication && !defaultRequiresSources
        }
    }

    func covers(_ request: GitLabMergeRequest, host: String) -> Bool {
        switch mode {
        case .manual, .disabled: return false
        case .all: return true
        case .filtered where !restrictions.hasConditions: return false
        case .filtered, .aiReplies:
            return matches(restrictions.repositories, host: host, id: request.projectID)
                && matches(restrictions.mergeRequestAuthors, host: host, id: request.author.id)
        }
    }

    var requiresAI: Bool {
        defaultRequiresAI || (usesAccountRules && restrictions.accountRules.contains { $0.replies == .aiLooking })
    }
    var allowsBotReplies: Bool { usesAccountRules && restrictions.allowBotReplies }
    private var usesAccountRules: Bool { mode == .aiReplies || mode == .filtered }
    private var hasDefaultPublication: Bool { mode == .aiReplies || (mode == .filtered && restrictions.hasDefaultConditions) }
    private var defaultRequiresAI: Bool { mode == .aiReplies || (mode == .filtered && restrictions.requireAI) }
    private var defaultRequiresSources: Bool {
        usesAccountRules && (defaultRequiresAI || allowsBotReplies || !restrictions.sourceCommentAuthors.isEmpty)
    }

    /// Preview the inherited rule inside the configured repository scope, before per-MR or thread overrides.
    func accountDefaults(for identity: PublicationIdentity, reviewsEnabled: Bool, isBot: Bool,
                         alwaysAsk: Bool) -> PublicationAccountDefaults {
        let publishes = mode == .all || hasDefaultPublication
        let findings: PublicationAccountDefaults.Action
        if !reviewsEnabled || mode == .disabled {
            findings = .disabled
        } else if mode == .all || (publishes && !defaultRequiresSources
            && matches(restrictions.mergeRequestAuthors, host: identity.host, id: identity.entityID)) {
            findings = .publish
        } else {
            findings = .draft
        }
        let replies: PublicationAccountDefaults.Action
        if mode == .all {
            replies = .publish
        } else if !publishes || !matches(restrictions.sourceCommentAuthors, host: identity.host, id: identity.entityID) {
            replies = .draft
        } else if !defaultRequiresAI && !allowsBotReplies || isBot {
            replies = .publish
        } else {
            replies = defaultRequiresAI && !alwaysAsk ? .aiLooking : .draft
        }
        return .init(findings: findings, replies: replies)
    }

    func replyMode(authorID: Int, host: String, userID: Int) -> PublicationAccountRule.ReplyMode {
        accountRule(authorID: authorID, host: host, userID: userID)?.replies ?? .default
    }

    func requiresAI(authorID: Int, host: String, userID: Int) -> Bool {
        switch replyMode(authorID: authorID, host: host, userID: userID) {
        case .aiLooking: true
        case .default: defaultRequiresAI
        case .always, .privateDrafts: false
        }
    }

    func isDeclaredBot(authorID: Int, host: String, userID: Int) -> Bool {
        accountRule(authorID: authorID, host: host, userID: userID)?.isBot == true
    }

    func requiresPreparedReviewFinding(_ draft: GitLabDraftNote, request: GitLabMergeRequest, host: String, userID: Int) -> Bool {
        draft.discussionID?.isEmpty != false && reviewPreference(for: request, host: host, userID: userID) == .on
    }

    private func reviewPreference(for request: GitLabMergeRequest, host: String, userID: Int) -> MRAutomationPreference {
        guard let rule = accountRule(authorID: request.author.id, host: host, userID: userID), !rule.isBot else { return .default }
        return rule.reviewFindings
    }

    private func accountRule(authorID: Int, host: String, userID: Int) -> PublicationAccountRule? {
        guard usesAccountRules, authorID > 0, userID > 0 else { return nil }
        return restrictions.accountRules.first { $0.identity.entityID == authorID && $0.belongs(to: userID, host: host) }
    }

    private func matches(_ identities: [PublicationIdentity], host: String, id: Int) -> Bool {
        identities.isEmpty || identities.contains { $0.host == host && $0.entityID == id && id > 0 }
    }

    static func safeForAutomaticPublication(_ draft: GitLabDraftNote) -> Bool {
        draft.note.map(SafeMarkdown.withoutPublicationMarker)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            && !DraftPublicationRisk.hasSideEffects(draft)
    }

    /// Sources are the incoming exchange after our last reply before the newest
    /// external comment. Our later replies do not erase that exchange.
    static func sourceNotes(for draft: GitLabDraftNote, discussions: [GitLabMergeRequestDiscussion]?,
                            userID: Int) -> [GitLabMergeRequestDiscussion.Note]? {
        guard let threadID = draft.discussionID, !threadID.isEmpty,
              let threads = discussions?.filter({ $0.id == threadID }), threads.count == 1 else { return nil }
        return sourceNotes(in: threads[0], userID: userID)
    }

    static func incomingDiscussionIDs(in discussions: [GitLabMergeRequestDiscussion]?, userID: Int) -> Set<String>? {
        guard let discussions, userID > 0 else { return nil }
        var seen: Set<String> = [], incoming: Set<String> = []
        for thread in discussions {
            guard let id = thread.id, !id.isEmpty, seen.insert(id).inserted,
                  let sources = sourceNotes(in: thread, userID: userID) else { return nil }
            if !sources.isEmpty { incoming.insert(id) }
        }
        return incoming
    }

    private static func sourceNotes(in thread: GitLabMergeRequestDiscussion, userID: Int) -> [GitLabMergeRequestDiscussion.Note]? {
        let notes = thread.notes.filter { $0.system != true }
        guard notes.allSatisfy({ ($0.id ?? 0) > 0 && ($0.author?.id ?? 0) > 0 }),
              Set(notes.compactMap(\.id)).count == notes.count else { return nil }
        let lastIncoming = notes.filter { $0.author?.id != userID }.compactMap(\.id).max() ?? 0
        let lastReply = notes.filter { $0.author?.id == userID && ($0.id ?? 0) < lastIncoming }
            .compactMap(\.id).max() ?? 0
        return notes.filter { $0.author?.id != userID && ($0.id ?? 0) > lastReply }
    }
}

enum AutomationCheckpoint: CaseIterable {
    case approval, followUpPush, pipelineOwnership, startNewReviews, ownThreadResolution, acceptedFeedbackResolution
}

extension AutomationSettings {
    func publicationDefaults(for identity: PublicationIdentity, isBot: Bool, alwaysAsk: Bool) -> PublicationAccountDefaults {
        var policy = automaticPublicationPolicy
        if !hasGlobalPublicationConsent && publicationMode != .disabled {
            policy = .init(mode: .manual, restrictions: publicationRestrictions)
        }
        return policy.accountDefaults(for: identity,
            reviewsEnabled: hasAutomaticActionConsent && reviewRequested.isEnabled && reviewRequested.runner == .assistant,
            isBot: isBot, alwaysAsk: alwaysAsk)
    }

    var automaticPublicationPolicy: AutomaticPublicationPolicy {
        .init(mode: publicationMode, restrictions: publicationRestrictions, aiCommentCriteriaOverride: aiCommentCriteriaOverride,
              allowsOtherReviewThreadReplies: publishOtherReviewThreadReplies)
    }

    var needsAIAssessment: Bool { automaticPublicationPolicy.requiresAI }
    var publishesAllComments: Bool { publicationMode == .all }
    var showsPublicationExceptions: Bool { autoReplyEnabled && !publishesAllComments }

    /// Old Drafts configurations and rules saved with public actions off can
    /// contain permissions that the user has not enabled for publication.
    var publicationRulesPaused: Bool {
        (publicationMode == .manual && publicationRestrictions.hasConditions)
            || (!hasGlobalPublicationConsent && automaticPublicationPolicy.hasAutomaticPublication)
    }

    mutating func enableSavedPublicationRules() {
        guard publicationRulesPaused else { return }
        configurePublicationRulesIndependently()
        if publicationMode == .manual { setConditionalPublication(aiReplies: publicationRestrictions.requireAI) }
    }

    /// Project the implicit AI setting of legacy profiles without saving a change on read.
    var publicationExceptions: AutomaticPublicationRestrictions {
        get {
            var rules = publicationRestrictions
            if publicationMode == .aiReplies { rules.requireAI = true }
            return rules
        }
        set {
            guard showsPublicationExceptions, !publicationRulesPaused else { return }
            var rules = newValue
            if rules.publishWithinFilters == nil {
                // New scope filters only limit the current grants. Preserve an
                // existing filter-only grant from before this choice was explicit.
                rules.publishWithinFilters = publicationRestrictions.publishesWithinFilters
                    && !automaticAIReplies && !publicationRestrictions.allowBotReplies
            }
            publicationRestrictions = rules
            if rules.hasConditions { setAutomaticAIReplies(rules.requireAI) }
            else { publicationMode = .manual }
        }
    }

    var automaticAIReplies: Bool {
        let mode = publishesAllComments ? rulesBeforePublishAll?.mode ?? .all : publicationMode
        return switch mode {
        case .all, .filtered: publicationRestrictions.requireAI
        case .aiReplies: true
        case .manual, .disabled: false
        }
    }

    mutating func setAutomaticAIReplies(_ enabled: Bool) {
        configurePublicationRulesIndependently()
        let wasAll = publishesAllComments
        publicationRestrictions.requireAI = enabled
        if wasAll { publicationMode = .all }
        else { setConditionalPublication(aiReplies: enabled) }
    }

    mutating func publicationFiltersChanged() {
        configurePublicationRulesIndependently()
        if !publishesAllComments { setConditionalPublication(aiReplies: automaticAIReplies) }
    }

    private mutating func setConditionalPublication(aiReplies: Bool) {
        publicationRestrictions.requireAI = aiReplies
        publicationMode = publicationRestrictions.conditionalMode
    }

    mutating func resetPublication(to preset: AutomationPreset) {
        guard autoReplyEnabled else { return }
        switch preset {
        case .full: setPublishAllComments(true)
        case .checkpoints: setPublishAllComments(false)
        case .trusted:
            configurePublicationRulesIndependently()
            publicationMode = preset.defaultPublicationMode
        case .safe, .manual: publicationMode = .manual
        }
    }

    mutating func resetPublicationRestrictions() {
        configurePublicationRulesIndependently()
        let wasAll = publishesAllComments
        publicationRestrictions = .defaults(for: baselinePreset)
        if wasAll { publicationMode = .all }
        else { setAutomaticAIReplies(publicationRestrictions.requireAI) }
    }

    mutating func resetCheckpoint(_ checkpoint: AutomationCheckpoint, to preset: AutomationPreset) {
        var defaults = self
        defaults.applyPreset(preset, for: assistant)
        switch checkpoint {
        case .approval: autoApproveMode = defaults.autoApproveMode
        case .followUpPush: allowFollowUpPush = defaults.allowFollowUpPush
        case .pipelineOwnership: autoClaimPipelineFailures = defaults.autoClaimPipelineFailures
        case .startNewReviews: startNewReviewsAutomatically = defaults.startNewReviewsAutomatically
        case .ownThreadResolution: autoResolveOwnReviewThreads = defaults.autoResolveOwnReviewThreads
        case .acceptedFeedbackResolution: autoResolveAcceptedFeedback = defaults.autoResolveAcceptedFeedback
        }
    }
}
