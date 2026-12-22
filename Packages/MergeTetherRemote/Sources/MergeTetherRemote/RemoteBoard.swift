import Foundation
import CryptoKit

public enum RemoteLaneID: String, Codable, CaseIterable, Sendable { case ready, attention, todos, drafts, own, reviewed, other }
public enum RemoteActionKind: String, Codable, Sendable { case publish, approve, markDone, prepare, handoff, reReview, verify, retryJob, deleteDraft, finishCommentReview, merge, enqueueMerge, resolveThreads, checkThreads
    // MR controls; sent only to phones that announce `mrControlsCapability`.
    case publishDraft, runReview, stopJob, ignoreSuggestion, restoreSuggestion
    public static let mrControls: Set<RemoteActionKind> = [.publishDraft, .runReview, .stopJob, .ignoreSuggestion, .restoreSuggestion]
    // Sent only to phones that announce `commentOriginCapability`; its command carries a `RemoteCommentOriginRequest`.
    case setCommentOrigin
    // These actions appear only inside the optional per-draft decision data.
    case confirmAIReply, markReplyHuman
    case markReady
    case personalApprove, removeApproval
    case ignoreReviewFinding
    case editReviewers
    case editCard, editAgentContext, editBusinessDecision
    case claimAssignment
    public var isPersonalApproval: Bool { self == .personalApprove || self == .removeApproval }
    public var requiresApprovalConfirmation: Bool { self == .approve || isPersonalApproval }
    // Sent only to clients that advertise draftRegenerationCapability.
    case startDraftRegeneration, applyDraftRegeneration, discardDraftRegeneration
}

/// The Mac keeps the worker instructions and resolves this choice against the current job.
public struct RemoteJobRecovery: Codable, Equatable, Sendable {
    public struct Destination: Codable, Equatable, Sendable, Identifiable {
        public let id: String
        public let title: String
        public init(id: String, title: String) { self.id = id; self.title = title }
        public var argument: String { "discuss:" + id }
    }

    public enum Choice: Equatable, Sendable { case suggested, normal, discuss(String) }
    public static let suggested = "suggested"
    public static let normal = "normal"
    public let acceptTitle: String
    public let normalTitle: String
    public let destinations: [Destination]

    public init(acceptTitle: String, normalTitle: String, destinations: [Destination]) {
        self.acceptTitle = acceptTitle
        self.normalTitle = normalTitle
        self.destinations = destinations
    }

    public func choice(for argument: String?) -> Choice? {
        switch argument {
        case Self.suggested: .suggested
        case Self.normal: .normal
        default: destinations.first { $0.argument == argument }.map { .discuss($0.id) }
        }
    }
}

public struct RemoteAction: Codable, Equatable, Identifiable, Sendable {
    public static let commentOriginID = "commentOrigin"
    public static let reviewSeenID = "reviewSeen"
    public static let restoreHiddenReviewID = "restoreHiddenReview"
    public static let finishedSeenID = "acknowledgeFinished"
    public var id: String
    public var kind: RemoteActionKind
    public var token: String
    public var confirmationText: String?
    /// Button text when one card offers several actions of the same kind, such as one per suggestion.
    public var label: String?
    /// Stable action variant for UI preferences when the action ID includes a particular run or MR.
    public var confirmationID: String?
    /// A retry can use the original job's provider after the selected provider changes.
    public var codingProvider: String?
    /// Older phones cannot distinguish a mandatory prompt from a remembered one.
    public var requiresExplicitConfirmation: Bool?
    public var jobRecovery: RemoteJobRecovery?
    public init(id: String, kind: RemoteActionKind, token: String, confirmationText: String? = nil,
                label: String? = nil, confirmationID: String? = nil, codingProvider: String? = nil,
                requiresExplicitConfirmation: Bool? = nil) {
        self.id = id; self.kind = kind; self.token = token; self.confirmationText = confirmationText; self.label = label
        self.confirmationID = confirmationID
        self.codingProvider = codingProvider
        self.requiresExplicitConfirmation = requiresExplicitConfirmation
    }

    public var suppressibleConfirmationID: String? {
        guard requiresExplicitConfirmation != true, jobRecovery == nil else { return nil }
        return switch kind {
        case .prepare, .retryJob, .verify:
            confirmationID ?? "\(kind.rawValue).\(id)"
        case .runReview:
            confirmationID ?? confirmationText.map { "\(kind.rawValue).\($0)" }
        case .finishCommentReview:
            // Before variant IDs, only the manual-reply checkpoint supplied its own label.
            confirmationID ?? (label == nil ? kind.rawValue : "\(kind.rawValue).manual-replies")
        case .publish, .markReady, .handoff, .reReview, .merge, .enqueueMerge,
             .checkThreads, .resolveThreads:
            kind.rawValue
        default:
            nil
        }
    }

    public var isAuthorFeedbackVerification: Bool { kind == .verify && id == "verifyAuthorFeedback" }
}

public struct RemoteAIReplyDecision: Codable, Equatable, Identifiable, Sendable {
    public let id: Int
    public let authorLabel: String
    public let excerpt: String?
    public let reply: RemoteAction
    public let human: RemoteAction

    public init(id: Int, authorLabel: String, excerpt: String? = nil, reply: RemoteAction, human: RemoteAction) {
        self.id = id; self.authorLabel = authorLabel; self.excerpt = excerpt; self.reply = reply; self.human = human
    }
}

public struct RemoteDraft: Codable, Equatable, Identifiable, Sendable {
    public var id: Int
    public var body: String
    public var context: String?
    public var publicationWarnings: [String]?
    /// Other participants of the thread a reply draft answers; older Macs omit it.
    public var replyRecipients: [RemotePerson]?
    public var aiReplyDecisions: [RemoteAIReplyDecision]?
    public init(id: Int, body: String, context: String? = nil, publicationWarnings: [String]? = nil,
                replyRecipients: [RemotePerson]? = nil, aiReplyDecisions: [RemoteAIReplyDecision]? = nil) {
        self.id = id; self.body = body; self.context = context; self.publicationWarnings = publicationWarnings
        self.replyRecipients = replyRecipients
        self.aiReplyDecisions = aiReplyDecisions
    }
}

