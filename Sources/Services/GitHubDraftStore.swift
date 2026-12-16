import Darwin
import Foundation

/// A pending review can only be submitted as a unit. Store the complete private data
/// before temporarily removing any comment. Recovery can restore, never submit.
struct GitHubDraftStore: Sendable {
    struct Key: Codable, Hashable, Sendable {
        let host: String
        let userID: Int
        let projectID: Int
        let iid: Int
    }

    struct Anchor: Codable, Equatable, Sendable {
        let path: String
        let side: String
        let line: Int?
        let startSide: String?
        let startLine: Int?
        let subject: String
        let outdated: Bool

        var restorable: Bool {
            guard !outdated, !path.isEmpty else { return false }
            if subject == "FILE" { return true }
            let sides = ["LEFT", "RIGHT"]
            guard subject == "LINE", (line ?? 0) > 0, sides.contains(side) else { return false }
            guard let startLine else { return startSide == nil }
            return startLine > 0 && sides.contains(startSide ?? "")
        }
    }

    struct Entry: Codable, Equatable, Sendable {
        let id: Int
        let node: String
        let body: String
        let anchor: Anchor?
        let replyTo: String?
        let summary: Bool

        func matchesContent(_ other: Self) -> Bool {
            body.utf8.elementsEqual(other.body.utf8) && anchor == other.anchor
                && replyTo == other.replyTo && summary == other.summary
        }

        func provisional(token: UUID) -> Self {
            // A response can be lost before we learn GitHub's new ID. Only a
            // one-time private tag can distinguish our add from a duplicate the
            // user created independently. Remove the tag before unlocking.
            let marker = "<!-- mergetether-restore:\(token.uuidString) -->"
            let text = body.utf8.count < 65_000 ? body + "\n\n" + marker : marker
            return .init(id: id, node: node, body: text, anchor: anchor, replyTo: replyTo, summary: summary)
        }

        func matches(_ expected: ReviewDraft, userID: Int, head: String, base: String) -> Bool {
            guard let text = expected.note, body.utf8.elementsEqual(text.utf8) else { return false }
            let captured = draft(userID: userID, head: head, base: base)
            return captured == expected && captured.position?.headSHA == expected.position?.headSHA
                && captured.position?.baseSHA == expected.position?.baseSHA
                && captured.position?.positionType == expected.position?.positionType
        }

        func draft(userID: Int, head: String, base: String) -> ReviewDraft {
            let position = anchor.map {
                ReviewDraft.Position(newPath: $0.path, newLine: $0.side == "RIGHT" ? $0.line : nil,
                    oldPath: $0.path, oldLine: $0.side == "LEFT" ? $0.line : nil,
                    baseSHA: base, headSHA: head, positionType: $0.subject == "FILE" ? "file" : "text",
                    startLine: $0.startLine, startSide: $0.startSide)
            }
            return .init(id: id, authorID: userID, note: body, discussionID: replyTo, resolveDiscussion: false, position: position)
        }
    }

    struct Transaction: Codable, Sendable {
        let pull: String
        let review: String
        let head: String
        let base: String
        let target: String
        let selected: [Entry]
        let parked: [Entry]
        // Write ahead of each remove. A crash before it took effect leaves the
        // original node visible and does not create a second copy.
        var attempted: Set<String> = []
        // A killed client can leave a delete in flight. If a restarted client still
        // sees the original node, wait out the transport deadline before releasing it.
        var deleting: String?
        var deleteStartedAt: Date?
        // The server can finish these requests after the client exits. In particular,
        // never put private comments back into a review still being submitted.
        var submissionStartedAt: Date?
        var addStartedAt: Date?
        var restoring: String?
        var restoreToken: UUID?
        var priorNodes: Set<String> = []
        var replacements: [String: String] = [:]

        /// Twice the transport deadline. A confirmed remote change can be
        /// reconciled immediately, even when the response never reached the app.
        func mayBeInFlight(_ date: Date?) -> Bool {
            guard let date else { return false }
            return date.timeIntervalSinceNow > -2 * GitHubProvider.writeTimeout
        }
    }

    struct State: Codable, Sendable {
        let key: Key
        var aliases: [String: Int] = [:]
        var generalReplies: [String: String] = [:]
        var transaction: Transaction?
    }

    let directory: URL
    let key: Key
    var file: URL {
        let scope = "\(key.host)/\(key.userID)/\(key.projectID)/\(key.iid)"
        return directory.appendingPathComponent(UserAttentionSnapshot.digest(scope) + ".json")
    }

    func load() throws -> State {
        guard key.userID > 0, key.projectID > 0, key.iid > 0, CodeHost.gitHubHostname(key.host) == key.host else {
            throw CodeHostError.notAuthenticated
        }
        let bytes: Data
        do { bytes = try Data(contentsOf: file) }
        catch CocoaError.fileReadNoSuchFile { return State(key: key) }
        let state = try JSONDecoder().decode(State.self, from: bytes)
        guard state.key == key else { throw CocoaError(.fileReadCorruptFile) }
        return state
    }

