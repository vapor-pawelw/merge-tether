import Foundation

/// The immutable conversation shown alongside this selection when the user clicked Publish.
struct DraftPublicationPreview: Sendable {
    let target: MRDiscussionTarget
    let accountRevision: UInt64
    let userID: Int
    let request: GitLabMergeRequest
    let discussions: [GitLabMergeRequestDiscussion]
}

struct DraftPublicationConfirmation {
    let workers: Set<UUID>

    var required: Bool { !workers.isEmpty }
    var warning: LocalizedStringResource? { required ? .CommentReview.commentReviewPublicationPreparing : nil }
    var title: LocalizedStringResource { .CommentReview.commentReviewPublicationPublishNow }
    var accept: LocalizedStringResource { .CommentReview.commentReviewPublicationPublishNowButton }
    var message: LocalizedStringResource { .CommentReview.commentReviewPublicationPublishNowDetail }
}

/// One explicit action. Only confirmed submissions count, even if a draft later disappears.
struct DraftPublicationResult: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        case completed, draftsRemaining, reviewPending, stopped(LocalizedStringResource)
    }

    let confirmed: Int
    let selected: Int
    let outcome: Outcome
    var writeUnconfirmed = false

    var needsAttention: Bool {
        switch outcome {
        case .completed, .draftsRemaining: false
        case .reviewPending, .stopped: true
        }
    }

    var message: String {
        let detail: LocalizedStringResource = switch outcome {
        case .completed: .DraftPublication.draftPublicationReviewCompleted
        case .draftsRemaining: .DraftPublication.draftPublicationDraftsRemaining
        case .reviewPending: .CommentReview.commentReviewPending
        case .stopped(let reason): reason
        }
        guard selected > 0 else { return String(localized: detail) }
        let count = String(localized: .DraftPublication.draftPublicationConfirmed(confirmed, selected))
        return count + " " + String(localized: detail)
    }
}

struct DraftPublicationRisk: Identifiable, Equatable, Sendable {
    let id: Int
    let discussionID: String?
    let hasPotentialQuickActions: Bool
    let resolvesDiscussion: Bool

    static func hasSideEffects(_ draft: GitLabDraftNote) -> Bool {
        draft.resolveDiscussion == true || hasQuickAction(in: draft.note)
    }

    init?(draft: GitLabDraftNote) {
        guard let id = draft.id, id > 0 else { return nil }
        let hasPotentialQuickActions = Self.hasQuickAction(in: draft.note)
        let resolvesDiscussion = draft.resolveDiscussion == true
        guard hasPotentialQuickActions || resolvesDiscussion else { return nil }
        self.id = id
        discussionID = draft.discussionID
        self.hasPotentialQuickActions = hasPotentialQuickActions
        self.resolvesDiscussion = resolvesDiscussion
    }

    static func hasQuickAction(in note: String?) -> Bool {
        // Even a slash-command example inside a fence can execute a GitLab quick action.
        (note ?? "").split(whereSeparator: \.isNewline).contains {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("/")
        }
    }

    var messages: [LocalizedStringResource] {
        var result: [LocalizedStringResource] = []
        if hasPotentialQuickActions { result.append(.DraftPublication.draftPublicationQuickActions(id)) }
        if resolvesDiscussion { result.append(.DraftPublication.draftPublicationResolvesDiscussion(id)) }
        if let discussionID, !discussionID.isEmpty { result.append(.DraftPublication.draftPublicationThread(discussionID)) }
        return result
    }
}

/// Holds the exact draft snapshots chosen by the user, not just reusable note IDs.
struct DraftPublicationSelection {
    private var selected: [Int: GitLabDraftNote] = [:]

    init() {}

    init(selectingAll drafts: [GitLabDraftNote]) {
        for draft in drafts { setSelected(true, draft: draft) }
        reconcile(with: drafts)
    }

    static func canSelect(_ draft: GitLabDraftNote) -> Bool {
        (draft.id ?? 0) > 0 && draft.authorID > 0
            && draft.note?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    func isSelected(_ draft: GitLabDraftNote) -> Bool {
        guard let id = draft.id, Self.canSelect(draft) else { return false }
        return selected[id] == draft
    }

    mutating func setSelected(_ enabled: Bool, draft: GitLabDraftNote) {
        guard let id = draft.id else { return }
        if enabled, Self.canSelect(draft) { selected[id] = draft }
        else { selected.removeValue(forKey: id) }
    }

    func selectedDrafts(from drafts: [GitLabDraftNote]) -> [GitLabDraftNote] {
        let counts = drafts.reduce(into: [Int: Int]()) { counts, draft in
            if let id = draft.id { counts[id, default: 0] += 1 }
        }
        return drafts.filter { isSelected($0) && $0.id.map { counts[$0] == 1 } == true }
    }

    mutating func reconcile(with drafts: [GitLabDraftNote]) {
        selected = Dictionary(uniqueKeysWithValues: selectedDrafts(from: drafts).compactMap { draft in
            draft.id.map { ($0, draft) }
        })
    }
}

/// Selection defaults belong to one presentation, never a poll or an account refresh.
struct DraftPublicationSession {
    var selection = DraftPublicationSelection()
    private var isOpen = false
    private var submissionID: UUID?
    private(set) var publishing: [GitLabDraftNote]?
    private(set) var result: DraftPublicationResult?

    /// Duplicates of a published reply start unchecked; the user may still pick one deliberately.
    mutating func open(with drafts: [GitLabDraftNote], accountAvailable: Bool = true, duplicateIDs: Set<Int> = []) {
        guard !isOpen else { return }
        isOpen = true
        selection = accountAvailable
            ? DraftPublicationSelection(selectingAll: drafts.filter { $0.id.map(duplicateIDs.contains) != true })
            : DraftPublicationSelection()
    }

    mutating func beginPublication(_ drafts: [GitLabDraftNote]) -> UUID? {
        guard isOpen, submissionID == nil, !drafts.isEmpty else { return nil }
        let id = UUID()
        submissionID = id
        publishing = drafts
        result = nil
        return id
    }

    mutating func finishPublication(_ id: UUID, with outcome: DraftPublicationResult) {
        guard submissionID == id else { return }
        submissionID = nil
        publishing = nil
        result = outcome
    }

    mutating func dismissResult() { result = nil }
    mutating func draftsChanged(_ drafts: [GitLabDraftNote]) { selection.reconcile(with: drafts) }
    mutating func clearSelection() { selection = DraftPublicationSelection() }
    mutating func reset() {
        clearSelection()
        submissionID = nil
        publishing = nil
        result = nil
    }
    mutating func close() { self = .init() }
}
