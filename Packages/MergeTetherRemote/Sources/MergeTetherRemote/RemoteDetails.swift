import Foundation
import Observation

public struct RemoteDetailRequest: Codable, Equatable, Sendable {
    public let id: UUID
    public let hostSession: UUID
    public let account: String
    public let cardID: String
    public let cardDigest: String
    public let contentDigest: String?
    public let cachedOnly: Bool?
    public let reviewSeenToken: String?
    public init(card: RemoteCard, board: RemoteBoard, presentationIndependent: Bool = false, cachedOnly: Bool? = nil,
                reviewSeenToken: String? = nil) throws {
        guard card.id.utf8.count <= 128, board.account.utf8.count <= 1_024 else { throw RemoteProtocolError.invalid }
        id = UUID(); hostSession = board.hostSession; account = board.account
        cardID = card.id; cardDigest = try RemoteDigest.token(card)
        contentDigest = presentationIndependent ? card.detailContextDigest : nil
        self.cachedOnly = cachedOnly
        self.reviewSeenToken = reviewSeenToken
    }
    public func reviewSeenAction(in board: RemoteBoard) -> RemoteAction? {
        guard let reviewSeenToken, contentDigest != nil, !board.partial, matches(board),
              let card = board.lanes.first(where: { $0.id == .reviewed })?.cards.first(where: { $0.id == cardID }),
              let action = card.reviewSeenAction, action.token == reviewSeenToken else { return nil }
        return action
    }
    public func matches(_ board: RemoteBoard) -> Bool { matchingCard(in: board) != nil }

    /// The provider suffix belongs to the wire identity. Strip it only for the owning monitor’s local rows.
    public func matchingCard(in board: RemoteBoard) -> RemoteCard? {
        guard isValid, hostSession == board.hostSession, account == board.account else { return nil }
        return board.card(id: cardID) { card in
            if let contentDigest { return card.detailContextDigest == contentDigest }
            if matchesCardDigest(card) { return true }
            var legacyCard = card
            if legacyCard.presentation?.approvalNotice != nil {
                legacyCard.presentation?.approvalNotice = nil
                if matchesCardDigest(legacyCard) { return true }
            }
            if legacyCard.presentation?.stepStyle?.stepDetails != nil {
                legacyCard.presentation?.stepStyle?.stepDetails = nil
                if matchesCardDigest(legacyCard) { return true }
            }
            if legacyCard.presentation?.reviewSummary?.detailIsQuote != nil {
                legacyCard.presentation?.reviewSummary?.detailIsQuote = nil
                if matchesCardDigest(legacyCard) { return true }
            }
            if legacyCard.presentation?.reviewSummary != nil {
                legacyCard.presentation?.reviewSummary = nil
                if matchesCardDigest(legacyCard) { return true }
            }
            // Phones before the timeline still know the step labels and chip text.
            if var text = legacyCard.presentation, text.stepStyle != nil ||
                text.chips.contains(where: { $0.timelineElement != nil || $0.timelineFailure != nil }) {
                text.stepStyle = nil
                for index in text.chips.indices {
                    text.chips[index].timelineElement = nil
                    text.chips[index].timelineFailure = nil
                }
                legacyCard.presentation = text
                if matchesCardDigest(legacyCard) { return true }
            }
            if card.presentation?.reviewApprovedByViewer != nil {
                legacyCard.presentation?.reviewApprovedByViewer = nil
                if matchesCardDigest(legacyCard) { return true }
            }
            guard card.presentation?.nextStepExplainsStatus != nil else { return false }
            legacyCard.presentation?.nextStepExplainsStatus = nil
            return matchesCardDigest(legacyCard)
        }
    }
    /// Older phones drop fields they do not know before hashing the card they open:
    /// action links and discussion destinations, the pending-drafts line and reply recipients,
    /// and before those the author identity. Phones may also omit the automatic approval note, dependency sources or assignees.
    private func matchesCardDigest(_ current: RemoteCard) -> Bool {
        if (try? RemoteDigest.token(current)) == cardDigest { return true }
        let card = current.withoutDependencyBadgeDetails
        if (try? RemoteDigest.token(card)) == cardDigest { return true }
        var withoutPeopleMessages = card
        withoutPeopleMessages.presentation?.statusPeopleMessage = nil
        withoutPeopleMessages.presentation?.requirementPeopleMessage = nil
        withoutPeopleMessages.presentation?.pendingDraftsPeopleMessage = nil
        var withoutActions = withoutPeopleMessages
        withoutActions.primaryCTA?.actionID = nil
        withoutActions.presentation?.secondaryCTA?.actionID = nil
        var withoutDrafts = withoutActions
        withoutDrafts.presentation?.pendingDrafts = nil
        for index in withoutDrafts.drafts.indices { withoutDrafts.drafts[index].replyRecipients = nil }
        var legacy = withoutDrafts
        legacy.presentation?.authorUsername = nil
        legacy.presentation?.authorAvatarURL = nil
        let currentVersions = [card, withoutPeopleMessages, withoutActions, withoutDrafts, legacy]
        let versions = currentVersions + currentVersions.map { version in
            var version = version
            version.presentation?.approvalPeople = nil
            version.presentation?.viewerApprovalID = nil
            return version
        }
        let olderDestinations = versions.map { version in
            var version = version
            if version.primaryCTA?.destination == .discussions { version.primaryCTA?.destination = .overview }
            if version.presentation?.secondaryCTA?.destination == .discussions { version.presentation?.secondaryCTA?.destination = .overview }
            return version
        }
        let supported = versions + olderDestinations
        let withoutApprovalNote = supported.map { version in
            var version = version
            version.presentation?.approvedWithOpenFindings = nil
            return version
        }
        let candidates = supported + withoutApprovalNote
        let compatible = card.dependencies?.predecessors.contains(where: { $0.sources != nil }) == true
            ? candidates + candidates.map(\.withoutDependencySources) : candidates
        let withLegacyIssueMetadata = card.issues == nil ? compatible : compatible + compatible.map { version in
            var version = version
            version.issues = nil
            return version
        }
        let withoutAssignees: [RemoteCard] = card.presentation?.assignees == nil ? [] : withLegacyIssueMetadata.map { version in
            var version = version
            version.presentation?.assignees = nil
            return version
        }
        // The first variant is the unmodified card checked above.
        return (withLegacyIssueMetadata + withoutAssignees).dropFirst().contains {
            (try? RemoteDigest.token($0)) == cardDigest
        }
    }
    public var isValid: Bool {
        guard cardID.utf8.count <= 128, account.utf8.count <= 1_024,
              cardDigest.utf8.count == 64 else { return false }
        guard let contentDigest else { return true }
        return contentDigest.utf8.count == 64
    }
}