    func save(_ state: State) throws {
        guard state.key == key else { throw CocoaError(.fileWriteUnknown) }
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let tmp = directory.appendingPathComponent(UUID().uuidString + ".tmp")
        defer { try? manager.removeItem(at: tmp) }
        let data = try JSONEncoder().encode(state)
        guard manager.createFile(atPath: tmp.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = try FileHandle(forWritingTo: tmp)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard Darwin.rename(tmp.path, file.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let descriptor = Darwin.open(directory.path, O_RDONLY)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { Darwin.close(descriptor) }
        guard Darwin.fsync(descriptor) == 0, try Data(contentsOf: file) == data else { throw CocoaError(.fileWriteUnknown) }
    }

    static func unfinished(in directory: URL, host: String, userID: Int) throws -> (stores: [Self], unreadable: Bool) {
        let files: [URL]
        do { files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) }
        catch CocoaError.fileReadNoSuchFile { return ([], false) }
        var pending: [Self] = []
        var unreadable = false
        for url in files where url.pathExtension == "json" {
            do {
                let state = try JSONDecoder().decode(State.self, from: Data(contentsOf: url))
                guard state.key.host == host, state.key.userID == userID, state.transaction != nil else { continue }
                let store = Self(directory: directory, key: state.key)
                guard store.file.lastPathComponent == url.lastPathComponent else { throw CocoaError(.fileReadCorruptFile) }
                pending.append(store)
            } catch {
                // A damaged record must not prevent recovery of another request.
                unreadable = true
            }
        }
        return (pending, unreadable)
    }
}

extension GitHubProvider {
    func draftStore(_ project: Int, _ iid: Int, _ host: String) throws -> GitHubDraftStore {
        guard let user = service.authenticatedUserID, user > 0, host == service.resolvedHost else {
            throw CodeHostError.notAuthenticated
        }
        return .init(directory: service.githubState.draftDirectory,
                     key: .init(host: host, userID: user, projectID: project, iid: iid))
    }

    /// The app has one interactive instance. Share exclusion across fresh worker sessions
    /// as well as UI, polling, automatic publication and phone commands.
    private static var editing: Set<URL> = []

    func withDraftLock<T>(_ store: GitHubDraftStore, _ action: () async throws -> T) async throws -> T {
        guard Self.editing.insert(store.file).inserted else { throw CancellationError() }
        defer { Self.editing.remove(store.file) }
        return try await action()
    }

    func draftLocked(_ store: GitHubDraftStore) -> Bool { Self.editing.contains(store.file) }
}

extension GitHubProvider {
    enum PendingDraftError: String, Error {
        case missingReview = "Pending comments have no pending review"
        case reviewIdentity = "Could not verify the identity of the pending review"
        case incompleteCommentList = "Pending review and thread comment counts differ"
        case commentIdentity = "Could not verify the identity of a pending comment"
        case ambiguousDraftIdentity = "Ambiguous pending draft identity"
    }
}

extension GitHubProvider.Conversation {
    /// Removing the first comment may also remove its thread and orphan replies.
    /// Only a standalone root can be safely moved to a new GitHub thread.
    func canRemove(_ entry: GitHubDraftStore.Entry) -> Bool {
        guard entry.anchor != nil else { return true }
        return threads.contains { thread in
            thread.comments.nodes.count == 1 && thread.comments.nodes.first?.id == entry.node
        }
    }

    func pending(_ state: GitHubDraftStore.State) throws -> (review: GitHubProvider.Review?, entries: [GitHubDraftStore.Entry]) {
        let reviews = reviews.filter { $0.state == "PENDING" }
        let user = state.key.userID
        let comments = threads.flatMap { thread in
            thread.comments.nodes.filter { $0.state == "PENDING" }.map { (thread, $0) }
        }
        guard let review = reviews.first else {
            guard comments.isEmpty else { throw GitHubProvider.PendingDraftError.missingReview }
            return (nil, [])
        }
        guard reviews.count == 1, !review.id.isEmpty, review.author?.databaseId == user else {
            throw GitHubProvider.PendingDraftError.reviewIdentity
        }
        guard review.comments.totalCount == comments.count else {
            throw GitHubProvider.PendingDraftError.incompleteCommentList
        }
        var entries: [GitHubDraftStore.Entry] = []
        if !review.body.isEmpty {
            guard let id = GitHubCommentKind.review.noteID(review.fullDatabaseId.value) else {
                throw GitHubProvider.PendingDraftError.reviewIdentity
            }
            entries.append(.init(id: state.aliases[review.id] ?? id, node: review.id, body: review.body,
                                 anchor: nil, replyTo: state.generalReplies[review.id], summary: true))
        }
        for (thread, comment) in comments {
            guard !comment.id.isEmpty, comment.author?.databaseId == user, comment.pullRequestReview?.id == review.id,
                  let id = GitHubCommentKind.inline.noteID(comment.fullDatabaseId.value) else {
                throw GitHubProvider.PendingDraftError.commentIdentity
            }
            let reply = comment.replyTo != nil
            let anchor: GitHubDraftStore.Anchor? = reply ? nil :
                .init(path: thread.path, side: thread.diffSide, line: thread.line ?? thread.originalLine,
                      startSide: (thread.startLine ?? thread.originalStartLine) == nil ? nil : thread.startDiffSide,
                      startLine: thread.startLine ?? thread.originalStartLine,
                      subject: thread.subjectType, outdated: thread.isOutdated)
            entries.append(.init(id: state.aliases[comment.id] ?? id, node: comment.id, body: comment.body,
                                 anchor: anchor, replyTo: reply ? thread.id : nil, summary: false))
        }
        guard Set(entries.map(\.id)).count == entries.count, Set(entries.map(\.node)).count == entries.count else {
            throw GitHubProvider.PendingDraftError.ambiguousDraftIdentity
        }
        return (review, entries.sorted { $0.id < $1.id })
    }
}
