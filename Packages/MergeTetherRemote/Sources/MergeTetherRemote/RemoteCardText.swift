import Foundation

public extension RemoteCardText {
    /// Only a complete, renderable timeline may replace other information on the board.
    var timelineStyle: RemoteCardStepStyle? {
        guard let stepStyle, let steps, let currentStep, (2...3).contains(steps.count),
              (0...1).contains(currentStep), steps.count - currentStep <= 2,
              steps.allSatisfy({ !$0.isEmpty }), !stepStyle.badge.isEmpty,
              stepStyle.previousFailure == nil || currentStep == 1,
              !stepStyle.replaces.contains(.requirements) || requirements?.count == 1,
              statusContext?.finished == nil, statusContext?.refreshFailureHelp == nil else { return nil }
        return stepStyle
    }

    var boardChips: [RemoteCardChip] {
        guard let style = timelineStyle else { return chips }
        return chips.filter { !style.covers($0.timelineElement, failure: $0.timelineFailure) }
    }

    fileprivate func quotesTimelineNote(_ id: Int) -> Bool {
        guard id > 0, let details = timelineStyle?.stepDetails, details.count == steps?.count else { return false }
        return details.contains { detail in
            detail?.comments.prefix(3).contains { $0.noteID == id && !$0.excerpt.isEmpty } == true
        }
    }

    var showsDraftStyle: Bool {
        // Older Macs only sent the translated badge. These were the two supported locales.
        isDraft ?? (draftBadge == "DRAFT" || draftBadge == "SZKIC")
    }
}

public extension RemoteReviewSummary {
    var quotedNoteID: Int? {
        guard kind == .blocker, detailIsQuote == true, detail?.isEmpty == false, let noteID, noteID > 0 else { return nil }
        return noteID
    }
}

public struct RemoteCardSelection: Identifiable, Equatable, Sendable {
    public let card: RemoteCard
    public let cta: RemoteCardCTA?
    public let quotedNoteID: Int?
    public var id: String { card.id }
    public var destination: RemoteCardCTA.Destination { quotedNoteID == nil ? cta?.destination ?? .overview : .discussions }
    public var needsDetails: Bool { [.feedback, .assistantRuns, .discussions].contains(destination) }
    public var reviewSeenAction: RemoteAction? {
        quotedNoteID != nil || cta?.duplicatesCardTap == false ? card.reviewSeenAction : nil
    }

    public init(card: RemoteCard, cta: RemoteCardCTA? = nil, quotedNoteID: Int? = nil) {
        self.card = card; self.cta = cta
        if cta == nil, let quotedNoteID, let text = card.presentation,
           text.reviewSummary?.quotedNoteID == quotedNoteID || text.quotesTimelineNote(quotedNoteID) {
            self.quotedNoteID = quotedNoteID
        } else {
            self.quotedNoteID = nil
        }
    }

    /// Findings quote the opening note. A timeline may also quote a reply inside a thread.
    public func quotedThreadID(in threads: [RemoteDetailThread]?) -> String? {
        guard let quotedNoteID, let threads else { return nil }
        let noteID = String(quotedNoteID)
        let matches = threads.filter { $0.notes.contains { $0.id == noteID } }
        guard matches.count == 1, let thread = matches.first, threads.count(where: { $0.id == thread.id }) == 1,
              thread.notes.count(where: { $0.id == noteID }) == 1,
              thread.notes.first?.id == noteID || card.presentation?.quotesTimelineNote(quotedNoteID) == true else { return nil }
        return thread.id
    }

    public func action(in current: RemoteCard) -> RemoteAction? {
        guard current.hasSameActionContext(as: card), let id = cta?.actionID,
              let advertised = card.actions.first(where: { $0.id == id }) else { return nil }
        return current.actions.first { $0 == advertised }
    }
}

/// The phone shows each sentence once, like the Mac card: a status or next step that repeats
/// the card's explanation adds nothing, and older hosts may still send such repeats.
public extension RemoteCard {
    mutating func removeActions(where shouldRemove: (RemoteAction) -> Bool) {
        let removed = Set(actions.filter(shouldRemove).map(\.id))
        guard !removed.isEmpty else { return }
        actions.removeAll { removed.contains($0.id) }
        func isRemoved(_ cta: RemoteCardCTA) -> Bool { cta.actionID.map(removed.contains) == true }
        if primaryCTA.map(isRemoved) == true { primaryCTA = nil }
        if presentation?.secondaryCTA.map(isRemoved) == true { presentation?.secondaryCTA = nil }
        presentation?.additionalCTAs?.removeAll(where: isRemoved)
        if presentation?.additionalCTAs?.isEmpty == true { presentation?.additionalCTAs = nil }
    }