/// A destination, optionally bound to one of the card's host-authorized actions.
public struct RemoteCardCTA: Codable, Equatable, Sendable {
    public var duplicatesCardTap: Bool { destination == .overview && actionID == nil && showsOnCard != true }
    public enum Destination: String, Codable, Sendable {
        case overview, drafts, feedback, assistantRuns, setup, actions, discussions
        public init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer().decode(String.self)
            self = Self(rawValue: value) ?? .overview
        }
    }
    public var title: String
    public var destination: Destination
    public var actionID: String?
    public var showsOnCard: Bool?
    public init(title: String, destination: Destination, actionID: String? = nil, showsOnCard: Bool? = nil) {
        self.title = title; self.destination = destination; self.actionID = actionID
        self.showsOnCard = showsOnCard
    }
}

public struct RemoteCardChip: Codable, Equatable, Sendable {
    public var title: String
    public var symbol: String
    public var timelineElement: RemoteCardStepStyle.Element?
    public var timelineFailure: RemoteCardStepStyle.PreviousFailure?
    public init(title: String, symbol: String, timelineElement: RemoteCardStepStyle.Element? = nil,
                timelineFailure: RemoteCardStepStyle.PreviousFailure? = nil) {
        self.title = title
        self.symbol = symbol
        self.timelineElement = timelineElement
        self.timelineFailure = timelineFailure
    }
}

public struct RemoteCardStatusContext: Codable, Equatable, Sendable {
    public enum Finished: String, Codable, Sendable { case merged, closed }
    public struct MergeStage: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable { case merging, inTrain, queued }
        public let kind: Kind
        public let title: String
        public let startedAt: Date?

        public init(kind: Kind, title: String, startedAt: Date? = nil) {
            self.kind = kind; self.title = title; self.startedAt = startedAt
        }
    }

    public var finished: Finished?
    public var mergeStage: MergeStage?
    public var activityStartedAt: Date?
    public var activityDetail: String?
    public var refreshFailureHelp: String?
    public var notices: [RemoteCardChip]?
    public var checkGitLab: Bool?
    public var trainConflictNoteURL: URL?

    public init() {}

    public var isEmpty: Bool { self == Self() }
}

/// The named people in a status line, plus the count of people omitted from the line.
public struct RemotePeopleMessage: Codable, Equatable, Sendable {
    public let prefix: String
    public let people: [RemotePerson]
    public let remainingCount: Int

    public init(prefix: String, people: [RemotePerson], remainingCount: Int) {
        self.prefix = prefix
        self.people = people
        self.remainingCount = remainingCount
    }
}

/// Read-only, localized context for one timeline step. The only navigation is to a quoted note on this MR.
public struct RemoteCardStepDetail: Codable, Equatable, Sendable {
    public struct Fact: Codable, Equatable, Sendable {
        public let label: String
        public let value: String

        public init(label: String, value: String) {
            self.label = label
            self.value = value
        }
    }

    public struct Comment: Codable, Equatable, Sendable {
        public let noteID: Int
        public let author: String?
        public let label: String
        public let excerpt: String

        public init(noteID: Int, author: String?, label: String, excerpt: String) {
            self.noteID = noteID
            self.author = author
            self.label = label
            self.excerpt = excerpt
        }
    }

    public let title: String
    public let explanation: String?
    public let facts: [Fact]
    public let comments: [Comment]
    public let showsDiscussions: Bool?

    public init(title: String, explanation: String? = nil, facts: [Fact] = [], comments: [Comment] = [],
                showsDiscussions: Bool = false) {
        self.title = title
        self.explanation = explanation
        self.facts = facts
        self.comments = comments
        self.showsDiscussions = showsDiscussions ? true : nil
    }
}

/// Optional board presentation. Details and older clients retain the full status and action text.
public struct RemoteCardStepStyle: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable { case active, queued, action, waiting, paused, failed }
    public enum PreviousFailure: String, Codable, Sendable { case pipeline, conflict, run }
    public enum Element: String, Codable, Sendable {
        case status, attention, requirements, mergeStage, pipeline, launchReason
    }

    public let phase: Phase
    public let badge: String
    public let replaces: [Element]
    // Keep these additive so a paired device can still read older snapshots in either direction.
    public let previousFailure: PreviousFailure?
    public let needsVerification: Bool?
    public let showsNextStep: Bool?
    /// Only omit the badge text when the host sent a self-contained current step.
    public let titleIncludesStatus: Bool?
    /// Board-only context that isn't already in a step. Details retain the full explanation.
    public let detail: String?
    /// Mirrors the visible steps, including nil for a step without additional information.
    public var stepDetails: [RemoteCardStepDetail?]?

    public init(phase: Phase, badge: String, replaces: [Element], previousFailure: PreviousFailure? = nil,
                needsVerification: Bool = false, showsNextStep: Bool = false, titleIncludesStatus: Bool = false,
                detail: String? = nil) {
        self.phase = phase
        self.badge = badge
        self.replaces = replaces
        self.previousFailure = previousFailure
        self.needsVerification = needsVerification ? true : nil
        self.showsNextStep = showsNextStep ? true : nil
        self.titleIncludesStatus = titleIncludesStatus ? true : nil
        self.detail = detail
    }

    public func covers(_ element: Element?, failure: PreviousFailure? = nil) -> Bool {
        if let failure, failure == previousFailure { return true }
        return element.map(replaces.contains) == true
    }

    public func info(at index: Int, count: Int) -> RemoteCardStepDetail? {
        guard let stepDetails, stepDetails.count == count, stepDetails.indices.contains(index) else { return nil }
        return stepDetails[index]
    }
}

