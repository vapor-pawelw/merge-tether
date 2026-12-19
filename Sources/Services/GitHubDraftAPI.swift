import Foundation

extension CodeHostService {
    func discardEmptyGitHubReview(_ review: GitHubEmptyReview, shouldProceed: @escaping CodeHostAuthorization) async throws {
        guard let github = api as? GitHubProvider else { throw CancellationError() }
        try await github.discardEmptyReview(review, shouldProceed: shouldProceed)
    }
}

extension GitHubProvider {
    struct Mutation: Decodable {
        struct Result: Decodable {
            struct Record: Decodable {
                let id: String
                let state: String?
                let body: String?
                let comments: Comments?
                struct Comments: Decodable { let nodes: [Comment.Reference] }
            }
            let clientMutationId: String
            let record: Record?
        }
        let operation: Result
    }

    /// The operation name and return fields are constants in the adapter. All inputs,
    /// including paths, IDs and Markdown, are JSON variables.
    @discardableResult
    func mutate(_ name: String, input: [String: Any], host: String, returning: String = "",
                preflight: (@MainActor () async throws -> Void)? = nil,
                beforeWrite: @MainActor () throws -> Void = {},
                shouldProceed: @escaping Authorization) async throws -> Mutation.Result.Record? {
        let type = name.prefix(1).uppercased() + name.dropFirst() + "Input"
        let operation = """
            mutation Change($input:\(type)!) {
              operation: \(name)(input:$input) { clientMutationId \(returning) }
            }
            """
        let identifier = UUID().uuidString
        var variables = input
        variables["clientMutationId"] = identifier
        let result = try await write("graphql", host: host,
            body: ["query": operation, "variables": ["input": variables]], preflight: preflight,
            beforeWrite: beforeWrite, shouldProceed: shouldProceed)
        let mutation: Mutation = try graphValue(result)
        guard mutation.operation.clientMutationId == identifier else { throw CodeHostError.decoding("Unconfirmed GitHub mutation") }
        return mutation.operation.record
    }

    /// Only the Mac confirmation can request this operation. Deleting a review
    /// deletes all its comments, so recheck the complete conversation after auth.
    fileprivate func discardEmptyReview(_ expected: GitHubEmptyReview, shouldProceed: @escaping Authorization) async throws {
        let id = expected.requestID
        let store = try draftStore(id.projectID, id.iid, expected.host)
        let current: Authorization = {
            self.service.accountRevision == expected.accountRevision && self.service.resolvedHost == expected.host
                && self.service.authenticatedUserID == expected.userID && shouldProceed()
        }
        try await withDraftLock(store) {
            guard current(), try store.load().transaction == nil else { throw CancellationError() }
            let record = try await mutate("deletePullRequestReview",
                input: ["pullRequestReviewId": expected.reviewID], host: expected.host,
                returning: "record:pullRequestReview { id }", preflight: {
                    let live = try await conversation(id.projectID, id.iid, expected.host)
                    let state = try store.load()
                    let pending = try live.pending(state)
                    guard current(), state.transaction == nil, live.isOpen, live.pullID == expected.pullID,
                          live.head == expected.head, live.base == expected.base, live.target == expected.target,
                          pending.entries.isEmpty, let review = pending.review, review.id == expected.reviewID,
                          review.updatedAt == expected.updatedAt else { throw CancellationError() }
                }, shouldProceed: current)
            guard record?.id == expected.reviewID else { throw CodeHostError.decoding("GitHub did not confirm review deletion") }
        }
    }

    func drafts(_ project: Int, _ iid: Int, _ host: String, _ user: Int) async throws -> [ReviewDraft] {
        let revision = service.accountRevision
        let store = try draftStore(project, iid, host)
        guard store.key.userID == user, !draftLocked(store) else { throw CancellationError() }
        if try store.load().transaction != nil { try await recover(store) }

        func read() async throws -> [ReviewDraft] {
            try Task.checkCancellation()
            guard service.accountRevision == revision, !draftLocked(store) else { throw CancellationError() }
            let live = try await conversation(project, iid, host)
            let state = try store.load()
            guard service.accountRevision == revision, state.transaction == nil, !draftLocked(store) else {
                throw CancellationError()
            }
            return try live.pending(state).entries.map { $0.draft(userID: user, head: live.head, base: live.base) }
        }

        do {
            return try await read()
        } catch PendingDraftError.missingReview, PendingDraftError.incompleteCommentList {
            // A review can change between the review and thread pages. Re-read the complete snapshot once.
            return try await read()
        }
    }

