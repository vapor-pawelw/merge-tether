import Foundation

extension GitHubProvider {
    struct Comment: Decodable, Sendable {
        struct Reference: Decodable, Sendable { let id: String }
        struct Revision: Decodable, Sendable { let oid: String }
        let id: String
        let fullDatabaseId: NumericID
        let author: Actor?
        let body: String
        let createdAt: String
        let updatedAt: String
        let state: String?
        let replyTo: Reference?
        let pullRequestReview: Reference?
        let commit: Revision?
        let originalCommit: Revision?

        func note(kind: GitHubCommentKind, thread: Thread? = nil) throws -> ReviewDiscussion.Note {
            guard let noteID = kind.noteID(fullDatabaseId.value) else { throw CodeHostError.decoding("Invalid GitHub comment identity") }
            // The thread root owns the anchor. A reply is identified by its thread,
            // just like its private draft and the stored publication proof.
            let position = replyTo == nil
                ? thread?.position(head: originalCommit?.oid ?? commit?.oid, base: nil) : nil
            return .init(id: noteID, author: author?.workflowUser, system: false, resolvable: thread != nil,
                resolved: thread?.isResolved, resolvedBy: thread?.resolvedBy?.workflowUser,
                body: body, createdAt: createdAt, updatedAt: updatedAt, position: position)
        }
    }

    struct Thread: Decodable, Sendable {
        let id: String
        let isResolved: Bool
        let resolvedBy: Actor?
        let viewerCanResolve: Bool
        let isOutdated: Bool
        let path: String
        let subjectType: String
        let diffSide: String
        let line: Int?
        let originalLine: Int?
        let startDiffSide: String?
        let startLine: Int?
        let originalStartLine: Int?
        var comments: Connection<Comment>

        func position(head: String?, base: String?) -> ReviewDraft.Position {
            let number = line ?? originalLine
            return .init(newPath: path, newLine: diffSide == "RIGHT" ? number : nil,
                         oldPath: path, oldLine: diffSide == "LEFT" ? number : nil,
                         baseSHA: base, headSHA: head, positionType: subjectType == "FILE" ? "file" : "text",
                         startLine: startLine ?? originalStartLine,
                         startSide: (startLine ?? originalStartLine) == nil ? nil : startDiffSide)
        }
    }

    struct Review: Decodable, Sendable {
        struct Count: Decodable, Sendable { let totalCount: Int }
        let id: String
        let fullDatabaseId: NumericID
        let author: Actor?
        let state: String
        let body: String
        let submittedAt: String?
        let updatedAt: String
        let commit: Comment.Revision?
        let comments: Count
    }

    struct Dismissal: Decodable, Sendable {
        let review: Comment.Reference?
        let previousReviewState: String
        let actor: Actor?
        let createdAt: String
    }

    struct Conversation: Sendable {
        let pullID: String
        let head: String
        let base: String
        let target: String
        let isOpen: Bool
        let comments: [Comment]
        let reviews: [Review]
        let threads: [Thread]
        let dismissals: [String: Dismissal]

        func discussions(generalReplies: [String: String] = [:]) throws -> [ReviewDiscussion] {
            var results: [ReviewDiscussion] = try comments.map {
                .init(id: $0.id, notes: [try $0.note(kind: .issue)])
            }
            // Approval events are independent of a review's optional Markdown. A dismissal
            // by another actor (including automatic invalidation) preserves the review boundary.
            for review in reviews {
                let dismissal = dismissals[review.id]
                guard review.state == "APPROVED" ||
                    (review.state == "DISMISSED" && dismissal?.previousReviewState == "APPROVED"),
                    let author = review.author, let authorID = author.databaseId, authorID > 0,
                    let id = GitHubCommentKind.review.noteID(review.fullDatabaseId.value) else { continue }
                let withdrawn = dismissal?.actor?.databaseId == authorID
                let event = ReviewDiscussion.Note(id: id & ~3, author: author.workflowUser,
                    system: true, resolvable: false, resolved: nil, resolvedBy: nil,
                    createdAt: withdrawn ? dismissal?.createdAt : review.submittedAt, updatedAt: review.updatedAt,
                    approval: withdrawn ? .withdrawn : .approved)
                results.append(.init(id: "approval-\(review.id)", notes: [event]))
            }
            var replies: [(String, ReviewDiscussion.Note)] = []
            for review in reviews where review.state != "PENDING" && !review.body.isEmpty {
                guard let id = GitHubCommentKind.review.noteID(review.fullDatabaseId.value) else {
                    throw CodeHostError.decoding("Invalid GitHub review ID")
                }
                let note = ReviewDiscussion.Note(id: id, author: review.author?.workflowUser,
                    system: false, resolvable: false, resolved: nil, resolvedBy: nil, body: review.body,
                    createdAt: review.submittedAt, updatedAt: review.updatedAt)
                if let original = generalReplies[review.id] { replies.append((original, note)) }
                else { results.append(.init(id: review.id, notes: [note])) }
            }
            for thread in threads {
                let notes = try thread.comments.nodes.filter { $0.state == "SUBMITTED" }.map {
                    try $0.note(kind: .inline, thread: thread)
                }
                if !notes.isEmpty { results.append(.init(id: thread.id, notes: notes)) }
            }
            for (original, reply) in replies {
                if let index = results.firstIndex(where: { $0.id == original }) {
                    results[index] = .init(id: original, notes: results[index].notes + [reply])
                } else {
                    results.append(.init(id: "review-\(reply.id ?? 0)", notes: [reply]))
                }
            }
            let ids = results.flatMap(\.notes).compactMap(\.id)
            guard Set(ids).count == ids.count else { throw CodeHostError.decoding("Duplicate GitHub comment") }
            return results.sorted {
                ($0.notes.first?.createdAt ?? "", $0.id ?? "") < ($1.notes.first?.createdAt ?? "", $1.id ?? "")
            }
        }
    }

