import Foundation

extension GitHubProvider {
    struct Notification: Decodable, Sendable {
        struct Subject: Decodable, Sendable {
            let type: String
            let title: String
            let url: URL?
            let latest_comment_url: URL?
        }
        let id: NumericID
        let unread: Bool
        let reason: String
        let updated_at: String
        let subject: Subject
        let repository: Repository

        /// Convert only recognized API resources on this host. Never follow subject URLs
        /// with authentication. Deleted or unfamiliar subjects still open in the inbox.
        func resource(_ url: URL?, host: String) -> [String]? {
            guard let url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  parts.scheme == "https", parts.port == nil || parts.port == 443,
                  parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
                  !parts.percentEncodedPath.contains("%") else { return nil }
            let cloud = host == "github.com" || host.hasSuffix(".ghe.com")
            let apiHost = cloud ? "api." + host : host
            guard parts.host?.lowercased() == apiHost else { return nil }
            let prefix = (cloud ? "" : "/api/v3") + "/repos/" + repository.full_name + "/"
            guard parts.path.lowercased().hasPrefix(prefix.lowercased()) else { return nil }
            return parts.path.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        }

        func todo(host: String, author: Todo.Author? = nil) throws -> Todo {
            try repository.validate()
            guard let date = MergeRequestReviewHistory.date(updated_at),
                  var url = URL(string: "https://\(host)/notifications?query=repo%3A\(repository.full_name)") else {
                throw CodeHostError.decoding("Invalid GitHub notification")
            }
            var number: Int?
            var type: TargetType = .unknown(subject.type)
            var action: ActionName = .unknown(reason)
            if let parts = resource(subject.url, host: host), parts.count == 2,
               let value = Int(parts[1]), value > 0, String(value) == parts[1] {
                let root = "https://\(host)/\(repository.full_name)"
                switch (subject.type, parts[0]) {
                case ("PullRequest", "pulls"):
                    number = value
                    type = .mergeRequest
                    url = URL(string: "\(root)/pull/\(value)") ?? url
                    if let link = resource(subject.latest_comment_url, host: host), link.count == 3,
                       link[1] == "comments", let comment = Int(link[2]), comment > 0,
                       link[0] == "pulls" || link[0] == "issues" {
                        let kind = link[0] == "pulls" ? GitHubCommentKind.inline : .issue
                        url = URL(string: url.absoluteString + "#" + kind.fragment + String(comment)) ?? url
                    }
                case ("Issue", "issues"):
                    number = value
                    type = .issue
                    url = URL(string: "\(root)/issues/\(value)") ?? url
                case ("Discussion", "discussions"):
                    url = URL(string: "\(root)/discussions/\(value)") ?? url
                default: break
                }
                if number != nil {
                    switch reason {
                    case "review_requested" where type == .mergeRequest: action = .reviewRequested
                    case "assign": action = .assigned
                    case "mention", "team_mention": action = .mentioned
                    default: break
                    }
                }
            }
            let project = Todo.Project(id: repository.id, nameWithNamespace: repository.full_name,
                                       pathWithNamespace: repository.full_name)
            // The notification API does not identify the sender. A repository owner or PR
            // author is not necessarily the requester, and must never grant actor-based trust.
            return Todo(id: id.value, actionName: action, targetType: type, targetURL: url, body: subject.title,
                createdAt: date, updatedAt: date, state: "pending", project: project,
                author: author ?? .init(id: 0, username: "", name: "GitHub", avatarURL: nil),
                target: .init(id: nil, iid: number, title: subject.title, state: nil, draft: nil, workInProgress: nil))
        }
    }

    /// Mentions can be routed automatically only when the linked comment belongs
    /// to this exact PR. The reason alone may persist across unrelated updates.
    private func notificationEvent(_ row: Notification, host: String, reload: Bool = false) async throws -> Todo {
        let event = try row.todo(host: host)
        guard event.actionName == .mentioned, event.targetType == .mergeRequest,
              let id = event.linkedNoteID.flatMap(GitHubCommentKind.unpack), id.kind != .review else { return event }
        if !reload, let author = service.githubState.mentionAuthors[event.feedbackIdentity] {
            return try row.todo(host: host, author: author)
        }
        struct Mention: Decodable {
            let id: Int
            let html_url: URL
            let updated_at: String
            let user: User?
        }
        let revision = service.accountRevision
        let prefix = id.kind == .issue ? "issues" : "pulls"
        let path = "repos/\(row.repository.full_name)/\(prefix)/comments/\(id.databaseID)"
        guard let note: Mention = try? await get(path, host: host), note.id == id.databaseID,
              note.html_url == event.targetURL, MergeRequestReviewHistory.date(note.updated_at) == event.updatedAt,
              let actor = note.user, actor.id > 0, !actor.login.isEmpty, revision == service.accountRevision else { return event }
        if service.githubState.mentionAuthors.count >= 1_000 { service.githubState.mentionAuthors.removeAll() }
        service.githubState.mentionAuthors[event.feedbackIdentity] = actor.author
        return try row.todo(host: host, author: actor.author)
    }

    func notifications(host: String?) async -> Result<CodeHostInbox, CodeHostError> {
        let filter = service.boardFilter
        guard !filter.isEmpty else { return .success(.empty) }
        do {
            guard let host, service.authenticatedUserID != nil else { throw CodeHostError.notAuthenticated }
            let revision = service.accountRevision
            try await checkBoardOrganizationAccess(host: host)
            let feed: [Notification] = try await list("notifications?all=false", host: host)
            var excludedIDs: Set<Int> = []
            var todos: [Todo] = []
            for row in feed where row.unread {
                guard service.accountRevision == revision, !Task.isCancelled else { throw CancellationError() }
                guard filter.includes(path: row.repository.full_name) else {
                    excludedIDs.insert(row.id.value)
                    continue
                }
                todos.append(try await notificationEvent(row, host: host))
            }
            guard Set(todos.map(\.id)).count == todos.count else {
                throw CodeHostError.decoding("GitHub notification pages changed")
            }
            _ = try await checkedUser(host: host)
            guard service.accountRevision == revision else { throw CancellationError() }
            for row in feed where filter.includes(path: row.repository.full_name) {
                service.githubState.repositories[row.repository.id] = row.repository
            }
            return .success(.init(todos: todos, excludedIDs: excludedIDs))
        } catch { return .failure(Self.failure(error)) }
    }

    func markRead(id: Int, host: String?, event: Todo?, shouldProceed: @escaping Authorization) async -> Result<Void, CodeHostError> {
        do {
            guard let host, let event, id > 0, id == event.id, shouldProceed() else { throw CancellationError() }
            let endpoint = "notifications/threads/\(id)"
            let live: Notification = try await get(endpoint, host: host)
            let todo = try await notificationEvent(live, host: host, reload: true)
            guard todo.feedbackIdentity == event.feedbackIdentity, todo.project.id == event.project.id else {
                throw CodeHostError.decoding("The GitHub notification changed")
            }
            if live.unread {
                _ = try await write(endpoint, host: host, method: "PATCH", preflight: {
                    let latest: Notification = try await get(endpoint, host: host)
                    guard latest.unread, latest.repository.id == live.repository.id,
                          try latest.todo(host: host).feedbackIdentity == live.todo(host: host).feedbackIdentity else {
                        throw CodeHostError.decoding("The GitHub notification changed")
                    }
                }, shouldProceed: shouldProceed)
            }
            return .success(())
        } catch { return .failure(Self.failure(error)) }
    }
}
