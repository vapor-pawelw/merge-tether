import Foundation

/// Keep the summary and the instructions tied to the same review decision.
struct ReviewTask {
    let instructions: String
    let timeline: ReviewTimelineContext
}

/// Only version references travel with a queued review. Comment bodies never enter the job history.
struct ReviewTimelineContext: Codable, Equatable, Sendable {
    /// A review request can identify the prior revision before admission reads the current head.
    var head: String?
    let comparisonHead: String?
    var comments: Comments?
    enum Focus: String, Codable, Sendable { case discussions, metadata, confirm }
    var focus: Focus? = nil

    func pinned(to current: String?) -> Self? {
        guard let current, !current.isEmpty, head == nil || head == current else { return nil }
        var result = self
        result.head = current
        return result
    }

    struct Comments: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable { case replyToYou, newThread, added, edited }

        struct Sample: Codable, Equatable, Sendable {
            let id: Int
            let revision: String
            let kind: Kind
        }

        enum Summary: Codable, Equatable, Sendable {
            case sinceReview(added: Int, edited: Int)
            case authorReplies(threads: Int, replies: Int)
        }

        let summary: Summary
        let samples: [Sample]

        /// The review worker only needs active notes from others. For the card, also remember
        /// the remaining hashes so reopening a discussion never counts as a new comment.
        static func additionalRevisions(in discussions: [GitLabMergeRequestDiscussion],
                                        active: [Int: String]) -> [Int: String]? {
            var additional: [Int: String] = [:]
            var seen = Set<Int>()
            for note in discussions.flatMap(\.notes) where note.system != true {
                guard let id = note.id, id > 0, seen.insert(id).inserted, (note.author?.id ?? 0) > 0,
                      note.body != nil else { return nil }
                if active[id] == nil { additional[id] = MergeRequestDiffDigest.noteRevision(note) }
            }
            return additional
        }

        init?(discussions: [GitLabMergeRequestDiscussion]?, reviewerID: Int,
              active: [Int: String]?, additional: [Int: String]?, replyIDs: Set<Int> = []) {
            guard let discussions else { return nil }
            // A reply can trigger a review even without a saved verdict. In that case the
            // monitor knows the replies, but cannot classify the rest of the discussion.
            guard let active, let additional else {
                guard !replyIDs.isEmpty else { return nil }
                let threads = discussions.map { $0.notes.filter { replyIDs.contains($0.id ?? 0) } }.filter { !$0.isEmpty }
                let replies = threads.flatMap { $0 }
                guard replies.count == replyIDs.count, Set(replies.compactMap(\.id)) == replyIDs else { return nil }
                summary = .authorReplies(threads: threads.count, replies: replies.count)
                samples = replies.sorted { ($0.id ?? 0) > ($1.id ?? 0) }.prefix(3).compactMap { note in
                    guard let id = note.id, note.system != true, note.body != nil,
                          let revision = MergeRequestDiffDigest.noteRevision(note) else { return nil }
                    return Sample(id: id, revision: revision, kind: .replyToYou)
                }
                return
            }
            var changed: [Sample] = []
            var edits = 0
            var seen = Set<Int>()
            for discussion in discussions {
                var previousAuthor: Int?
                let yourThread = discussion.reviewRoot?.author?.id == reviewerID
                for note in discussion.notes where note.system != true {
                    guard let id = note.id, id > 0, seen.insert(id).inserted, let author = note.author?.id,
                          author > 0, note.body != nil, let revision = MergeRequestDiffDigest.noteRevision(note) else { return nil }
                    defer { previousAuthor = author }
                    let prior = active[id] ?? additional[id]
                    guard prior != revision else { continue }
                    let kind: Kind
                    if prior != nil {
                        kind = .edited
                        edits += 1
                    } else if (yourThread || previousAuthor == reviewerID) && author != reviewerID {
                        kind = .replyToYou
                    } else if previousAuthor == nil && note.resolvable == true {
                        kind = .newThread
                    } else {
                        kind = .added
                    }
                    changed.append(.init(id: id, revision: revision, kind: kind))
                }
            }
            guard !changed.isEmpty else { return nil }
            summary = .sinceReview(added: changed.count - edits, edited: edits)
            samples = Array(changed.sorted {
                if ($0.kind == .replyToYou) != ($1.kind == .replyToYou) { return $0.kind == .replyToYou }
                return $0.id > $1.id
            }.prefix(3))
        }
    }
}

struct ReviewCommentPreview: Equatable, Sendable {
    let id: Int
    let author: String?
    let excerpt: String

    init?(_ note: GitLabMergeRequestDiscussion.Note) {
        guard note.system != true, let id = note.id, id > 0, let body = note.body,
              let excerpt = MergeRequestAttentionMonitor.ApprovalFindingBlock.excerpt(
                from: GlabService.redactWorkflowEvidence(body)) else { return nil }
        self.id = id
        author = note.author?.person.displayName.map { String($0.prefix(80)) }
        self.excerpt = excerpt.count > 240 ? String(excerpt.prefix(239)) + "…" : excerpt
    }
}

/// Captured from the worker's preflight reads, retained only while the process runs.
struct ActiveReviewScope: Equatable, Sendable {
    let head: String
    let sourceBranch: String
    let targetBranch: String
    let base: String?
    let approval: IncrementalReviewScope.ApprovalScope.PriorApproval?
    let previews: [ReviewCommentPreview]

    init?(request: GitLabMergeRequest, approval: IncrementalReviewScope.ApprovalScope.PriorApproval?,
          timeline: ReviewTimelineContext?,
          discussions: [GitLabMergeRequestDiscussion]?) {
        guard let sha = request.sha, !sha.isEmpty else { return nil }
        head = sha
        sourceBranch = request.sourceBranch
        targetBranch = request.targetBranch
        base = request.evidenceTarget?.base
        self.approval = approval
        guard timeline?.head == sha, let samples = timeline?.comments?.samples, let discussions else {
            previews = []
            return
        }
        let notes = Dictionary(grouping: discussions.flatMap(\.notes), by: \.id)
        previews = samples.prefix(3).compactMap { sample in
            guard let matches = notes[sample.id], matches.count == 1, let note = matches.first,
                  sample.revision == MergeRequestDiffDigest.noteRevision(note) else { return nil }
            return ReviewCommentPreview(note)
        }
    }
}