    static let reviewFields = """
        id fullDatabaseId author { \(actorFields) } body state submittedAt updatedAt commit { oid } comments { totalCount }
        """
    static let commentFields = """
        id fullDatabaseId author { \(actorFields) } body createdAt updatedAt
        """
    static let inlineFields = """
        \(commentFields) state replyTo { id } pullRequestReview { id } commit { oid } originalCommit { oid }
        """
    static let threadFields = """
        id isResolved resolvedBy { databaseId login name avatarUrl } viewerCanResolve isOutdated
        path subjectType diffSide line originalLine startDiffSide startLine originalStartLine
        comments(first:50) { totalCount pageInfo { hasNextPage endCursor } nodes { \(inlineFields) } }
        """

    struct ConversationPage: Decodable {
        let id: String
        let state: String
        let headRefOid: String
        let baseRefOid: String
        let baseRefName: String
        let comments: Connection<Comment>?
        let reviews: Connection<Review>?
        let reviewThreads: Connection<Thread>?
    }

    /// The common case is a single request. Continue each cursor independently for large
    /// conversations and refuse to combine pages from different revisions.
    func conversation(_ projectID: Int, _ iid: Int, _ host: String,
                      includePublishedContext: Bool = true) async throws -> Conversation {
        let identity = "id state headRefOid baseRefOid baseRefName"
        let issueComments = includePublishedContext
            ? "comments(first:100) { totalCount pageInfo { hasNextPage endCursor } nodes { \(Self.commentFields) } }" : ""
        let reviewFilter = includePublishedContext ? "" : ", states:[PENDING]"
        let fields = """
            \(identity)
            \(issueComments)
            reviews(first:100\(reviewFilter)) { totalCount pageInfo { hasNextPage endCursor } nodes { \(Self.reviewFields) } }
            reviewThreads(first:50) { totalCount pageInfo { hasNextPage endCursor } nodes { \(Self.threadFields) } }
            """
        let start: ConversationPage = try await readPull(projectID, iid, host, fields: fields,
            diagnosticLabel: includePublishedContext ? "PR conversation" : "PR pending review and threads")
        guard !start.id.isEmpty, CodeHostService.isFullGitSHA(start.headRefOid), CodeHostService.isFullGitSHA(start.baseRefOid)
        else { throw ReadValidation.invalidConversationRevision.error }
        func collect<T>(_ key: KeyPath<ConversationPage, Connection<T>?>, _ name: String, _ node: String,
                        label: String, filter: String = "") async throws -> [T] {
            try await pages(reporting: includePublishedContext ? nil : CountMismatch.Field(rawValue: name)) { cursor in
                var result = start
                if let cursor {
                    let selection = """
                        \(identity) \(name)(first:50, after:$cursor\(filter)) {
                          totalCount pageInfo { hasNextPage endCursor } nodes { \(node) }
                        }
                        """
                    result = try await readPull(projectID, iid, host, fields: selection, cursor: cursor, paged: true,
                                                diagnosticLabel: label)
                }
                guard result.id == start.id, result.state == start.state, result.headRefOid == start.headRefOid,
                      result.baseRefOid == start.baseRefOid, result.baseRefName == start.baseRefName,
                      let page = result[keyPath: key] else { throw ReadValidation.conversationChanged.error }
                return page
            }
        }
        let comments = includePublishedContext
            ? try await collect(\.comments, "comments", Self.commentFields, label: "PR conversation comments page") : []
        let reviews = try await collect(\.reviews, "reviews", Self.reviewFields,
            label: includePublishedContext ? "PR conversation reviews page" : "PR pending reviews page", filter: reviewFilter)
        var threads = try await collect(\.reviewThreads, "reviewThreads", Self.threadFields, label: "PR review threads page")
        let threadField: CountMismatch.Field? = includePublishedContext ? nil : .threadComments
        for index in threads.indices where threads[index].comments.pageInfo.hasNextPage {
            let thread = threads[index]
            let all = try await pages(reporting: threadField) { cursor in
                guard let cursor else { return thread.comments }
                return try await self.threadPage(thread.id, pullID: start.id, head: start.headRefOid, host: host, cursor: cursor)
            }
            threads[index].comments = .init(nodes: all, pageInfo: .init(hasNextPage: false, endCursor: nil), totalCount: all.count)
        }
        guard Set(threads.map(\.id)).count == threads.count, Set(reviews.map(\.id)).count == reviews.count,
              Set(comments.map(\.id)).count == comments.count else { throw ReadValidation.duplicateConversationData.error }
        for thread in threads {
            let all = try thread.comments.complete(reporting: threadField)
            guard all.allSatisfy({ $0.state == "PENDING" || $0.state == "SUBMITTED" }) else {
                throw ReadValidation.unknownCommentState.error
            }
        }
        var dismissals: [String: Dismissal] = [:]
        if includePublishedContext, reviews.contains(where: { $0.state == "DISMISSED" }) {
            struct Timeline: Decodable {
                let id: String
                let headRefOid: String
                let timelineItems: Connection<Dismissal>
            }
            let events: [Dismissal] = try await pages { cursor in
                let timeline: Timeline = try await readPull(projectID, iid, host, fields: """
                    id headRefOid
                    timelineItems(itemTypes:[REVIEW_DISMISSED_EVENT], first:100, after:$cursor) {
                      totalCount pageInfo { hasNextPage endCursor }
                      nodes { ... on ReviewDismissedEvent {
                        review { id } previousReviewState actor { \(Self.actorFields) } createdAt
                      } }
                    }
                    """, cursor: cursor, paged: true, diagnosticLabel: "PR review dismissals")
                guard timeline.id == start.id, timeline.headRefOid == start.headRefOid else { throw CancellationError() }
                return timeline.timelineItems
            }
            for event in events {
                if let id = event.review?.id { dismissals[id] = event }
            }
        }
        return .init(pullID: start.id, head: start.headRefOid, base: start.baseRefOid, target: start.baseRefName,
                     isOpen: start.state == "OPEN", comments: comments, reviews: reviews, threads: threads, dismissals: dismissals)
    }