/// A GitLab person; optional so older paired installations keep decoding details.
public struct RemotePerson: Codable, Equatable, Sendable {
    public var name: String?
    public var username: String?
    public let avatarURL: URL?
    public init(name: String?, username: String?, avatarURL: URL? = nil) {
        self.name = name; self.username = username; self.avatarURL = avatarURL
    }

    public func profileURL(on source: URL?) -> URL? {
        let handle = (username ?? "").trimmingCharacters(in: .whitespacesAndNewlines).drop(while: { $0 == "@" })
        guard handle.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_.-]*/) != nil, !handle.hasSuffix("."),
              let source, var parts = URLComponents(url: source, resolvingAgainstBaseURL: false),
              ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil else { return nil }
        parts.path = "/" + handle
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }

    func clipped(_ text: (String, Int) -> String) -> Self {
        .init(name: name.map { text($0, 512) }, username: username.map { text($0, 256) }, avatarURL: avatarURL)
    }
}

public struct RemoteDetailField: Codable, Equatable, Sendable {
    public var label: String
    public var value: String
    public let url: URL?
    /// When set, the label names this person and the phone shows them with an avatar.
    public var person: RemotePerson?
    public var peopleMessage: RemotePeopleMessage?
    public var supportingText: String?
    public init(label: String, value: String, url: URL? = nil, person: RemotePerson? = nil,
                peopleMessage: RemotePeopleMessage? = nil, supportingText: String? = nil) {
        self.label = label; self.value = value; self.url = url; self.person = person
        self.peopleMessage = peopleMessage; self.supportingText = supportingText
    }
}

public struct RemoteApprovalPerson: Codable, Equatable, Identifiable, Sendable {
    public enum Status: String, Codable, Sendable { case approved, previouslyApproved, commented, assigned }
    public let id: Int
    public var name: String
    public var username: String
    public let status: Status
    public let changedAt: Date?
    public let avatarURL: URL?
    public let isAssignedReviewer: Bool?
    public init(id: Int, name: String, username: String, status: Status, changedAt: Date? = nil, avatarURL: URL? = nil,
                isAssignedReviewer: Bool? = nil) {
        self.id = id; self.name = name; self.username = username; self.status = status; self.changedAt = changedAt
        self.avatarURL = avatarURL
        self.isAssignedReviewer = isAssignedReviewer
    }
}

public struct RemoteApprovalRule: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var name: String
    public let required: Int
    public let approved: Bool?
    public var approvedBy: [String]
    public init(id: String, name: String, required: Int, approved: Bool?, approvedBy: [String] = []) {
        self.id = id; self.name = name; self.required = required; self.approved = approved; self.approvedBy = approvedBy
    }
}

public struct RemoteApprovalDetails: Codable, Equatable, Sendable {
    public var progress: RemoteApprovalProgress?
    public var people: [RemoteApprovalPerson]
    public var rules: [RemoteApprovalRule]?
    public let requirementsSatisfied: Bool?
    public let historyAvailable: Bool
    public var truncated = false
    public var viewerApprovalID: Int?
    public var viewerApproval: RemoteApprovalPerson? {
        people.first { $0.id == viewerApprovalID && [.approved, .previouslyApproved].contains($0.status) }
    }
    public var orderedPeople: [RemoteApprovalPerson] {
        guard let viewer = viewerApproval else { return people }
        let viewerEntries = people.filter { $0.id == viewer.id }
        let otherPeople = people.filter { $0.id != viewer.id }
        return viewerEntries + otherPeople
    }
    public init(progress: RemoteApprovalProgress?, people: [RemoteApprovalPerson] = [], rules: [RemoteApprovalRule]? = nil,
                requirementsSatisfied: Bool? = nil, historyAvailable: Bool = false, viewerApprovalID: Int? = nil) {
        self.progress = progress; self.people = people; self.rules = rules
        self.requirementsSatisfied = requirementsSatisfied; self.historyAvailable = historyAvailable
        self.viewerApprovalID = viewerApprovalID
    }
}