    func createDraft(_ proposal: ReadOnlyReviewResult.Draft, projectID: Int, iid: Int, host: String,
                     user: Int, expectedHead: String?, shouldProceed: @escaping Authorization) async throws -> ReviewDraft {
        let store = try draftStore(projectID, iid, host)
        return try await withDraftLock(store) {
            var state = try store.load()
            guard state.transaction == nil, user == store.key.userID, proposal.isValid, shouldProceed() else {
                throw CancellationError()
            }
            let live = try await conversation(projectID, iid, host)
            guard live.isOpen, expectedHead == nil || live.head == expectedHead else { throw CancellationError() }
            let before = try live.pending(state)
            let inlineReply = proposal.discussionID.map { id in
                live.threads.contains { $0.id == id && !$0.isResolved && $0.comments.nodes.contains { $0.state == "SUBMITTED" } }
            } == true
            if let id = proposal.discussionID, !inlineReply {
                guard live.comments.contains(where: { $0.id == id }) || live.reviews.contains(where: { $0.id == id && $0.state != "PENDING" })
                else { throw CancellationError() }
            }
            let summary = proposal.path == nil && !inlineReply
            guard !summary || before.review?.body.isEmpty != false else {
                throw CodeHostError.decoding("A GitHub pending review already has a summary")
            }
            let anchor: GitHubDraftStore.Anchor? = proposal.path.map {
                .init(path: $0, side: "RIGHT", line: proposal.line, startSide: nil,
                      startLine: nil, subject: "LINE", outdated: false)
            }
            let entry = GitHubDraftStore.Entry(id: 0, node: "", body: proposal.body, anchor: anchor,
                                              replyTo: proposal.discussionID, summary: summary)
            let node = try await add(entry, to: before.review, live: live, store: store, host: host, shouldProceed: shouldProceed)
            if summary {
                state.generalReplies[node] = entry.replyTo
                state.aliases[node] = nil
                try store.save(state)
            }
            let after = try await conversation(projectID, iid, host)
            guard live.head == after.head, live.pullID == after.pullID, live.base == after.base, live.target == after.target,
                  let saved = try after.pending(state).entries.first(where: { $0.node == node }),
                  saved.matchesContent(entry) else { throw CodeHostError.decoding("GitHub draft was not confirmed") }
            return saved.draft(userID: user, head: after.head, base: after.base)
        }
    }

    /// Use a specific pending review, never a public single-comment review.
    func add(_ entry: GitHubDraftStore.Entry, to review: Review?, live: Conversation, store: GitHubDraftStore, host: String,
             beforeAdd: (@MainActor () throws -> Void)? = nil,
             shouldProceed: @escaping Authorization) async throws -> String {
        let key = store.key
        let verify: @MainActor (String?) async throws -> Void = { expectedID in
            let latest = try await self.conversation(key.projectID, key.iid, host)
            let current = try latest.pending(store.load())
            guard latest.pullID == live.pullID, latest.isOpen, latest.head == live.head,
                  latest.base == live.base, latest.target == live.target, self.service.authenticatedUserID == key.userID,
                  current.review?.id == expectedID, !entry.summary || current.review?.body.isEmpty != false,
                  shouldProceed() else { throw CancellationError() }
        }
        let reviewID: String
        if let review {
            guard review.state == "PENDING", review.author?.databaseId == service.authenticatedUserID,
                  review.commit?.oid == live.head else {
                throw CodeHostError.notAuthenticated
            }
            reviewID = review.id
        } else {
            var input: [String: Any] = ["pullRequestId": live.pullID, "commitOID": live.head]
            if entry.summary { input["body"] = entry.body }
            let result = try await mutate("addPullRequestReview", input: input, host: host,
                returning: "record:pullRequestReview { id state body }", preflight: {
                    try await verify(nil)
                    if entry.summary { try beforeAdd?() }
                }, shouldProceed: shouldProceed)
            guard let result, result.state == "PENDING", !result.id.isEmpty else {
                throw CodeHostError.decoding("GitHub did not create a pending review")
            }
            reviewID = result.id
            if entry.summary { return reviewID }
        }
        let preflight: @MainActor () async throws -> Void = {
            try await verify(reviewID)
            try beforeAdd?()
        }
        if entry.summary {
            guard review?.body.isEmpty == true else { throw CancellationError() }
            try await changeBody(entry, to: entry.body, reviewID: reviewID, host: host, preflight: preflight, shouldProceed: shouldProceed)
            return reviewID
        }
        var input: [String: Any] = ["pullRequestReviewId": reviewID, "body": entry.body]
        if let threadID = entry.replyTo {
            guard live.threads.contains(where: { $0.id == threadID }) else { throw CancellationError() }
            input["pullRequestReviewThreadId"] = threadID
            let result = try await mutate("addPullRequestReviewThreadReply", input: input, host: host,
                returning: "record:comment { id state body }", preflight: preflight, shouldProceed: shouldProceed)
            guard let result, result.state == "PENDING", result.body == entry.body else {
                throw CodeHostError.decoding("GitHub did not confirm a private reply")
            }
            return result.id
        }
        guard let anchor = entry.anchor, anchor.restorable else { throw CancellationError() }
        input["path"] = anchor.path
        input["subjectType"] = anchor.subject
        if anchor.subject == "LINE" {
            input["line"] = anchor.line
            input["side"] = anchor.side
            input["startLine"] = anchor.startLine
            if anchor.startLine != nil { input["startSide"] = anchor.startSide }
        }
        let result = try await mutate("addPullRequestReviewThread", input: input, host: host,
            returning: "record:thread { id comments(first:1) { nodes { id } } }", preflight: preflight, shouldProceed: shouldProceed)
        guard let id = result?.comments?.nodes.first?.id, !id.isEmpty else {
            throw CodeHostError.decoding("GitHub did not confirm a private review thread")
        }
        return id
    }