/// Compact board copy. The full status and next step remain available in Details.
public struct RemoteReviewSummary: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case blocker, action, context }
    public let kind: Kind
    public let title: String
    public let detail: String?
    /// A note can also be linked from a thread count. Only quoted comments use Markdown.
    public var detailIsQuote: Bool?
    public let context: String?
    /// Only a single, identified thread can be opened directly on the card's own MR.
    public let noteID: Int?
    public let showsChangesLink: Bool?

    public init(kind: Kind, title: String, detail: String? = nil, detailIsQuote: Bool = false,
                context: String? = nil, noteID: Int? = nil, showsChangesLink: Bool = false) {
        self.kind = kind
        self.title = title
        self.detail = detail
        self.detailIsQuote = detailIsQuote ? true : nil
        self.context = context
        self.noteID = noteID
        self.showsChangesLink = showsChangesLink ? true : nil
    }
}

public struct RemoteCardText: Codable, Equatable, Sendable {
    public var author: String?
    /// Optional so older paired installations keep decoding snapshots.
    public var authorUsername: String?
    public var authorAvatarURL: URL?
    public var assignees: [RemotePerson]?
    public var repository: String
    public var draftBadge: String?
    public var isDraft: Bool?
    public var status: String?
    public var statusPeopleMessage: RemotePeopleMessage?
    /// Additive marker for active AI work; absent for deterministic reads and older hosts.
    public var statusSymbol: String?
    public var nextStep: String?
    /// The next-step text explains the status and belongs directly below it.
    public var nextStepExplainsStatus: Bool?
    /// Keep the completed review summary available in Details on the companion.
    public var reviewCompletionInDetailsOnly: Bool?
    /// The signed-in reviewer has an active approval for the current review context.
    public var reviewApprovedByViewer: Bool?
    /// Read-only context above the current action or running review.
    public var approvalNotice: RemoteReviewSummary?
    public var reviewSummary: RemoteReviewSummary?
    public var working: Bool
    public var chips: [RemoteCardChip]
    public var secondaryCTA: RemoteCardCTA?
    public var additionalCTAs: [RemoteCardCTA]?
    public var statusContext: RemoteCardStatusContext?
    /// Merge requirements, one per line; `status` keeps the joined sentence for older phones.
    public var requirements: [String]?
    public var requirementPeopleMessage: RemotePeopleMessage?
    /// When present, the first requirement is a thread resolution wait for these people.
    public var threadResolutionPeople: [RemotePerson]?
    /// The automation order behind `nextStep`, with the current step's index.
    public var steps: [String]?
    public var currentStep: Int?
    public var stepStyle: RemoteCardStepStyle?
    /// Unpublished drafts and who still has no published reply; older phones ignore it.
    public var pendingDrafts: String?
    public var pendingDraftsPeopleMessage: RemotePeopleMessage?
    public var approvalPeople: [RemoteApprovalPerson]?
    public var viewerApprovalID: Int?
    /// GitLab's reviewer assignments, independent of approval or discussion participation.
    public var assignedReviewerCount: Int?
    /// The paired Mac confirmed automatic approval of this head while findings were open.
    public var approvedWithOpenFindings: Bool?
    public var automaticApprovalOff: Bool?
    public init(author: String? = nil, repository: String, draftBadge: String? = nil, isDraft: Bool? = nil,
                status: String? = nil, nextStep: String? = nil, working: Bool = false,
                chips: [RemoteCardChip] = [], secondaryCTA: RemoteCardCTA? = nil,
                authorUsername: String? = nil, authorAvatarURL: URL? = nil,
                requirements: [String]? = nil, steps: [String]? = nil, currentStep: Int? = nil,
                pendingDrafts: String? = nil, statusSymbol: String? = nil,
                approvalPeople: [RemoteApprovalPerson]? = nil, viewerApprovalID: Int? = nil,
                assignedReviewerCount: Int? = nil, assignees: [RemotePerson]? = nil) {
        self.approvalPeople = approvalPeople; self.viewerApprovalID = viewerApprovalID
        self.assignedReviewerCount = assignedReviewerCount
        self.pendingDrafts = pendingDrafts
        self.requirements = requirements; self.steps = steps; self.currentStep = currentStep
        self.author = author; self.authorUsername = authorUsername; self.authorAvatarURL = authorAvatarURL
        self.assignees = assignees
        self.repository = repository; self.draftBadge = draftBadge; self.isDraft = isDraft
        self.statusSymbol = statusSymbol
        self.status = status; self.nextStep = nextStep; self.working = working
        self.chips = chips; self.secondaryCTA = secondaryCTA
    }
}

/// Optional read-only metadata so older paired installations keep decoding snapshots.
public struct RemoteMRPredecessor: Codable, Equatable, Sendable {
    public enum Source: String, Codable, Sendable { case stack, gitLab }

    public var reference: String
    public var title: String
    public var url: URL
    public var isCurrent: Bool
    public var sources: [Source]?
    public init(reference: String, title: String, url: URL, isCurrent: Bool = true, sources: [Source]? = nil) {
        self.reference = reference; self.title = title; self.url = url; self.isCurrent = isCurrent
        self.sources = sources
    }
}

public struct RemoteMRDependencies: Codable, Equatable, Sendable {
    public struct StackMember: Codable, Equatable, Sendable {
        public let reference: String
        public let title: String
        public let url: URL
        public let isCurrentRequest: Bool

        public init(reference: String, title: String, url: URL, isCurrentRequest: Bool) {
            self.reference = reference
            self.title = title
            self.url = url
            self.isCurrentRequest = isCurrentRequest
        }
    }

    public var stackPosition: String?
    public var predecessors: [RemoteMRPredecessor]
    public var notice: String?
    public var stackMembers: [StackMember]?
    public var hasHiddenDependency: Bool?

    public init(stackPosition: String? = nil, predecessors: [RemoteMRPredecessor] = [], notice: String? = nil,
                stackMembers: [StackMember]? = nil, hasHiddenDependency: Bool? = nil) {
        self.stackPosition = stackPosition; self.predecessors = predecessors; self.notice = notice
        self.stackMembers = stackMembers; self.hasHiddenDependency = hasHiddenDependency
    }
}