public struct RemoteDetailNote: Codable, Equatable, Identifiable, Sendable {
    public enum Origin: String, Codable, Sendable { case ai, uncertain, human }
    public enum AuthorKind: String, Codable, Sendable { case regular, automation }
    public let id: String
    public var author: String?
    public var username: String?
    public var body: String
    public var location: String?
    public let createdAt: Date?
    public let url: URL?
    public var origin: Origin?
    /// Fixed classifications display as AI independently of text assessments.
    public var displayOrigin: Origin? { isOriginFixed ? .ai : origin }
    public var isOriginFixed: Bool { authorKind == .automation || appGenerated == true }
    public let authorID: Int?
    public var authorKind: AuthorKind?
    public let avatarURL: URL?
    /// `true` when the user set `origin` by hand rather than an assessment.
    public var originManual: Bool?
    /// The automatic assessment when a manual choice takes precedence.
    public var originBeforeOverride: Origin?
    public var automaticOrigin: Origin? { originManual == true ? originBeforeOverride : origin }
    /// App-only Markdown from MergeTether's agent. Additive: older phones ignore it.
    public var extraContext: String?
    /// When true, the Extra context belongs to a proposed solution.
    public var proposedSolution: Bool?
    /// The host matched this exact comment to a saved MergeTether authorship record.
    public var appGenerated: Bool?
    public init(id: String, author: String? = nil, username: String? = nil, body: String, location: String? = nil,
                createdAt: Date? = nil, url: URL? = nil, origin: Origin? = nil, authorID: Int? = nil,
                authorKind: AuthorKind? = nil, avatarURL: URL? = nil, originManual: Bool? = nil, extraContext: String? = nil,
                proposedSolution: Bool? = nil, appGenerated: Bool? = nil, originBeforeOverride: Origin? = nil) {
        self.originManual = originManual
        self.originBeforeOverride = originBeforeOverride
        self.id = id; self.author = author; self.username = username; self.body = body; self.location = location
        self.createdAt = createdAt; self.url = url; self.origin = origin
        self.authorID = authorID
        self.authorKind = authorKind
        self.avatarURL = avatarURL
        self.extraContext = extraContext
        self.proposedSolution = proposedSolution
        self.appGenerated = appGenerated
    }

    public mutating func applyAutomaticOrigin(_ assessment: Origin) {
        if originManual == true {
            originBeforeOverride = assessment
        } else {
            origin = assessment
        }
    }
}

public struct RemoteDetailThread: Codable, Equatable, Identifiable, Sendable {
    public enum State: String, Codable, Sendable { case open, resolved, general }
    public enum Reply: String, Codable, Sendable { case none, published, earlier, unknown, unavailable }
    public enum Feedback: String, Codable, Sendable {
        case addressed, pending, needsVerification, informational, ignored, partlyIgnored, notApplicable
    }
    public let id: String
    public let state: State
    public var location: String?
    public var notes: [RemoteDetailNote]
    public var reply: Reply
    public let draftCount: Int
    /// Links to the current board's draft bodies; older hosts omit this field.
    public var draftIDs: [Int]?
    public var feedback: Feedback?
    /// Omitted by hosts that cannot edit this thread's publication preference.
    public var publicationPreference: RemoteCardAutomation.Preference?
    public var gitLabDiscussionID: String? {
        guard id.hasPrefix("discussion/"), id.count > "discussion/".count else { return nil }
        return String(id.dropFirst("discussion/".count))
    }
    public var showsPublishedReply: Bool { draftCount == 0 && reply == .published }
    public var truncated = false
    public init(id: String, state: State, location: String? = nil, notes: [RemoteDetailNote], reply: Reply = .unavailable,
                draftCount: Int = 0, feedback: Feedback? = nil, draftIDs: [Int]? = nil) {
        self.id = id; self.state = state; self.location = location; self.notes = notes; self.reply = reply; self.draftCount = draftCount
        self.feedback = feedback
        self.draftIDs = draftIDs
    }

    public var origin: RemoteDetailNote.Origin? {
        guard !truncated else { return nil }
        var aggregate: RemoteDetailNote.Origin?
        for note in notes {
            guard let origin = note.displayOrigin else { return nil }
            if let previous = aggregate, previous != origin {
                guard previous != .human, origin != .human else { return nil }
                aggregate = .uncertain
            } else { aggregate = origin }
        }
        return aggregate
    }
}

public struct RemoteDetailBranches: Codable, Equatable, Sendable {
    public var source: String
    public var target: String
    public init(source: String, target: String) { self.source = source; self.target = target }
}

/// This MR's saved automation state and what decides it, as the Mac's automation panel shows it. Read-only.
public struct RemoteAutomationStatus: Codable, Equatable, Sendable {
    public var active: Bool
    /// Localized on the Mac, for example "Automation enabled · Decided by: Repository".
    public var summary: String
    public init(active: Bool, summary: String) { self.active = active; self.summary = summary }
}

public struct RemoteDetailActivity: Codable, Equatable, Identifiable, Sendable {
    public static let maximumEntries = 30

    public struct Note: Codable, Equatable, Identifiable, Sendable {
        public let id: Int
        public var threadID: String?

        public init(id: Int, threadID: String? = nil) {
            self.id = id; self.threadID = threadID
        }

        public func matchingThread(in threads: [RemoteDetailThread]?) -> RemoteDetailThread? {
            guard id > 0, let threadID else { return nil }
            let matches = threads?.filter { $0.id == threadID } ?? []
            guard matches.count == 1, let thread = matches.first,
                  thread.notes.count(where: { $0.id == String(id) }) == 1 else { return nil }
            return thread
        }