    var commandActions: [RemoteAction] {
        var commands = actions + drafts.flatMap { ($0.aiReplyDecisions ?? []).flatMap { [$0.reply, $0.human] } }
        if let agentContextAction { commands.append(agentContextAction) }
        if let businessDecisionAction { commands.append(businessDecisionAction) }
        return commands
    }


    var reviewSeenAction: RemoteAction? {
        guard boardTraits?.isNew == true else { return nil }
        return actions.first { $0.id == RemoteAction.reviewSeenID && $0.kind == .markDone }
    }

    func hasSameActionContext(as other: RemoteCard) -> Bool {
        hasSameRequest(as: other) && drafts == other.drafts
    }

    func offers(_ action: RemoteAction, shownOn other: RemoteCard, argument: String?) -> Bool {
        guard commandActions.contains(action) else { return false }
        if action.kind == .editBusinessDecision {
            return hasSameRequest(as: other) && other.businessDecisionAction == action
                && RemoteBusinessDecisionChange(argument: argument) != nil
        }
        if action.kind == .retryJob {
            guard let recovery = action.jobRecovery else { return argument == nil && hasSameActionContext(as: other) }
            return recovery.choice(for: argument) != nil && hasSameActionContext(as: other)
        }
        if action.id == RemoteDraftPublication.actionID {
            return hasSameRequest(as: other) && draftPublication?.selectedIDs(argument: argument) != nil
        }
        return hasSameActionContext(as: other)
    }

    private func hasSameRequest(as other: RemoteCard) -> Bool {
        id == other.id && title == other.title && project == other.project && url == other.url
            && head == other.head && contextRevision == other.contextRevision
    }

    var detailContextDigest: String? {
        var content = withoutDependencyBadgeDetails.withoutDependencySources
        content.detail = ""
        content.presentation = nil
        content.needsAttention = nil
        content.primaryCTA = nil
        content.orderGroup = nil
        content.pinned = nil
        content.automation = nil
        content.canRemoveFromBoard = nil
        content.canLeaveReview = nil
        content.canAcknowledgeFinished = nil
        content.hasAgentContext = nil
        content.businessDecisions = nil
        content.boardTraits = nil
        content.actions.removeAll { $0.kind == .editCard || $0.id == RemoteAction.reviewSeenID }
        content.issues = nil
        return try? RemoteDigest.token(content)
    }

    /// Supplemental popover data does not change action tokens or an older phone's detail context.
    var withoutDependencyBadgeDetails: Self {
        var card = self
        card.dependencies?.stackMembers = nil
        card.dependencies?.hasHiddenDependency = nil
        return card
    }

    var visibleStatus: String? {
        guard let status = presentation?.status?.trimmingCharacters(in: .whitespacesAndNewlines), !status.isEmpty,
              !Self.repeats(status, in: [detail]) else { return nil }
        return presentation?.status
    }

    var visibleNextStep: String? {
        guard let next = presentation?.nextStep?.trimmingCharacters(in: .whitespacesAndNewlines), !next.isEmpty,
              !Self.repeats(next, in: [detail, presentation?.status ?? ""]) else { return nil }
        return presentation?.nextStep
    }

    var boardStatus: String? {
        guard presentation?.reviewSummary == nil, presentation?.reviewCompletionInDetailsOnly != true,
              presentation?.timelineStyle?.replaces.contains(.status) != true else { return nil }
        return visibleStatus
    }
    var boardNextStep: String? {
        guard presentation?.reviewSummary == nil, presentation?.reviewCompletionInDetailsOnly != true else { return nil }
        if let style = presentation?.timelineStyle, style.showsNextStep != true { return nil }
        return visibleNextStep
    }

    /// Policy lines already stated by the card itself, mirroring the Mac summary's exclusions.
    func visiblePolicy(_ policy: [String]) -> [String] {
        let cardText = [detail, presentation?.status ?? "", presentation?.nextStep ?? ""]
        var shown: [String] = []
        for line in policy where !Self.repeats(line, in: cardText + shown) {
            shown.append(line)
        }
        return shown
    }

    private static func repeats(_ text: String, in others: [String]) -> Bool {
        let key = normalized(text)
        guard !key.isEmpty else { return true }
        return others.contains { other in
            let candidate = normalized(other)
            return !candidate.isEmpty && (candidate == key
                || candidate.components(separatedBy: "\n\n").map(normalized).contains(key))
        }
    }

    private static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
    }
}

extension RemoteCard {
    var withoutDependencySources: Self {
        guard var dependencies, dependencies.predecessors.contains(where: { $0.sources != nil }) else { return self }
        for index in dependencies.predecessors.indices { dependencies.predecessors[index].sources = nil }
        var card = self
        card.dependencies = dependencies
        return card
    }
}