public struct RemoteApprovalProgress: Codable, Equatable, Sendable {
    public let completed: Int
    public let required: Int
    public let received: Int?
    public var requirementsSatisfied: Bool? = nil
    public init?(completed: Int, required: Int, received: Int? = nil, requirementsSatisfied: Bool? = nil) {
        guard required >= 0, completed >= 0, completed <= required,
              received.map({ $0 >= 0 }) ?? true else { return nil }
        self.completed = completed; self.required = required
        self.received = received
        self.requirementsSatisfied = requirementsSatisfied
    }
    private enum CodingKeys: String, CodingKey { case completed, required, received, requirementsSatisfied }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let completed = try values.decode(Int.self, forKey: .completed)
        let required = try values.decode(Int.self, forKey: .required)
        let received = try values.decodeIfPresent(Int.self, forKey: .received)
        guard let progress = Self(completed: completed, required: required, received: received) else {
            throw DecodingError.dataCorruptedError(forKey: .completed, in: values, debugDescription: "Invalid required approval progress")
        }
        self = progress
        self.requirementsSatisfied = try values.decodeIfPresent(Bool.self, forKey: .requirementsSatisfied)
    }
}

public struct RemoteMRIssue: Codable, Equatable, Hashable, Sendable {
    public struct DisplayReference: Equatable, Sendable {
        public let label: String
        public let projectPath: String?

        fileprivate init(_ label: String, projectPath: String? = nil) {
            self.label = label
            self.projectPath = projectPath
        }
    }

    public let reference: String
    public let title: String?
    public let url: URL?

    public init(reference: String, title: String? = nil, url: URL? = nil) {
        self.reference = reference
        self.title = title
        self.url = url
    }

    public var linkURL: URL? {
        guard let url, url.absoluteString.utf8.count <= 2_048,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              ["https", "http"].contains(parts.scheme?.lowercased() ?? ""),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil else { return nil }
        return url
    }

    public func displayReference(relativeTo mergeRequestURL: URL?) -> DisplayReference {
        let mergeRequestProject = mergeRequestURL?.path.wholeMatch(of: /\/(.+)\/-\/merge_requests\/[1-9][0-9]*\/?/)?.1
            ?? mergeRequestURL?.path.wholeMatch(of: /\/([^\/]+\/[^\/]+)\/pull\/[1-9][0-9]*\/?/)?.1
        if let url = linkURL {
            guard let issue = url.path.wholeMatch(of: /\/(.+)\/-\/(?:issues|work_items)\/([1-9][0-9]*)\/?/)
                    ?? url.path.wholeMatch(of: /\/([^\/]+\/[^\/]+)\/issues\/([1-9][0-9]*)\/?/)
            else { return .init(reference) }
            let sharesInstance = mergeRequestURL.map {
                url.host?.lowercased() == $0.host?.lowercased() && Self.port(of: url) == Self.port(of: $0)
            } ?? false
            return Self.projectReference(issue.1, iid: issue.2, relativeTo: sharesInstance ? mergeRequestProject : nil)
        }
        if let qualified = reference.wholeMatch(of: /((?:[\w.-]+\/)*[\w.-]+)#([1-9][0-9]*)/) {
            guard qualified.1.contains("/") else { return .init("\(qualified.1) #\(qualified.2)") }
            return Self.projectReference(qualified.1, iid: qualified.2, relativeTo: mergeRequestProject)
        }
        return .init(reference)
    }

    private static func projectReference(_ project: Substring, iid: Substring,
                                         relativeTo mergeRequestProject: Substring?) -> DisplayReference {
        let number = "#\(iid)"
        let repository = project.split(separator: "/").last ?? project
        let label = project == mergeRequestProject ? number : "\(repository) \(number)"
        return .init(label, projectPath: String(project))
    }

    private static func port(of url: URL) -> Int {
        url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80)
    }
}

public struct RemoteCard: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var project: String
    public var url: URL?
    public var head: String?
    public var detail: String
    public var drafts: [RemoteDraft]
    public var actions: [RemoteAction]
    // Optional so phones can still read snapshots from an older Mac.
    public var needsAttention: Bool?
    public var mergeRequestIID: Int?
    public var primaryCTA: RemoteCardCTA?
    public var presentation: RemoteCardText?
    public var dependencies: RemoteMRDependencies?
    public var approvals: RemoteApprovalProgress?
    public var contextRevision: String?
    public var issues: [RemoteMRIssue]?
    public var completionObservedAt: Date?
    public var orderGroup: RemoteBoardOrderGroup?
    /// Pin state is independent of manual ordering, including when the board is read-only.
    public var pinned: Bool?
    public var automation: RemoteCardAutomation?
    public var canRemoveFromBoard: Bool?
    public var hideInterruptsWork: Bool?
    public var canLeaveReview: Bool?
    public var canAcknowledgeFinished: Bool?
    /// The note itself travels only in an explicit read or save for this card.
    public var hasAgentContext: Bool?
    public var businessDecisions: RemoteBusinessDecisions?
    public var boardTraits: RemoteBoardCardTraits?
    public var draftPublication: RemoteDraftPublication?
    public var draftPreparationWarning: String?
    public var manualReplyNoteID: Int?
    public var agentCommentsDisabled: Bool?
    public var manualReplyURL: URL? {
        guard let manualReplyNoteID, let url, ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil, url.user == nil, url.password == nil else { return nil }
        return url.reviewNoteURL(manualReplyNoteID) ?? url
    }
    public init(id: String, title: String, project: String, url: URL?, head: String? = nil,
                detail: String = "", drafts: [RemoteDraft] = [], actions: [RemoteAction] = [],
                needsAttention: Bool? = nil, mergeRequestIID: Int? = nil, primaryCTA: RemoteCardCTA? = nil,
                presentation: RemoteCardText? = nil, dependencies: RemoteMRDependencies? = nil,
                approvals: RemoteApprovalProgress? = nil, contextRevision: String? = nil,
                completionObservedAt: Date? = nil) {
        self.id = id; self.title = title; self.project = project; self.url = url; self.head = head
        self.detail = detail; self.drafts = drafts; self.actions = actions
        self.needsAttention = needsAttention; self.mergeRequestIID = mergeRequestIID; self.primaryCTA = primaryCTA; self.presentation = presentation; self.dependencies = dependencies
        self.approvals = approvals
        self.contextRevision = contextRevision
        self.completionObservedAt = completionObservedAt
    }
}