        public func linkURL(card: RemoteCard, account: String) -> URL? {
            let account = card.service.account(in: account)
            let cardID = card.localID.split(separator: ":", omittingEmptySubsequences: false)
            guard id > 0, cardID.count == 3, cardID[0] == "mr",
                  let projectID = Int(cardID[1]), projectID > 0, let iid = Int(cardID[2]), iid > 0,
                  let separator = account.lastIndex(of: "@"), separator != account.startIndex,
                  let expected = URLComponents(string: "https://" + account[account.index(after: separator)...]),
                  expected.path.isEmpty, expected.query == nil, expected.fragment == nil,
                  let source = card.url, source.absoluteString.utf8.count <= 2_048,
                  let url = URLComponents(url: source, resolvingAgainstBaseURL: false),
                  let host = url.host, !host.isEmpty, host.lowercased() == expected.host?.lowercased(),
                  url.user == nil, url.password == nil, url.scheme == "https" || url.scheme == "http",
                  card.service == .gitHub ? source.gitHubPullRequest?.number == iid
                      : url.path.hasSuffix("/-/merge_requests/\(iid)") else { return nil }
            let defaultPort = url.scheme == "https" ? 443 : 80
            guard (url.port ?? defaultPort) == (expected.port ?? defaultPort) else { return nil }
            return source.reviewNoteURL(id)
        }
    }

    public let id: String
    public var title: String
    public var status: String
    public var summary: String?
    public let createdAt: Date
    public var head: String?
    public var note: Note?
    public var fromMobile: Bool?
    public init(id: String, title: String, status: String, summary: String? = nil, createdAt: Date,
                head: String? = nil, note: Note? = nil, fromMobile: Bool? = nil) {
        self.id = id; self.title = title; self.status = status; self.summary = summary; self.createdAt = createdAt; self.head = head
        self.note = note
        self.fromMobile = fromMobile
    }
}

public struct RemoteFollowUpRecovery: Codable, Equatable, Sendable {
    public enum Stage: String, Codable, Sendable { case needsVerification, stopped }

    public struct Comment: Codable, Equatable, Identifiable, Sendable {
        public let id: Int
        public var author: String?
        public var body: String?
        public let url: URL?

        public init(id: Int, author: String? = nil, body: String? = nil, url: URL? = nil) {
            self.id = id; self.author = author; self.body = body; self.url = url
        }
    }

    public let stage: Stage
    public var reason: String?
    public var diagnostics: String?
    public var comments: [Comment]
    public var commentCount: Int?
    public let retryActionID: String

    public init(stage: Stage, reason: String?, diagnostics: String?, comments: [Comment],
                commentCount: Int?, retryActionID: String) {
        self.stage = stage; self.reason = reason; self.diagnostics = diagnostics; self.comments = comments
        self.commentCount = commentCount; self.retryActionID = retryActionID
    }

    public func orderedActions(in actions: [RemoteAction]) -> [RemoteAction] {
        let verify = actions.first(where: \.isAuthorFeedbackVerification)
        let retryKind: RemoteActionKind = retryActionID.hasPrefix("job:") ? .retryJob : .prepare
        let retry = actions.first { $0.kind == retryKind && $0.id == retryActionID }
        return (stage == .needsVerification ? [verify, retry] : [retry, verify]).compactMap { $0 }
    }
}

public struct RemoteMRDetails: Codable, Equatable, Sendable {
    public let checkedAt: Date
    public var metadata: [RemoteDetailField]
    public var description: String?
    public var approvals: RemoteApprovalDetails?
    public var threads: [RemoteDetailThread]?
    public var reasons: [String]
    public var policy: [String]
    /// The saved rules within `policy`; newer phones list them with reference data, apart from holds.
    public var rules: [String]?
    public var feedback: [RemoteDetailField]
    public var activity: [RemoteDetailActivity]
    public var activityPartial: Bool?
    public var usage: [RemoteDetailField]?
    public var truncated: Bool
    public var discussionFingerprint: String?
    public var activeDiscussionFingerprint: String?
    public var branches: RemoteDetailBranches?
    /// A comment-origin change waiting before it lets automation publish drafts.
    public var originResume: RemoteOriginResume?
    /// App-only Markdown from MergeTether's agent for pending board drafts, keyed by draft ID. Additive.
    public var draftContexts: [String: String]?
    /// Drafts whose Extra context describes a proposed solution.
    public var proposedSolutionDraftIDs: [Int]?
    /// Additive; older hosts send none and older phones ignore it.
    public var automation: RemoteAutomationStatus?
    public var issues: [RemoteMRIssue]?
    public var followUpRecovery: RemoteFollowUpRecovery?

    public var avatarThumbnailURLs: [URL] {
        let fields = metadata + feedback + (usage ?? [])
        let people = fields.compactMap(\.person) + fields.flatMap { $0.peopleMessage?.people ?? [] }
        let reviewers = (approvals?.people ?? []).compactMap(\.avatarURL)
        let commenters = (threads ?? []).flatMap(\.notes).compactMap(\.avatarURL)
        return RemoteAvatarThumbnail.eligibleURLs(people.compactMap(\.avatarURL) + reviewers + commenters)
    }

    public init(checkedAt: Date, metadata: [RemoteDetailField] = [], description: String? = nil,
                approvals: RemoteApprovalDetails? = nil, threads: [RemoteDetailThread]? = nil,
                reasons: [String] = [], policy: [String] = [], feedback: [RemoteDetailField] = [],
                activity: [RemoteDetailActivity] = [], usage: [RemoteDetailField]? = nil, truncated: Bool = false,
                activityPartial: Bool? = nil,
                branches: RemoteDetailBranches? = nil) {
        self.checkedAt = checkedAt; self.metadata = metadata; self.description = description; self.approvals = approvals
        self.threads = threads; self.reasons = reasons; self.policy = policy; self.feedback = feedback
        self.activity = activity; self.usage = usage; self.truncated = truncated
        self.activityPartial = activityPartial
        self.branches = branches
    }
}

