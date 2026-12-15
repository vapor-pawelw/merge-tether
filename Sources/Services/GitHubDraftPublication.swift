import Foundation

extension GitHubProvider {
    typealias Transaction = GitHubDraftStore.Transaction
    typealias DraftEntry = GitHubDraftStore.Entry

    struct DiscussionSnapshot: Equatable {
        let all: String
        let active: String

        init(_ content: Conversation, state: GitHubDraftStore.State) throws {
            try self.init(content.discussions(generalReplies: state.generalReplies))
        }

        init(_ discussions: [ReviewDiscussion]) throws {
            guard let all = ReviewVerdict.fingerprint(discussions),
                  let active = ReviewVerdict.fingerprint(ReviewDiscussion.activeForReview(discussions)) else {
                throw CancellationError()
            }
            self.all = all
            self.active = active
        }
    }

    func publish(_ selection: [ReviewDraft], project: Int, iid: Int, host: String, expectedHead: String,
                 shouldProceed: @escaping Authorization) async throws {
        let store = try draftStore(project, iid, host)
        try await withDraftLock(store) {
            var state = try store.load()
            guard state.transaction == nil, !selection.isEmpty, shouldProceed(),
                  Set(selection.compactMap(\.id)).count == selection.count,
                  selection.allSatisfy({ $0.authorID == store.key.userID }) else { throw CancellationError() }
            let live = try await conversation(project, iid, host)
            let pending = try live.pending(state)
            let ids = Set(selection.compactMap(\.id))
            let selected = pending.entries.filter { ids.contains($0.id) }
            let parked = pending.entries.filter { !ids.contains($0.id) }
            guard let review = pending.review, live.isOpen, expectedHead == live.head,
                  review.commit?.oid == live.head, selected.count == selection.count,
                  selected.allSatisfy({ entry in
                      selection.contains { entry.matches($0, userID: store.key.userID, head: live.head, base: live.base) }
                  }), parked.allSatisfy({ $0.anchor?.restorable != false && live.canRemove($0) }) else { throw CancellationError() }
            let fingerprint = try DiscussionSnapshot(live, state: state)
            var transaction = Transaction(pull: live.pullID, review: review.id, head: live.head, base: live.base,
                target: live.target, selected: selected, parked: parked)
            state.transaction = transaction
            try store.save(state)
            do {
                var remaining = pending.entries
                for entry in parked {
                    let original = remaining
                    transaction.attempted.insert(entry.node)
                    let attempt = transaction
                    let snapshot = state
                    try await remove(entry, review: review, host: host, preflight: {
                        _ = try await self.checkedReview(store, transaction: attempt, remaining: original,
                                                         fingerprint: fingerprint, shouldProceed: shouldProceed)
                        var journal = snapshot
                        journal.transaction = attempt
                        journal.transaction?.deleting = entry.node
                        journal.transaction?.deleteStartedAt = .now
                        try store.save(journal)
                    }, shouldProceed: shouldProceed)
                    state.transaction = transaction
                    try store.save(state)
                    remaining.removeAll { $0.node == entry.node }
                }
                // Submission affects every pending comment, including ones created in the
                // web UI. The last read must match exactly, with no extra body or thread.
                let submitting = transaction
                let journal = state
                let result = try await mutate("submitPullRequestReview",
                    input: ["pullRequestReviewId": review.id, "event": "COMMENT",
                            "body": selected.first(where: \.summary)?.body ?? ""],
                    host: host, returning: "record:pullRequestReview { id state }", preflight: {
                        _ = try await self.checkedReview(store, transaction: submitting, remaining: selected,
                                                         fingerprint: fingerprint, shouldProceed: shouldProceed)
                        var sending = journal
                        sending.transaction?.submissionStartedAt = .now
                        try store.save(sending)
                    }, shouldProceed: shouldProceed)
                guard result?.id == review.id, result?.state == "COMMENTED" else {
                    throw CodeHostError.decoding("GitHub did not confirm review submission")
                }
            } catch {
                // Even cancellation or an ambiguous submission must put private comments
                // back. A stopped process resumes this exact restore-only path on startup.
                try? await Task { @MainActor in try await self.restoreLocked(store) }.value
                throw error
            }
            try await Task { @MainActor in try await self.restoreLocked(store) }.value
        }
    }