public struct RemoteLane: Codable, Equatable, Identifiable, Sendable {
    public var id: RemoteLaneID
    public var cards: [RemoteCard]
    /// Older Macs split manual lanes by automation status.
    public var groupsDrafts: Bool?
    public init(id: RemoteLaneID, cards: [RemoteCard]) { self.id = id; self.cards = cards }
}

public struct RemoteBoard: Codable, Equatable, Sendable {
    public var connectedServices: [CodeHost]?
    public var serviceFilter: CodeHost?
    public static let inboxReadCardID = "inbox:read"
    public static let inboxReadActionID = "markAllRead"

    public var hostSession: UUID
    public var account: String
    public var updatedAt: Date?
    public var partial: Bool
    /// The Mac is still reading data. Partial snapshots remain read-only.
    public var refreshing: Bool?
    public var automationPaused: Bool?
    /// Selected coding provider for display. Unknown values can fall back to a generic icon.
    public var codingProvider: String?
    public var lanes: [RemoteLane]
    public var draftRegeneration: RemoteDraftRegenerationControl?
    public var inboxReadAction: RemoteAction?
    public var cardAssistants: [RemoteCardAssistant]?
    public var issueTagsOmitted: Bool?
    /// Hidden review assignments are separate from Inbox notices and board lanes.
    public var hiddenReviews: [RemoteCard]?
    public var hiddenOwn: [RemoteCard]?
    public init(hostSession: UUID, account: String, updatedAt: Date? = nil, partial: Bool = false, lanes: [RemoteLane],
                automationPaused: Bool? = nil, draftRegeneration: RemoteDraftRegenerationControl? = nil) {
        self.hostSession = hostSession; self.account = account; self.updatedAt = updatedAt
        self.partial = partial; self.lanes = lanes; self.automationPaused = automationPaused
        self.draftRegeneration = draftRegeneration
    }
    public var inboxReadCard: RemoteCard? {
        guard !partial, let action = inboxReadAction, action.id == Self.inboxReadActionID,
              action.kind == .markDone else { return nil }
        return .init(id: Self.inboxReadCardID, title: "", project: "", url: nil, actions: [action])
    }
    public var commandCards: [RemoteCard] { cards + additionalCommandCards }
    private var additionalCommandCards: [RemoteCard] { hiddenCards + [draftRegeneration?.card, inboxReadCard].compactMap { $0 } }
    public var cards: [RemoteCard] { lanes.flatMap(\.cards) }
    fileprivate var hiddenCards: [RemoteCard] { (hiddenReviews ?? []) + (hiddenOwn ?? []) }

    /// Search visible lanes in board order without copying every card into a temporary array.
    public func card(id: RemoteCard.ID, matching matches: (RemoteCard) -> Bool = { _ in true }) -> RemoteCard? {
        for lane in lanes {
            for index in lane.cards.indices where lane.cards[index].id == id {
                let card = lane.cards[index]
                if matches(card) { return card }
            }
        }
        return nil
    }

    func commandCard(id: RemoteCard.ID, matching matches: (RemoteCard) -> Bool) -> RemoteCard? {
        card(id: id, matching: matches) ?? additionalCommandCards.first { $0.id == id && matches($0) }
    }

    public var avatarThumbnailURLs: [URL] {
        // Keep delivery priority across lanes without flattening the board or copying its drafts.
        var authors = [URL](), approvers = [URL](), people = [URL](), recipients = [URL](), assignees = [URL]()
        func append(_ persons: [RemotePerson]?, to urls: inout [URL]) {
            for person in persons ?? [] {
                if let url = person.avatarURL { urls.append(url) }
            }
        }
        for lane in lanes {
            for index in lane.cards.indices {
                if let text = lane.cards[index].presentation {
                    if let url = text.authorAvatarURL { authors.append(url) }
                    for approver in text.approvalPeople ?? [] {
                        if let url = approver.avatarURL { approvers.append(url) }
                    }
                    append(text.statusPeopleMessage?.people, to: &people)
                    append(text.requirementPeopleMessage?.people, to: &people)
                    append(text.pendingDraftsPeopleMessage?.people, to: &people)
                    append(text.threadResolutionPeople, to: &people)
                    append(text.assignees, to: &assignees)
                }
                for draft in lane.cards[index].drafts { append(draft.replyRecipients, to: &recipients) }
            }
        }
        for hidden in [hiddenReviews, hiddenOwn] {
            for card in hidden ?? [] { append(card.presentation?.assignees, to: &assignees) }
        }
        return RemoteAvatarThumbnail.eligibleURLs(authors + approvers + people + recipients + assignees)
    }
}

public struct RemoteAvatarThumbnail: Codable, Equatable, Sendable {
    public static let maximumBytes = 4096
    // Leave room in the encrypted payload for base64 and JSON slash escaping.
    public static let batchSize = 8
    public let url: URL
    public let jpeg: Data

    public init(url: URL, jpeg: Data) {
        self.url = url
        self.jpeg = jpeg
    }

    static func eligibleURLs(_ urls: [URL]) -> [URL] {
        var seen = Set<URL>()
        return urls.filter { url in
            guard url.scheme?.lowercased() == "https", url.absoluteString.utf8.count <= 1024 else { return false }
            return seen.insert(url).inserted
        }
    }
}