public struct RemoteDetailResponse: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable { case current, changed, unavailable }
    public let request: RemoteDetailRequest
    public var status: Status
    public var details: RemoteMRDetails?
    /// A display-only response while the same request's GitLab read continues.
    public let isPreview: Bool?
    var isDisplayOnly: Bool { isPreview == true || request.cachedOnly == true }
    public init(request: RemoteDetailRequest, status: Status, details: RemoteMRDetails? = nil, isPreview: Bool? = nil) {
        self.request = request; self.status = status; self.details = details; self.isPreview = isPreview
    }

    /// The encrypted message budget includes its envelope and JSON escaping, not just body characters.
    public func bounded() -> Self {
        var result = self
        if var details = result.details {
            var clipped = details.truncated
            func text(_ value: String, _ maximum: Int) -> String {
                guard value.count > maximum else { return value }
                clipped = true
                return String(value.prefix(maximum))
            }
            func list<T>(_ value: [T], _ maximum: Int) -> [T] {
                if value.count > maximum { clipped = true }
                return Array(value.prefix(maximum))
            }
            details.description = details.description.map { text($0, 16_000) }
            details.issues = details.issues.map { list($0, 100) }
            if let branches = details.branches {
                details.branches = .init(source: text(branches.source, 4_000), target: text(branches.target, 4_000))
            }
            details.metadata = list(details.metadata, 30).map { .init(label: text($0.label, 256), value: text($0.value, 4_000), url: $0.url,
                                                                     person: $0.person?.clipped(text)) }
            details.feedback = list(details.feedback, 40).map { field in
                let message = field.peopleMessage.map {
                    RemotePeopleMessage(prefix: text($0.prefix, 512), people: list($0.people, 2).map { $0.clipped(text) },
                                        remainingCount: $0.remainingCount)
                }
                return .init(label: text(field.label, 256), value: text(field.value, 4_000), url: field.url,
                             person: field.person?.clipped(text), peopleMessage: message,
                             supportingText: field.supportingText.map { text($0, 4_000) })
            }
            if var recovery = details.followUpRecovery {
                recovery.reason = recovery.reason.map { text($0, 2_000) }
                recovery.diagnostics = recovery.diagnostics.map { text($0, 4_000) }
                if recovery.comments.count > 30 { recovery.commentCount = nil }
                recovery.comments = list(recovery.comments, 30).map { original in
                    var comment = original
                    comment.author = comment.author.map { text($0, 512) }
                    comment.body = comment.body.map { text($0, 4_000) }
                    return comment
                }
                details.followUpRecovery = recovery
            }
            details.policy = list(details.policy, 20).map { text($0, 2_000) }
            details.rules = details.rules.map { list($0, 20).map { text($0, 2_000) } }
            details.automation = details.automation.map { .init(active: $0.active, summary: text($0.summary, 512)) }
            details.reasons = list(details.reasons, 20).map { text($0, 2_000) }
            details.usage = details.usage.map { fields in
                list(fields, 10).map { .init(label: text($0.label, 256), value: text($0.value, 4_000), url: $0.url,
                                             person: $0.person?.clipped(text)) }
            }
            if var approvals = details.approvals {
                if approvals.people.count > 100 || (approvals.rules?.count ?? 0) > 100 { approvals.truncated = true }
                approvals.people = list(approvals.people, 100).map { original in
                    if original.name.count > 512 || original.username.count > 256 { approvals.truncated = true }
                    var person = original; person.name = text(person.name, 512); person.username = text(person.username, 256)
                    return person
                }
                approvals.rules = approvals.rules.map { rules in
                    list(rules, 100).map { original in
                        var rule = original; rule.name = text(rule.name, 512)
                        if original.name.count > 512 || rule.approvedBy.count > 100 || rule.approvedBy.contains(where: { $0.count > 256 }) {
                            approvals.truncated = true
                        }
                        rule.approvedBy = list(rule.approvedBy, 100).map { text($0, 256) }
                        return rule
                    }
                }
                details.approvals = approvals
            }
            details.threads = details.threads.map { threads in
                list(threads, 100).map { original in
                    var thread = original
                    thread.draftIDs = thread.draftIDs.map { list($0, 100) }
                    if original.notes.count > 30 { thread.truncated = true }
                    thread.notes = list(original.notes, 30).map { original in
                        var note = original
                        if note.body.count > 4_000 { thread.truncated = true }
                        note.body = text(note.body, 4_000)
                        note.extraContext = note.extraContext.map { text($0, 4_000) }
                        if note.extraContext == nil { note.proposedSolution = nil }
                        return note
                    }
                    return thread
                }
            }
            details.draftContexts = details.draftContexts.map { contexts in
                if contexts.count > 100 { clipped = true }
                return Dictionary(uniqueKeysWithValues: contexts.sorted { $0.key < $1.key }.prefix(100)
                    .filter { $0.key.utf8.count <= 32 }.map { ($0.key, text($0.value, 4_000)) })
            }
            details.proposedSolutionDraftIDs = details.proposedSolutionDraftIDs.flatMap { ids in
                let retained = list(ids, 100).filter { details.draftContexts?[String($0)] != nil }
                return retained.isEmpty ? nil : retained
            }
            details.activity = details.activity.prefix(RemoteDetailActivity.maximumEntries).map { original in
                var activity = original
                activity.title = String(activity.title.prefix(512))
                activity.status = String(activity.status.prefix(512))
                activity.summary = activity.summary.map { String($0.prefix(4_000)) }
                if let threadID = activity.note?.threadID, threadID.utf8.count > 256 {
                    activity.note?.threadID = nil
                }
                return activity
            }
            details.truncated = clipped
            result.details = details
        }
        func size() -> Int { (try? JSONEncoder().encode(RemoteMessage(type: .details, detailResponse: result)).count) ?? Int.max }
        guard size() > RemoteCipher.maximumPayloadBytes else { return result }
        while size() > RemoteCipher.maximumPayloadBytes, var details = result.details {
            if details.activity.contains(where: { $0.note != nil && $0.summary != nil }) {
                for index in details.activity.indices where details.activity[index].note != nil {
                    details.activity[index].summary = nil
                }
                result.details = details
                continue
            }
            details.truncated = true
            // Optional explanations go first: they are shown on demand and the comments stay readable without them.
            if details.draftContexts?.isEmpty == false {
                details.draftContexts = nil
                details.proposedSolutionDraftIDs = nil
            }
            else if details.issues?.isEmpty == false { details.issues = nil }
            else if details.threads?.contains(where: { $0.notes.contains { $0.extraContext != nil } }) == true {
                details.threads = details.threads?.map { thread in
                    var thread = thread
                    for index in thread.notes.indices {
                        thread.notes[index].extraContext = nil
                        thread.notes[index].proposedSolution = nil
                    }
                    return thread
                }
            }
            else if let recovery = details.followUpRecovery, recovery.comments.contains(where: { $0.body != nil }) {
                details.followUpRecovery?.comments = recovery.comments.map { .init(id: $0.id, author: $0.author, url: $0.url) }
            }
            else if var threads = details.threads, !threads.isEmpty {
                if threads.count > 1 { threads = Array(threads.prefix(threads.count / 2)) }
                else if threads[0].notes.count > 1 {
                    threads[0].notes = Array(threads[0].notes.prefix(threads[0].notes.count / 2)); threads[0].truncated = true
                } else if (threads[0].notes.first?.body.count ?? 0) > 1 {
                    threads[0].notes[0].body = String(threads[0].notes[0].body.prefix(threads[0].notes[0].body.count / 2))
                    threads[0].truncated = true
                } else { threads = [] }
                details.threads = threads
            }
            else if !details.activity.isEmpty { details.activity = Array(details.activity.prefix(details.activity.count / 2)) }
            else if !(details.approvals?.rules?.isEmpty ?? true) {
                if let rules = details.approvals?.rules { details.approvals?.rules = Array(rules.prefix(rules.count / 2)) }
                details.approvals?.truncated = true
            }
            else if !(details.approvals?.people.isEmpty ?? true) {
                if let people = details.approvals?.people { details.approvals?.people = Array(people.prefix(people.count / 2)) }
                details.approvals?.truncated = true
            }
            else if let text = details.description, !text.isEmpty { details.description = String(text.prefix(text.count / 2)) }
            else if !details.feedback.isEmpty { details.feedback = Array(details.feedback.prefix(details.feedback.count / 2)) }
            else if !details.policy.isEmpty {
                details.policy = Array(details.policy.prefix(details.policy.count / 2))
                details.rules = details.rules?.filter(details.policy.contains)
            }
            else if !details.reasons.isEmpty { details.reasons = Array(details.reasons.prefix(details.reasons.count / 2)) }
            else if let usage = details.usage, !usage.isEmpty { details.usage = Array(usage.prefix(usage.count / 2)) }
            else if !details.metadata.isEmpty { details.metadata = Array(details.metadata.prefix(details.metadata.count / 2)) }
            else if let recovery = details.followUpRecovery {
                if !recovery.comments.isEmpty {
                    details.followUpRecovery?.comments = Array(recovery.comments.prefix(recovery.comments.count / 2))
                    details.followUpRecovery?.commentCount = nil
                } else if recovery.diagnostics != nil {
                    details.followUpRecovery?.diagnostics = nil
                } else { details.followUpRecovery = nil }
            }
            else { result.status = .unavailable; result.details = nil; break }
            result.details = details
        }
        return result
    }
}