    private func checkedReview(_ store: GitHubDraftStore, transaction: Transaction, remaining: [DraftEntry],
                               fingerprint: DiscussionSnapshot, shouldProceed: Authorization) async throws -> Review {
        let key = store.key
        guard shouldProceed(), service.authenticatedUserID == key.userID else { throw CancellationError() }
        let live = try await conversation(key.projectID, key.iid, key.host)
        let state = try store.load()
        let current = try live.pending(state)
        guard live.pullID == transaction.pull, live.head == transaction.head, live.isOpen,
              live.base == transaction.base, live.target == transaction.target,
              let review = current.review, review.id == transaction.review, review.commit?.oid == live.head,
              current.entries == remaining,
              current.entries.allSatisfy({ !transaction.parked.contains($0) || live.canRemove($0) }),
              zip(current.entries, remaining).allSatisfy({ $0.matchesContent($1) }),
              try DiscussionSnapshot(live, state: state) == fingerprint,
              shouldProceed() else { throw CancellationError() }
        return review
    }

    func recover(_ store: GitHubDraftStore) async throws {
        try await withDraftLock(store) { try await self.restoreLocked(store) }
    }

    var draftRecoveryDirectory: URL? { service.githubState.draftDirectory }

    func recoverPendingDrafts() async throws {
        guard let user = service.authenticatedUserID, let host = service.resolvedHost else { return }
        let scan = try GitHubDraftStore.unfinished(in: service.githubState.draftDirectory, host: host, userID: user)
        var failure: Error? = scan.unreadable ? CocoaError(.fileReadCorruptFile) : nil
        for store in scan.stores where !draftLocked(store) {
            do { try await recover(store) }
            catch { failure = error }
        }
        if let failure { throw failure }
    }