public struct RemoteCommand: Codable, Equatable, Sendable {
    public var id: UUID
    public var hostSession: UUID
    public var account: String
    public var cardID: String
    public var actionID: String
    public var token: String
    /// Parameters for an action that takes them, such as `RemoteCommentOriginRequest`. The host validates them itself.
    public var argument: String?
    public var isFeedbackSuggestionDecision: Bool {
        actionID.hasPrefix("ignoreSuggestion:") || actionID.hasPrefix("restoreSuggestion:")
    }
    public var isCompletionAcknowledgement: Bool {
        cardID.hasPrefix("completion:") && actionID == "seen"
    }
    public var isInboxRead: Bool {
        cardID == RemoteBoard.inboxReadCardID && actionID == RemoteBoard.inboxReadActionID
    }
    public var isTodoAcknowledgement: Bool {
        cardID.hasPrefix("todo:") && actionID == "markDone"
    }
    public var isDraftRegeneration: Bool { cardID == RemoteDraftRegenerationControl.cardID }
    public var isDraftPublicationSelection: Bool { actionID == RemoteDraftPublication.actionID }
    public var isCardChange: Bool { actionID == RemoteCardChange.actionID }
    public var isBusinessDecisionChange: Bool { actionID == RemoteActionKind.editBusinessDecision.rawValue }
    public var isAgentContextChange: Bool { actionID == RemoteActionKind.editAgentContext.rawValue }
    public var isMergeSubmission: Bool {
        cardID.hasPrefix("mr:") && (actionID == RemoteActionKind.merge.rawValue || actionID == RemoteActionKind.enqueueMerge.rawValue)
    }
    public var receiptIdentity: Self {
        guard isDraftRegeneration || isCardChange || isAgentContextChange || isBusinessDecisionChange || isDraftPublicationSelection,
              let argument else { return self }
        if argument.hasPrefix("sha256:"), argument.utf8.count == 71,
           argument.dropFirst(7).allSatisfy({ "0123456789abcdef".contains($0) }) { return self }
        var receipt = self
        // Persist the identity of arguments without retaining user instructions.
        receipt.argument = "sha256:" + RemoteDraftRegenerationPage.token(Data(argument.utf8))
        return receipt
    }
    public init(id: UUID = UUID(), hostSession: UUID, account: String, cardID: String, actionID: String, token: String,
                argument: String? = nil) {
        self.id = id; self.hostSession = hostSession; self.account = account; self.cardID = cardID; self.actionID = actionID; self.token = token
        self.argument = argument
    }
}

public struct RemoteCommandResult: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable { case running, completed, changed, failed, uncertain, limit, partial, queued, inTrain, checked }
    public var id: UUID
    public var status: Status
    public var message: String?
    public init(id: UUID, status: Status, message: String? = nil) {
        self.id = id; self.status = status; self.message = message
    }
}

public struct RemoteMessage: Codable, Sendable {
    public static let mergeActionsCapability = "merge-actions-v1"
    public static let commentReviewCapability = "comment-review-v1"
    public static let jobRecoveryCapability = "job-recovery-v1"
    public static let commentWorkflowsCapability = "comment-workflows-v1"
    public static let detailsCapability = "mr-details-v1"
    public static let detailContextCapability = "detail-context-v1"
    public static let detailPreviewCapability = "detail-preview-v1"
    public static let cachedDetailsCapability = "detail-cache-v1"
    public static let detailOriginsCapability = "detail-origins-v1"
    public static let mrControlsCapability = "mr-controls-v1"
    public static let personalApprovalCapability = "personal-approval-v1"
    public static let reviewerEditingCapability = "reviewer-editing-v1"
    public static let reviewerBatchCapability = "reviewer-batch-v1"
    public static let commentOriginCapability = "comment-origin-v1"
    public static let markReadyCapability = "mark-ready-v1"
    public static let draftFindingDismissalCapability = "draft-finding-dismissal-v1"
    public static let draftSelectionCapability = "draft-selection-v1"
    public static let mrBoardActionsCapability = "mr-board-actions-v1"
    public static let draftRegenerationCapability = "draft-regeneration-v1"
    /// Host accepts `DraftRegenerationStyle` presets and rejects free-form remote instructions.
    public static let draftRegenerationStylesCapability = "draft-regeneration-styles-v1"
    public static let boardAvatarsCapability = "board-avatars-v1"
    public static let detailAvatarsCapability = "detail-avatars-v1"
    public static let boardOrderCapability = "board-order-v1"
    public static let cardActionsCapability = "card-actions-v1"
    public static let businessDecisionsCapability = "business-decisions-v1"
    public static let agentContextCapability = "agent-context-v1"
    public static let reviewBoardCapability = "review-board-v1"
    public static let ownHideCapability = "own-hide-v1"
    public enum Kind: String, Codable, Sendable { case hello, snapshot, command, accepted, result, receipt, receiptResult = "receipt-result", unavailable, hostReady = "host-ready", detailRequest = "detail-request", details, cancelDetails = "cancel-details"
        case draftRegenerationRequest = "draft-regeneration-request", draftRegenerationPage = "draft-regeneration-page"
        case avatarThumbnails = "avatar-thumbnails"
        case boardOrderRequest = "board-order-request"
        case reviewerSearch = "reviewer-search", reviewerResults = "reviewer-results"
        case businessDecisionRequest = "business-decision-request", businessDecisionPage = "business-decision-page"
        case agentContextRequest = "agent-context-request", agentContextResponse = "agent-context-response"
    }
    public var type: Kind
    public var challenge: UUID?
    public var board: RemoteBoard?
    public var command: RemoteCommand?
    public var result: RemoteCommandResult?
    public var capabilities: [String]?
    public var detailRequest: RemoteDetailRequest?
    public var detailResponse: RemoteDetailResponse?
    public var detailOrigins: RemoteDetailOrigins?
    public var draftRegenerationRequest: RemoteDraftRegenerationPageRequest?
    public var draftRegenerationPage: RemoteDraftRegenerationPage?
    public var cachedAvatarURLs: [URL]?
    public var avatarThumbnails: [RemoteAvatarThumbnail]?
    public var boardOrderMove: RemoteBoardOrderMove?
    public var boardOrderApplied: Bool?
    public var reviewerSearch: RemoteReviewerSearch?
    public var reviewerResults: RemoteReviewerResults?
    public var businessDecisionRequest: RemoteBusinessDecisionRequest?
    public var businessDecisionPage: RemoteBusinessDecisionPage?
    public var agentContextTarget: RemoteAgentContextTarget?
    public var agentContext: MRAgentContextSnapshot?
    /// True reads GitLab before answering. Otherwise the host returns its current board.
    public var refresh: Bool?
    /// An explicit refresh of the issues shown in a single MR's Details.
    public var refreshDetailIssues: Bool?
    public var serviceFilter: CodeHost?
    public init(type: Kind, challenge: UUID? = nil, board: RemoteBoard? = nil,
                command: RemoteCommand? = nil, result: RemoteCommandResult? = nil, capabilities: [String]? = nil,
                detailRequest: RemoteDetailRequest? = nil, detailResponse: RemoteDetailResponse? = nil,
                detailOrigins: RemoteDetailOrigins? = nil, refresh: Bool? = nil,
                draftRegenerationRequest: RemoteDraftRegenerationPageRequest? = nil,
                draftRegenerationPage: RemoteDraftRegenerationPage? = nil,
                cachedAvatarURLs: [URL]? = nil, avatarThumbnails: [RemoteAvatarThumbnail]? = nil,
                boardOrderMove: RemoteBoardOrderMove? = nil, boardOrderApplied: Bool? = nil,
                reviewerSearch: RemoteReviewerSearch? = nil, reviewerResults: RemoteReviewerResults? = nil,
                refreshDetailIssues: Bool? = nil, serviceFilter: CodeHost? = nil,
                businessDecisionRequest: RemoteBusinessDecisionRequest? = nil, businessDecisionPage: RemoteBusinessDecisionPage? = nil,
                agentContextTarget: RemoteAgentContextTarget? = nil, agentContext: MRAgentContextSnapshot? = nil) {
        self.serviceFilter = serviceFilter
        self.type = type; self.challenge = challenge; self.board = board; self.command = command; self.result = result
        self.refresh = refresh
        self.refreshDetailIssues = refreshDetailIssues
        self.capabilities = capabilities
        self.detailRequest = detailRequest; self.detailResponse = detailResponse
        self.detailOrigins = detailOrigins
        self.draftRegenerationRequest = draftRegenerationRequest; self.draftRegenerationPage = draftRegenerationPage
        self.cachedAvatarURLs = cachedAvatarURLs
        self.avatarThumbnails = avatarThumbnails
        self.boardOrderMove = boardOrderMove
        self.boardOrderApplied = boardOrderApplied
        self.reviewerSearch = reviewerSearch; self.reviewerResults = reviewerResults
        self.businessDecisionRequest = businessDecisionRequest
        self.businessDecisionPage = businessDecisionPage
        self.agentContextTarget = agentContextTarget
        self.agentContext = agentContext
    }
}