@MainActor @Observable public final class RemoteDetailState {
    private struct CachedDisplay {
        let response: RemoteDetailResponse
        let threadsRequest: RemoteDetailRequest?
        var confirmedCommentChoice = false
    }
    private var commentChoice: (command: RemoteCommand, choice: RemoteCommentOriginRequest)?
    public private(set) var pending: RemoteDetailRequest?
    public private(set) var openRequest: RemoteDetailRequest?
    public private(set) var response: RemoteDetailResponse?
    public private(set) var failure: RemoteDetailResponse.Status?
    private var displayCache: [String: CachedDisplay] = [:]
    private var deadline = Date.distantPast
    private var originRevisions: [String: UInt64] = [:]
    private var authorKindRevisions: [String: UInt64] = [:]
    public init() {}
    public func begin(card: RemoteCard, board: RemoteBoard, now: Date = Date(), force: Bool = false,
                      presentationIndependent: Bool = true, cachedOnly: Bool? = nil,
                      reviewSeenToken: String? = nil) -> RemoteDetailRequest? {
        guard card.id.hasPrefix("mr:"), board.card(id: card.id, matching: { $0 == card }) != nil,
              force || pending == nil || !isLoading(now: now),
              let request = try? RemoteDetailRequest(card: card, board: board, presentationIndependent: presentationIndependent,
                                                     cachedOnly: cachedOnly, reviewSeenToken: reviewSeenToken) else { return nil }
        pending = request; openRequest = request; deadline = now.addingTimeInterval(45); failure = nil
        originRevisions = [:]
        authorKindRevisions = [:]
        return request
    }
    public func receive(_ value: RemoteDetailResponse, board: RemoteBoard) {
        guard value.request == pending, value.request.matches(board) else { return }
        if value.isPreview == true {
            if value.status == .current, value.details != nil { cacheForDisplay(value) }
            return
        }
        pending = nil
        if value.status == .current, value.details != nil {
            if !value.isDisplayOnly { response = value }
            failure = nil
            cacheForDisplay(value)
        }
        else {
            openRequest = nil
            failure = value.status
            if value.status == .changed {
                response = nil
                invalidateActivityNavigation(cardID: value.request.cardID)
            }
        }
    }
    public func update(board: RemoteBoard) {
        if displayCache.values.contains(where: {
            $0.response.request.hostSession != board.hostSession || $0.response.request.account != board.account
        }) {
            displayCache.removeAll()
        }
        if let openRequest, !openRequest.matches(board) { self.openRequest = nil }
        if let response, !response.request.matches(board) { self.response = nil }
        if let pending, !pending.matches(board) { self.pending = nil; failure = .changed }
        guard !displayCache.isEmpty else { return }
        for lane in board.lanes {
            for card in lane.cards {
                if let cached = displayCache[card.id], !cached.response.request.matches(board) {
                    invalidateActivityNavigation(cardID: card.id)
                }
            }
        }
    }
    public func disconnect() {
        pending = nil; openRequest = nil; originRevisions = [:]; authorKindRevisions = [:]
        commentChoice = nil
    }
    public func prepareToReload() { disconnect(); failure = nil }
    public func reset() { prepareToReload(); response = nil; displayCache.removeAll() }