    private func threadPage(_ id: String, pullID: String, head: String, host: String, cursor: String) async throws -> Connection<Comment> {
        struct Response: Decodable {
            struct Detail: Decodable {
                struct Pull: Decodable { let id: String; let headRefOid: String }
                let id: String
                let pullRequest: Pull
                let comments: Connection<Comment>
            }
            let viewer: Viewer
            let node: Detail
        }
        let operation = """
            query ThreadComments($id:ID!, $cursor:String) {
              viewer { databaseId login }
              node(id:$id) { ... on PullRequestReviewThread {
                id pullRequest { id headRefOid }
                comments(first:100, after:$cursor) { totalCount pageInfo { hasNextPage endCursor } nodes { \(Self.inlineFields) } }
              } }
            }
            """
        let result: Response = try await query(operation, host: host, fields: ["id": id], cursor: cursor,
                                               diagnosticLabel: "PR thread comments page")
        try validateViewer(result.viewer)
        guard result.node.id == id, result.node.pullRequest.id == pullID, result.node.pullRequest.headRefOid == head else {
            throw CancellationError()
        }
        return result.node.comments
    }

    func discussions(_ projectID: Int, _ iid: Int, _ host: String) async throws -> [ReviewDiscussion] {
        let content = try await conversation(projectID, iid, host)
        return try content.discussions(generalReplies: draftStore(projectID, iid, host).load().generalReplies)
    }

    func resolveThread(_ id: String, projectID: Int, iid: Int, host: String,
                       shouldProceed: @escaping Authorization) async throws -> ReviewDiscussion {
        func digest(_ snapshot: Conversation) throws -> DiscussionStateDigest {
            guard let thread = snapshot.threads.first(where: { $0.id == id }), thread.viewerCanResolve, !thread.isResolved,
                  !thread.comments.nodes.contains(where: { $0.state == "PENDING" }),
                  let discussion = try snapshot.discussions().first(where: { $0.id == id }),
                  let digest = ManualDiscussionResolution.discussionStateDigest([discussion]) else { throw CancellationError() }
            return digest
        }
        let before = try await conversation(projectID, iid, host)
        let expected = try digest(before)
        _ = try await mutate("resolveReviewThread", input: ["threadId": id], host: host, preflight: {
            let latest = try await conversation(projectID, iid, host)
            guard latest.pullID == before.pullID, latest.head == before.head, latest.base == before.base,
                  latest.target == before.target, latest.isOpen == before.isOpen, try digest(latest) == expected
            else { throw CancellationError() }
        }, shouldProceed: shouldProceed)
        guard let result = try await discussions(projectID, iid, host).first(where: { $0.id == id }),
              result.isResolvedForReview else { throw CodeHostError.decoding("Could not confirm GitHub discussion resolution") }
        return result
    }
}