extension RemoteMessage {
    /// Leave room for the board itself when optional metadata would exceed the transport limit.
    public func fittingSnapshotMetadata() -> Self {
        guard type == .snapshot, let board else { return self }
        func hasDependencyBadgeDetails(_ card: RemoteCard) -> Bool {
            card.dependencies?.stackMembers != nil || card.dependencies?.hasHiddenDependency != nil
        }
        let includesDependencyBadgeDetails = board.lanes.contains { $0.cards.contains(where: hasDependencyBadgeDetails) }
            || board.hiddenCards.contains(where: hasDependencyBadgeDetails)
        let hasAssignees = board.lanes.contains { $0.cards.contains { $0.presentation?.assignees != nil } }
            || board.hiddenCards.contains { $0.presentation?.assignees != nil }
        let hasIssueTags = board.lanes.contains { $0.cards.contains { $0.issues != nil } }
        let hasReviewTraits = board.lanes.contains { $0.cards.contains { $0.boardTraits != nil } }
        let hasAgentContextMarkers = board.lanes.contains { $0.cards.contains { $0.hasAgentContext != nil } }
        guard includesDependencyBadgeDetails || hasAssignees || hasIssueTags || hasReviewTraits || hasAgentContextMarkers
                || board.hiddenReviews != nil || board.hiddenOwn != nil,
              let size = try? JSONEncoder().encode(self).count, size > RemoteCipher.maximumPayloadBytes else { return self }
        var result = self
        var shortened = board
        if includesDependencyBadgeDetails {
            for lane in shortened.lanes.indices {
                shortened.lanes[lane].cards = shortened.lanes[lane].cards.map(\.withoutDependencyBadgeDetails)
            }
            shortened.hiddenReviews = shortened.hiddenReviews?.map(\.withoutDependencyBadgeDetails)
            shortened.hiddenOwn = shortened.hiddenOwn?.map(\.withoutDependencyBadgeDetails)
            result.board = shortened
            if let size = try? JSONEncoder().encode(result).count, size <= RemoteCipher.maximumPayloadBytes { return result }
        }
        if hasAssignees {
            for lane in shortened.lanes.indices {
                for card in shortened.lanes[lane].cards.indices { shortened.lanes[lane].cards[card].presentation?.assignees = nil }
            }
            for card in shortened.hiddenReviews?.indices ?? 0..<0 {
                shortened.hiddenReviews?[card].presentation?.assignees = nil
            }
            for card in shortened.hiddenOwn?.indices ?? 0..<0 {
                shortened.hiddenOwn?[card].presentation?.assignees = nil
            }
            result.board = shortened
            if let size = try? JSONEncoder().encode(result).count, size <= RemoteCipher.maximumPayloadBytes { return result }
        }
        if shortened.hiddenReviews != nil || shortened.hiddenOwn != nil {
            shortened.hiddenReviews = nil
            shortened.hiddenOwn = nil
            result.board = shortened
            if let size = try? JSONEncoder().encode(result).count, size <= RemoteCipher.maximumPayloadBytes { return result }
        }
        if hasIssueTags {
            for lane in shortened.lanes.indices {
                for card in shortened.lanes[lane].cards.indices {
                    shortened.lanes[lane].cards[card].issues = shortened.lanes[lane].cards[card].issues?.map {
                        .init(reference: $0.reference, url: $0.url)
                    }
                }
            }
            result.board = shortened
            if let size = try? JSONEncoder().encode(result).count, size <= RemoteCipher.maximumPayloadBytes { return result }
            for lane in shortened.lanes.indices {
                for card in shortened.lanes[lane].cards.indices { shortened.lanes[lane].cards[card].issues = nil }
            }
            shortened.issueTagsOmitted = true
            result.board = shortened
            if let size = try? JSONEncoder().encode(result).count, size <= RemoteCipher.maximumPayloadBytes { return result }
        }
        if hasReviewTraits {
            shortened.removeReviewBoardTraits()
            result.board = shortened
            if let size = try? JSONEncoder().encode(result).count, size <= RemoteCipher.maximumPayloadBytes { return result }
        }
        if hasAgentContextMarkers {
            for lane in shortened.lanes.indices {
                for card in shortened.lanes[lane].cards.indices { shortened.lanes[lane].cards[card].hasAgentContext = nil }
            }
        }
        // An otherwise valid legacy-size snapshot may have no bytes left even for the omission flag.
        shortened.issueTagsOmitted = nil
        result.board = shortened
        return result
    }
}