    @discardableResult public func receiveOrigins(_ update: RemoteDetailOrigins, board: RemoteBoard) -> Bool {
        let authors = update.authorKinds ?? []
        guard pending == nil, update.request == openRequest, update.request.matches(board),
              var response, response.request == update.request, response.status == .current,
              var details = response.details, let threads = details.threads,
              !update.changes.isEmpty || !authors.isEmpty, update.changes.count + authors.count <= 100,
              update.changes.allSatisfy({ $0.revision > 0 }),
              authors.allSatisfy({ $0.revision > 0 }),
              Set(update.changes.map(\.identity)).count == update.changes.count,
              Set(authors.map(\.identity)).count == authors.count else { return false }
        var edits: [(thread: Int, note: Int, change: RemoteDetailOriginChange)] = []
        var authorEdits: [(thread: Int, note: Int, change: RemoteDetailAuthorKindChange)] = []
        for change in update.changes {
            let matchingThreads = threads.indices.filter { threads[$0].id == change.threadID }
            guard matchingThreads.count == 1, let thread = matchingThreads.first else { return false }
            let matchingNotes = threads[thread].notes.indices.filter { threads[thread].notes[$0].id == change.noteID }
            guard matchingNotes.count == 1, let note = matchingNotes.first,
                  threads[thread].notes[note].originIdentity(in: change.threadID) == change.identity else { return false }
            if threads[thread].notes[note].appGenerated != true,
               change.revision > originRevisions[change.identity, default: 0] { edits.append((thread, note, change)) }
        }
        for change in authors {
            let matchingThreads = threads.indices.filter { threads[$0].id == change.threadID }
            guard matchingThreads.count == 1, let thread = matchingThreads.first else { return false }
            let matchingNotes = threads[thread].notes.indices.filter { threads[thread].notes[$0].id == change.noteID }
            guard matchingNotes.count == 1, let note = matchingNotes.first,
                  threads[thread].notes[note].originIdentity(in: change.threadID) == change.identity else { return false }
            if change.revision > authorKindRevisions[change.identity, default: 0] { authorEdits.append((thread, note, change)) }
        }
        guard !edits.isEmpty || !authorEdits.isEmpty else { return false }
        for edit in edits {
            details.threads?[edit.thread].notes[edit.note].applyAutomaticOrigin(edit.change.origin)
            originRevisions[edit.change.identity] = edit.change.revision
        }
        for edit in authorEdits {
            details.threads?[edit.thread].notes[edit.note].authorKind = edit.change.authorKind
            authorKindRevisions[edit.change.identity] = edit.change.revision
        }
        response.details = details
        self.response = response
        cacheForDisplay(response)
        return true
    }
    public func isLoading(now: Date = Date()) -> Bool { pending != nil && now < deadline }
    public func hasTimedOut(now: Date = Date()) -> Bool { pending != nil && now >= deadline }
    public func nextTimeChange(after now: Date) -> Date? { isLoading(now: now) ? deadline : nil }
    public func details(for card: RemoteCard, board: RemoteBoard) -> RemoteMRDetails? {
        guard let response, card.id == response.request.cardID, response.request.matches(board),
              board.card(id: card.id, matching: { $0 == card }) != nil else { return nil }
        return response.details
    }

    public func displayedDetails(for card: RemoteCard, board: RemoteBoard,
                                 previewing choices: [RemoteCommentOriginRequest] = []) -> RemoteMRDetails? {
        guard let cached = displayCache[card.id], cached.response.request.hostSession == board.hostSession,
              cached.response.request.account == board.account, var details = cached.response.details else { return nil }
        if !cached.response.request.matches(board) {
            details.draftContexts = nil
            details.proposedSolutionDraftIDs = nil
            details.originResume = nil
            details.followUpRecovery = nil
            for index in details.activity.indices { details.activity[index].note = nil }
        } else if cached.threadsRequest != cached.response.request, cached.threadsRequest?.matches(board) != true {
            for index in details.activity.indices { details.activity[index].note?.threadID = nil }
        }
        if let commentChoice, commentChoice.command.cardID == card.id,
           commentChoice.command.hostSession == board.hostSession, commentChoice.command.account == board.account {
            _ = apply(commentChoice.choice, to: &details)
        }
        for choice in choices { _ = apply(choice, to: &details) }
        if card.agentCommentsDisabled == true {
            for index in details.threads?.indices ?? 0..<0 {
                details.threads?[index].publicationPreference = nil
            }
        }
        return details
    }