    private func restoreLocked(_ store: GitHubDraftStore) async throws {
        var state = try store.load()
        guard var transaction = state.transaction else { return }
        let key = store.key
        let revision = service.accountRevision
        let authorized: Authorization = {
            !Task.isCancelled && self.service.accountRevision == revision &&
                self.service.authenticatedUserID == key.userID && self.service.resolvedHost == key.host
        }
        guard authorized() else { throw CodeHostError.notAuthenticated }
        for entry in transaction.parked where transaction.attempted.contains(entry.node) {
            let live = try await conversation(key.projectID, key.iid, key.host)
            guard authorized(), live.pullID == transaction.pull else { throw CancellationError() }
            let pending = try live.pending(state)
            if transaction.mayBeInFlight(transaction.submissionStartedAt), pending.review?.id == transaction.review {
                throw CodeHostError.decoding("Waiting for GitHub to finish the previous review submission")
            }
            if transaction.restoring == nil, let original = pending.entries.first(where: { $0.node == entry.node }) {
                // The original still exists. Do not overwrite any edits made outside the app.
                if transaction.deleting == entry.node, transaction.mayBeInFlight(transaction.deleteStartedAt) {
                    throw CodeHostError.decoding("Waiting for the previous GitHub request to settle")
                }
                guard original.matchesContent(entry) else { throw CodeHostError.decoding("The original GitHub draft was edited") }
            } else {
                guard live.isOpen, live.head == transaction.head, live.base == transaction.base,
                      live.target == transaction.target,
                      transaction.restoring == nil || transaction.restoring == entry.node else {
                    throw CodeHostError.decoding("GitHub draft recovery needs the original revision")
                }
                if transaction.restoring == nil {
                    transaction.restoring = entry.node
                    transaction.restoreToken = UUID()
                    transaction.priorNodes = Set(pending.entries.map(\.node))
                    state.transaction = transaction
                    try store.save(state)
                }
                guard let token = transaction.restoreToken else { throw CocoaError(.fileReadCorruptFile) }
                let provisional = entry.provisional(token: token)
                let node: String
                if let replacement = transaction.replacements[entry.node] {
                    node = replacement
                } else {
                    // A crash between a successful mutation and the local mapping
                    // must not duplicate the add or bind proof to unrelated text.
                    let candidates = pending.entries.filter { candidate in
                        !transaction.priorNodes.contains(candidate.node) && candidate.body.utf8.elementsEqual(provisional.body.utf8)
                    }
                    guard candidates.count <= 1 else { throw CodeHostError.decoding("Ambiguous GitHub draft restoration") }
                    if let recovered = candidates.first {
                        node = recovered.node
                    } else {
                        guard !transaction.mayBeInFlight(transaction.addStartedAt) else {
                            throw CodeHostError.decoding("Waiting for GitHub to finish restoring a private comment")
                        }
                        let snapshot = state
                        node = try await add(provisional, to: pending.review, live: live, store: store, host: key.host,
                            beforeAdd: {
                                var adding = snapshot
                                adding.transaction?.addStartedAt = .now
                                try store.save(adding)
                            }, shouldProceed: authorized)
                    }
                    guard authorized(), !transaction.priorNodes.contains(node) else { throw CancellationError() }
                    transaction.addStartedAt = nil
                    transaction.replacements[entry.node] = node
                    state.transaction = transaction
                    state.aliases[node] = entry.id
                    if entry.summary { state.generalReplies[node] = entry.replyTo }
                    try store.save(state)
                }
                let current = try await conversation(key.projectID, key.iid, key.host)
                let view = try current.pending(state)
                guard authorized(), current.pullID == transaction.pull, current.head == transaction.head,
                      current.base == transaction.base, current.target == transaction.target, let review = view.review,
                      let restored = view.entries.first(where: { $0.node == node }), restored.id == entry.id else {
                    throw CodeHostError.decoding("GitHub draft restoration is unconfirmed")
                }
                if restored.matchesContent(provisional) {
                    let snapshot = state
                    try await changeBody(restored, to: entry.body, reviewID: review.id, host: key.host, preflight: {
                        let latest = try await self.conversation(key.projectID, key.iid, key.host)
                        let remote = try latest.pending(snapshot)
                        guard latest.pullID == current.pullID, latest.head == current.head, latest.base == current.base,
                              latest.target == current.target, remote.review?.id == review.id,
                              let candidate = remote.entries.first(where: { $0.node == node }),
                              candidate.id == entry.id, candidate.matchesContent(provisional) else { throw CancellationError() }
                    }, shouldProceed: authorized)
                    let after = try await conversation(key.projectID, key.iid, key.host)
                    guard after.pullID == transaction.pull, after.head == transaction.head,
                          let final = try after.pending(state).entries.first(where: { $0.node == node }),
                          final.id == entry.id, final.matchesContent(entry), authorized() else {
                        throw CodeHostError.decoding("Could not verify restored GitHub draft")
                    }
                } else if !restored.matchesContent(entry) {
                    throw CodeHostError.decoding("The restored GitHub draft was edited")
                }
                if entry.node != node {
                    state.aliases[entry.node] = nil
                    state.generalReplies[entry.node] = nil
                }
            }
            if transaction.deleting == entry.node {
                transaction.deleting = nil
                transaction.deleteStartedAt = nil
            }
            transaction.attempted.remove(entry.node)
            transaction.restoring = nil
            transaction.restoreToken = nil
            transaction.priorNodes = []
            state.transaction = transaction
            try store.save(state)
        }
        guard transaction.attempted.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        state.transaction = nil
        try store.save(state)
    }
}