extension RemoteBoard {
    fileprivate mutating func removeReviewBoardTraits() {
        hiddenReviews = nil
        for lane in lanes.indices {
            for card in lanes[lane].cards.indices {
                lanes[lane].cards[card].boardTraits = nil
                lanes[lane].cards[card].actions.removeAll { $0.id == RemoteAction.reviewSeenID }
            }
        }
    }

    public func forClient(supportsCommentReview: Bool, supportsMergeActions: Bool = false, supportsMRControls: Bool = false,
                          supportsCommentOrigins: Bool = false, supportsMarkReady: Bool = false,
                          supportsDraftRegeneration: Bool = false, supportsPersonalApproval: Bool = false,
                          supportsReviewerEditing: Bool = false, supportsCardActions: Bool = false,
                          supportsReviewBoard: Bool = false, supportsMRBoardActions: Bool = false,
                          supportsDraftFindingDismissal: Bool = false, supportsAgentContext: Bool = false,
                          supportsDraftSelection: Bool = false, supportsCommentWorkflows: Bool = false,
                          supportsBusinessDecisions: Bool = false) -> Self {
        var compatible = self
        if !supportsDraftRegeneration { compatible.draftRegeneration = nil }
        if !supportsCardActions { compatible.cardAssistants = nil }
        if !supportsReviewBoard { compatible.removeReviewBoardTraits() }
        for lane in compatible.lanes.indices {
            for card in compatible.lanes[lane].cards.indices {
                var projected = compatible.lanes[lane].cards[card]
                if !supportsBusinessDecisions { projected.businessDecisions = nil }
                if !supportsCommentWorkflows {
                    if projected.manualReplyNoteID != nil {
                        // Older phones share the saved preference with ordinary draft review.
                        if supportsDraftSelection {
                            for index in projected.actions.indices where projected.actions[index].kind == .finishCommentReview {
                                projected.actions[index].requiresExplicitConfirmation = true
                            }
                        } else {
                            projected.removeActions { $0.kind == .finishCommentReview }
                        }
                    }
                    projected.manualReplyNoteID = nil
                    projected.agentCommentsDisabled = nil
                }
                if !supportsDraftSelection { projected.draftPublication = nil }
                if !supportsAgentContext || !supportsCardActions { projected.hasAgentContext = nil }
                if !supportsCardActions {
                    if !supportsReviewBoard { projected.pinned = nil }
                    projected.automation = nil
                    projected.canRemoveFromBoard = nil
                    projected.hideInterruptsWork = nil
                    projected.canLeaveReview = nil
                    projected.canAcknowledgeFinished = nil
                }
                if !supportsPersonalApproval { projected.presentation?.automaticApprovalOff = nil }
                if !supportsCommentReview, projected.drafts.isEmpty, projected.primaryCTA?.destination == .drafts {
                    projected.primaryCTA = nil
                }
                if !supportsMRBoardActions {
                    projected.primaryCTA?.showsOnCard = nil
                    projected.presentation?.secondaryCTA?.showsOnCard = nil
                    projected.presentation?.additionalCTAs = nil
                    projected.presentation?.statusContext = nil
                }
                projected.removeActions { action in
                    if action.kind == .publish || action.kind == .publishDraft {
                        if action.requiresExplicitConfirmation == true && !supportsDraftSelection { return true }
                    }
                    return switch action.kind {
                    case .editCard: !supportsCardActions
                    case .editReviewers: !supportsReviewerEditing
                    case .personalApprove, .removeApproval: !supportsPersonalApproval
                    case .markReady: !supportsMarkReady
                    case .ignoreReviewFinding: !supportsDraftFindingDismissal || !supportsCommentReview
                    case .setCommentOrigin: !supportsCommentOrigins
                    case .publishDraft: !supportsMRControls || supportsDraftSelection
                    case .runReview, .stopJob, .ignoreSuggestion, .restoreSuggestion: !supportsMRControls
                    case .merge, .enqueueMerge, .resolveThreads, .checkThreads: !supportsMergeActions
                    case .deleteDraft, .finishCommentReview: !supportsCommentReview
                    case .claimAssignment: !supportsMRBoardActions
                    case .markDone where action.id == RemoteAction.finishedSeenID: !supportsMRBoardActions
                    default: false
                    }
                }
                compatible.lanes[lane].cards[card] = projected
            }
        }
        return compatible
    }
}

public enum RemoteDigest {
    public static func token<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return SHA256.hash(data: try encoder.encode(value)).map { String(format: "%02x", $0) }.joined()
    }
}