    public func previewCommentChoice(_ command: RemoteCommand) {
        guard command.actionID == RemoteAction.commentOriginID, let choice = RemoteCommentOriginRequest(argument: command.argument),
              choice.operation == .set || choice.operation == .setThreadPublication else { return }
        commentChoice = (command, choice)
    }

    public func finishCommentChoice(_ result: RemoteCommandResult) {
        guard let commentChoice, commentChoice.command.id == result.id else { return }
        self.commentChoice = nil
        let command = commentChoice.command
        guard result.status == .completed, let cached = displayCache[command.cardID],
              cached.response.request.hostSession == command.hostSession, cached.response.request.account == command.account,
              var details = cached.response.details, apply(commentChoice.choice, to: &details) else { return }
        var response = cached.response
        response.details = details
        displayCache[command.cardID] = .init(response: response, threadsRequest: cached.threadsRequest, confirmedCommentChoice: true)
    }

    private func apply(_ choice: RemoteCommentOriginRequest, to details: inout RemoteMRDetails) -> Bool {
        guard var threads = details.threads else { return false }
        switch choice.operation {
        case .set:
            var updated = false
            for selected in choice.notes {
                guard let thread = threads.firstIndex(where: { $0.id == selected.threadID }),
                      let index = threads[thread].notes.firstIndex(where: { $0.id == selected.noteID }),
                      !threads[thread].notes[index].isOriginFixed,
                      threads[thread].notes[index].originIdentity(in: selected.threadID) == selected.identity else { continue }
                var note = threads[thread].notes[index]
                let automatic = note.automaticOrigin
                note.origin = choice.origin ?? automatic
                note.originManual = choice.origin == nil ? nil : true
                note.originBeforeOverride = choice.origin == nil ? nil : automatic
                threads[thread].notes[index] = note
                updated = true
            }
            guard updated else { return false }
        case .setThreadPublication:
            guard let change = choice.threadPublication,
                  let thread = threads.firstIndex(where: { $0.gitLabDiscussionID == change.discussionID }),
                  threads[thread].publicationPreference == change.expected else { return false }
            threads[thread].publicationPreference = change.preference
        case .undo, .continueNow:
            return false
        }
        details.threads = threads
        return true
    }

    private func invalidateActivityNavigation(cardID: String) {
        guard let cached = displayCache[cardID], var details = cached.response.details,
              cached.threadsRequest != nil || details.activity.contains(where: { $0.note != nil }) else { return }
        for index in details.activity.indices { details.activity[index].note = nil }
        var response = cached.response
        response.details = details
        displayCache[cardID] = .init(response: response, threadsRequest: nil, confirmedCommentChoice: cached.confirmedCommentChoice)
    }

    private func cacheForDisplay(_ value: RemoteDetailResponse) {
        guard var details = value.details else { return }
        let id = value.request.cardID
        var threadsRequest = details.threads == nil ? nil : value.request
        var confirmedCommentChoice = false
        if let snapshot = displayCache[id], let previous = snapshot.response.details,
           snapshot.response.request.hostSession == value.request.hostSession,
           snapshot.response.request.account == value.request.account {
            let cached = snapshot.response
            let sameContent = (value.request.contentDigest ?? value.request.cardDigest)
                == (cached.request.contentDigest ?? cached.request.cardDigest)
            // Keep richer sections through a partial host preview or an optional GitLab read failure.
            if value.isDisplayOnly, !cached.isDisplayOnly, sameContent, details.checkedAt <= previous.checkedAt {
                return
            }
            if details.threads == nil || (snapshot.confirmedCommentChoice && value.isDisplayOnly) {
                confirmedCommentChoice = snapshot.confirmedCommentChoice
                details.threads = previous.threads
                threadsRequest = snapshot.threadsRequest
                details.discussionFingerprint = previous.discussionFingerprint
                details.activeDiscussionFingerprint = previous.activeDiscussionFingerprint
                if sameContent, details.draftContexts == nil {
                    details.draftContexts = previous.draftContexts
                    details.proposedSolutionDraftIDs = previous.proposedSolutionDraftIDs
                }
            }
            details.usage = details.usage ?? previous.usage
            if var approvals = details.approvals {
                approvals.progress = approvals.progress ?? previous.approvals?.progress
                approvals.rules = approvals.rules ?? previous.approvals?.rules
                details.approvals = approvals
            } else { details.approvals = previous.approvals }
        }
        var cached = value
        cached.details = details
        displayCache[id] = .init(response: cached, threadsRequest: threadsRequest, confirmedCommentChoice: confirmedCommentChoice)
        guard displayCache.count > 16 else { return }
        let olderIDs = displayCache.keys.filter { $0 != id }
        let oldest = olderIDs.min { lhs, rhs in
            let lhsCheckedAt = displayCache[lhs]?.response.details?.checkedAt ?? Date.distantPast
            let rhsCheckedAt = displayCache[rhs]?.response.details?.checkedAt ?? Date.distantPast
            return lhsCheckedAt < rhsCheckedAt
        }
        if let oldest {
            displayCache.removeValue(forKey: oldest)
        }
    }
}