    func changeBody(_ entry: GitHubDraftStore.Entry, to body: String, reviewID: String, host: String,
                    preflight: (@MainActor () async throws -> Void)? = nil,
                    shouldProceed: @escaping Authorization) async throws {
        if entry.summary {
            let result = try await mutate("updatePullRequestReview", input: ["pullRequestReviewId": reviewID, "body": body],
                host: host, returning: "record:pullRequestReview { id state body }", preflight: preflight, shouldProceed: shouldProceed)
            guard result?.id == reviewID, result?.state == "PENDING", result?.body == body else {
                throw CodeHostError.decoding("Could not confirm GitHub review update")
            }
        } else {
            let result = try await mutate("updatePullRequestReviewComment",
                input: ["pullRequestReviewCommentId": entry.node, "body": body],
                host: host, returning: "record:pullRequestReviewComment { id state body }", preflight: preflight, shouldProceed: shouldProceed)
            guard result?.id == entry.node, result?.state == "PENDING", result?.body == body else {
                throw CodeHostError.decoding("Could not confirm GitHub draft update")
            }
        }
    }

    func remove(_ entry: GitHubDraftStore.Entry, review: Review, host: String,
                preflight: (@MainActor () async throws -> Void)? = nil,
                shouldProceed: @escaping Authorization) async throws {
        if entry.summary {
            try await changeBody(entry, to: "", reviewID: review.id, host: host, preflight: preflight, shouldProceed: shouldProceed)
        } else {
            try await mutate("deletePullRequestReviewComment", input: ["id": entry.node], host: host, preflight: preflight,
                             shouldProceed: shouldProceed)
        }
    }

    func editDraft(_ expected: ReviewDraft, body: String?, project: Int, iid: Int, host: String,
                   shouldProceed: @escaping Authorization) async throws {
        let store = try draftStore(project, iid, host)
        try await withDraftLock(store) {
            var state = try store.load()
            guard state.transaction == nil, shouldProceed(), store.key.userID == expected.authorID else { throw CancellationError() }
            let live = try await conversation(project, iid, host)
            let pending = try live.pending(state)
            guard let review = pending.review, let entry = pending.entries.first(where: { $0.id == expected.id }),
                  entry.matches(expected, userID: store.key.userID, head: live.head, base: live.base) else {
                throw CancellationError()
            }
            let captured = state
            let stillCurrent: @MainActor () async throws -> Void = {
                let latest = try await conversation(project, iid, host)
                let remote = try latest.pending(captured)
                guard latest.pullID == live.pullID, latest.head == live.head, latest.base == live.base,
                      latest.target == live.target, remote.review?.id == review.id,
                      let current = remote.entries.first(where: { $0.node == entry.node }),
                      current.matchesContent(entry), body != nil || latest.canRemove(current)
                else { throw CancellationError() }
            }
            if let body {
                try await changeBody(entry, to: body, reviewID: review.id, host: host,
                                     preflight: stillCurrent, shouldProceed: shouldProceed)
            } else {
                try await remove(entry, review: review, host: host, preflight: stillCurrent, shouldProceed: shouldProceed)
            }
            let updated = try await conversation(project, iid, host)
            let remaining = try updated.pending(state).entries
            guard live.pullID == updated.pullID, updated.head == live.head,
                  remaining.first(where: { $0.node == entry.node })?.body == body else {
                throw CodeHostError.decoding("Could not confirm GitHub draft edit")
            }
            if body == nil {
                state.aliases[entry.node] = nil
                state.generalReplies[entry.node] = nil
                try store.save(state)
            }
        }
    }
}
