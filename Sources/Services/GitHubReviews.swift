import CryptoKit
import Foundation
import MergeTetherRemote

extension GitHubProvider {
    struct Approvals {
        let head: String
        let required: Int
        let approved: [Review]
        let counts: ReviewApprovalCounts
        let reviewers: [ChangeReviewer]
        let satisfied: Bool
    }

    private func account(id: Int, host: String) async throws -> User {
        guard id > 0 else { throw CancellationError() }
        let user: User = try await get("user/\(id)", host: host)
        guard user.id == id, !user.login.isEmpty else { throw CodeHostError.decoding("Unexpected GitHub account") }
        return user
    }

    func approvals(_ projectID: Int, _ iid: Int, _ host: String) async throws -> Approvals {
        struct Snapshot: Decodable {
            struct Requests: Decodable {
                struct Event: Decodable {
                    struct Reviewer: Decodable { let databaseId: Int? }
                    let createdAt: String
                    let requestedReviewer: Reviewer?
                }
                let nodes: [Event]
            }
            let id: String
            let state: String
            let baseRefOid: String
            let baseRefName: String
            let reviewRequests: Connection<Pull.ReviewRequest>
            let timelineItems: Requests
            let headRefOid: String
            let baseRef: Pull.Base?
            let reviewDecision: String?
            let viewerDidAuthor: Bool
            let latestOpinionatedReviews: Connection<Review>
            let reviews: Connection<Review>
        }
        let revision = service.accountRevision
        let identity = """
            id state headRefOid baseRefOid baseRefName reviewDecision viewerDidAuthor
            reviewRequests(first:100) {
              totalCount pageInfo { hasNextPage endCursor }
              nodes { requestedReviewer { ... on User { databaseId login name avatarUrl } } }
            }
            timelineItems(last:100, itemTypes:[REVIEW_REQUESTED_EVENT]) {
              nodes { ... on ReviewRequestedEvent { createdAt requestedReviewer { ... on User { databaseId } } } }
            }
            baseRef { refUpdateRule { requiredApprovingReviewCount requiresConversationResolution } }
            """
        let facts: Snapshot = try await readPull(projectID, iid, host, fields: """
            \(identity)
            latestOpinionatedReviews(first:100) { totalCount pageInfo { hasNextPage endCursor } nodes { \(Self.reviewFields) } }
            reviews(first:100) { totalCount pageInfo { hasNextPage endCursor } nodes { \(Self.reviewFields) } }
            """, diagnosticLabel: "PR approval progress")
        func all(_ connection: Connection<Review>, name: String) async throws -> [Review] {
            struct More: Decodable { let headRefOid: String; let items: Connection<Review> }
            return try await pages { cursor in
                guard let cursor else { return connection }
                let more: More = try await readPull(projectID, iid, host, fields: """
                    headRefOid items:\(name)(first:100, after:$cursor) {
                      totalCount pageInfo { hasNextPage endCursor } nodes { \(Self.reviewFields) }
                    }
                    """, cursor: cursor, paged: true, diagnosticLabel: "PR approval history page")
                guard more.headRefOid == facts.headRefOid else { throw CancellationError() }
                return more.items
            }
        }
        let latest = try await all(facts.latestOpinionatedReviews, name: "latestOpinionatedReviews")
        let history = try await all(facts.reviews, name: "reviews")
        let approved = latest.filter { $0.state == "APPROVED" }
        let required = facts.baseRef?.refUpdateRule?.requiredApprovingReviewCount ?? 0
        let satisfied = facts.reviewDecision == "APPROVED" ||
            (facts.reviewDecision == nil && required == 0 && !latest.contains { $0.state == "CHANGES_REQUESTED" })
        let people = approved.compactMap { review in review.author.map { ($0.author, review.submittedAt) } }
        guard people.count == approved.count, Set(people.map { $0.0.id }).count == people.count,
              people.allSatisfy({ $0.0.id > 0 }) else { throw CodeHostError.decoding("Incomplete GitHub approval identities") }
        let pending = history.filter { $0.state == "PENDING" }
        var counts = ReviewApprovalCounts(githubApprovals: people, required: required, satisfied: satisfied,
            project: projectID, number: iid, canApprove: !facts.viewerDidAuthor && pending.isEmpty)
        if pending.count == 1, let review = pending.first, review.body.isEmpty, review.comments.totalCount == 0,
           !review.id.isEmpty, facts.state == "OPEN", !facts.id.isEmpty,
           !facts.baseRefName.isEmpty, CodeHostService.isFullGitSHA(facts.headRefOid), CodeHostService.isFullGitSHA(facts.baseRefOid),
           revision == service.accountRevision, let store = try? draftStore(projectID, iid, host),
           review.author?.databaseId == store.key.userID, !draftLocked(store),
           let state = try? store.load(), state.transaction == nil {
            counts.emptyGitHubReview = .init(host: host, userID: store.key.userID, accountRevision: revision,
                requestID: .init(projectID: projectID, iid: iid), pullID: facts.id, head: facts.headRefOid,
                base: facts.baseRefOid, target: facts.baseRefName)
        }
        var reviewers: [Int: ChangeReviewer] = [:]
        for review in history where review.state != "PENDING" {
            guard let actor = review.author, let authorID = actor.databaseId else { continue }
            let state: ReviewerState = switch review.state {
            case "DISMISSED": .unapproved
            case "APPROVED": .approved
            case "CHANGES_REQUESTED": .requestedChanges
            default: .reviewed
            }
            reviewers[authorID] = .init(user: actor.workflowUser, state: state, createdAt: review.submittedAt)
        }
        // An assignment exists before a reviewer writes anything. Only outstanding
        // requests control intake. The recent timeline supplies reminder dates, never
        // membership. Keep the date unknown when the original event is unavailable.
        for assignment in try facts.reviewRequests.complete() {
            guard let person = assignment.requestedReviewer?.author else { continue }
            let date = facts.timelineItems.nodes.last { $0.requestedReviewer?.databaseId == person.id }?.createdAt
            let user = WorkflowUser(id: person.id, username: person.username, name: person.name, avatarURL: person.avatarURL)
            reviewers[person.id] = .init(user: user, state: .unreviewed, createdAt: date)
        }
        for review in pending {
            guard let actor = review.author, let id = actor.databaseId, id == service.authenticatedUserID else { continue }
            reviewers[id] = .init(user: actor.workflowUser, state: .reviewStarted, createdAt: reviewers[id]?.createdAt)
        }
        return .init(head: facts.headRefOid, required: required, approved: approved, counts: counts,
            reviewers: reviewers.values.sorted { $0.user.id < $1.user.id }, satisfied: satisfied)
    }

    func approvalRules(projectID: Int, iid: Int, host: String) async throws -> RemoteApprovalRuleState {
        let status = try await approvals(projectID, iid, host)
        return .init(rules: [.init(id: 1, name: "GitHub", approvalsRequired: max(status.required, status.satisfied ? 0 : 1),
            approved: status.satisfied, approvedBy: status.approved.compactMap { review in
                review.author.map { .init(username: $0.login, name: $0.name) }
            })])
    }

    func fetchMergeRequestApprovalCounts(projectID: Int, iid: Int, host: String,
        timeout: TimeInterval) async throws -> ReviewApprovalCounts {
        try await approvals(projectID, iid, host).counts
    }

    func fetchMergeRequestApprovalState(projectID: Int, iid: Int,
        host: String) async throws -> ReviewApprovalState {
        try await .init(githubSatisfied: approvals(projectID, iid, host).satisfied)
    }

    func fetchMergeRequestApproverIDs(projectID: Int, iid: Int, host: String) async throws -> Set<Int> {
        try await approvals(projectID, iid, host).counts.approverIDs ?? []
    }

    func fetchMergeRequestReviewers(projectID: Int, iid: Int, host: String) async throws -> [ChangeReviewer] {
        try await approvals(projectID, iid, host).reviewers
    }

    func submitMergeRequestApproval(projectID: Int, iid: Int, host: String, userID: Int, change: ReviewApprovalChange,
        willSubmit: (() -> Void)?,
        shouldProceed: @escaping CodeHostAuthorization) async throws -> MergeRequestApprovalProgress? {
        let before = try await approvals(projectID, iid, host)
        let request = try await pull(projectID, iid, host)
        guard userID == service.authenticatedUserID, request.isOpen, let link = request.github,
              request.author.id != userID, !service.owns(request, userID: userID),
              before.head == request.sha, shouldProceed() else { throw CancellationError() }
        switch change {
        case let .approve(head, expected, discussions):
            if let expected {
                guard sameChange(expected, request), request.isDraft == expected.isDraft else { throw CancellationError() }
            }
            let checked = try discussions.map(DiscussionSnapshot.init)
            guard head == request.sha, CodeHostService.isFullGitSHA(head), before.counts.userCanApprove == true,
                  before.counts.approverIDs?.contains(userID) == false,
                  try await drafts(projectID, iid, host, userID).isEmpty, shouldProceed() else { throw CancellationError() }
            let record = try await mutate("addPullRequestReview",
                input: ["pullRequestId": link.nodeID, "event": "APPROVE", "commitOID": head],
                host: host, returning: "record:pullRequestReview { id state }", preflight: {
                    let latest = try await pull(projectID, iid, host)
                    let session = try draftStore(projectID, iid, host)
                    let content = try await conversation(projectID, iid, host)
                    let state = try session.load()
                    guard latest.isOpen, sameChange(request, latest), request.isDraft == latest.isDraft,
                          !draftLocked(session), state.transaction == nil, content.isOpen, content.head == head,
                          content.base == latest.diffRefs?.baseSHA, content.target == latest.targetBranch,
                          try content.pending(state).review == nil, shouldProceed() else { throw CancellationError() }
                    if let checked {
                        guard try DiscussionSnapshot(content, state: state) == checked else { throw CancellationError() }
                    }
                    willSubmit?()
                }, shouldProceed: shouldProceed)
            guard record?.state == "APPROVED" else { throw CodeHostError.decoding("GitHub did not confirm approval") }
        case let .withdraw(expected):
            guard MRAttentionRecord.sameContext(request, expected),
                  let approval = before.approved.first(where: { $0.author?.databaseId == userID }),
                  shouldProceed() else { throw CancellationError() }
            let record = try await mutate("dismissPullRequestReview",
                input: ["pullRequestReviewId": approval.id, "message": "Withdrawing my approval."],
                host: host, returning: "record:pullRequestReview { id state }", preflight: {
                    let latest = try await pull(projectID, iid, host)
                    guard latest.isOpen, sameChange(request, latest), shouldProceed() else { throw CancellationError() }
                    willSubmit?()
                }, shouldProceed: shouldProceed)
            guard record?.id == approval.id, record?.state == "DISMISSED" else {
                throw CodeHostError.decoding("GitHub did not confirm approval removal")
            }
        }
        let after = try await approvals(projectID, iid, host)
        guard after.head == request.sha, after.counts.approverIDs?.contains(userID) == (change.headToApprove != nil) else {
            throw CodeHostError.decoding("Could not verify the GitHub review")
        }
        return after.counts.progress(projectID: projectID, iid: iid)
    }

    func fetchReviewHead(projectID: Int, iid: Int, approvedAt: Date, host: String) async throws -> String? {
        let history = try await conversation(projectID, iid, host).reviews
        let approved = history.filter {
            $0.author?.databaseId == service.authenticatedUserID &&
                ($0.state == "APPROVED" || $0.state == "DISMISSED") &&
                MergeRequestReviewHistory.date($0.submittedAt) == approvedAt
        }
        guard approved.count == 1, let sha = approved.first?.commit?.oid, CodeHostService.isFullGitSHA(sha) else { return nil }
        return sha
    }

    func fetchApprovedReviewDiff(projectID: Int, iid: Int, approvedAt: Date, head: String, host: String) async throws -> Data {
        guard try await fetchReviewHead(projectID: projectID, iid: iid, approvedAt: approvedAt, host: host) == head,
              let base = try await pull(projectID, iid, host).diffRefs?.baseSHA else { throw ReviewReadService.Error.unavailable }
        let path = try await repoPath(projectID, host)
        return try await read("\(path)/compare/\(base)...\(head)", host: host, format: .diff)
    }

    func feedbackAccountKind(userID: Int, host: String) async throws -> AuthorFeedbackPolicy.AccountKind {
        let revision = service.accountRevision
        let account = try await account(id: userID, host: host)
        let kind: AuthorFeedbackPolicy.AccountKind = switch account.type {
        case "Bot": .automation
        case "User": .regular
        default: .unknown
        }
        if let login = service.currentUsername {
            service.notifyFeedbackAccountKind(userID: userID, kind: kind, host: host, username: login, accountRevision: revision)
        }
        return kind
    }

    func isNativeReviewAssistant(userID: Int, host: String) async throws -> Bool {
        false
    }

    func activeHumanReviewerUsername(userID: Int, host: String) async throws -> String? {
        let user = try await account(id: userID, host: host)
        return user.type == "User" ? user.login : nil
    }

    func resolvePublicationUser(username: String, host: String) async throws -> PublicationIdentity {
        let text = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = text.hasPrefix("@") ? String(text.dropFirst()) : text
        guard !name.isEmpty, name.count <= 100, name != ".", name != "..",
              name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_.[]".contains($0)) }),
              let encoded = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { throw CancellationError() }
        let user: User = try await get("users/\(encoded)", host: host)
        guard user.id > 0, user.login.caseInsensitiveCompare(name) == .orderedSame else { throw CancellationError() }
        return .init(host: host, entityID: user.id, label: "@\(user.login)")
    }

    func validateReviewer(_ change: ReviewerChange, host: String) async throws {
        let user = try await account(id: change.reviewerID, host: host)
        guard user.login == change.username, user.type == "User" else { throw CancellationError() }
    }

    func applyReviewers(_ pending: [ReviewerChange], adding: Bool, to live: ChangeRequest, host: String,
        shouldProceed: @escaping CodeHostAuthorization) async throws {
        let repo = try await repoPath(live.projectID, host)
        guard repo == "repos/\(live.webURL.codeHostProjectPath)", !pending.isEmpty else { throw CancellationError() }
        _ = try await write("\(repo)/pulls/\(live.iid)/requested_reviewers", host: host, method: adding ? "POST" : "DELETE",
            body: ["reviewers": pending.map(\.username)], preflight: {
                let latest = try await pull(live.projectID, live.iid, host)
                guard latest.state == live.state, sameChange(live, latest), let reviewers = latest.reviewers,
                      pending.allSatisfy({ change in
                          let matches = reviewers.filter { $0.id == change.reviewerID || $0.username == change.username }
                          if adding { return matches.isEmpty }
                          return matches.count == 1 && matches[0].id == change.reviewerID && matches[0].username == change.username
                      }) else { throw CancellationError() }
            }, shouldProceed: shouldProceed)
    }

    func requestReReview(of request: ChangeRequest, userID: Int, host: String,
        shouldProceed: @escaping CodeHostAuthorization) async throws {
        guard let login = try await activeHumanReviewerUsername(userID: userID, host: host) else { throw CancellationError() }
        let current = try await pull(request.projectID, request.iid, host)
        guard sameChange(current, request), current.isOpen else { throw CancellationError() }
        let path = try await repoPath(request.projectID, host)
        let endpoint = "\(path)/pulls/\(request.iid)/requested_reviewers"
        let alreadyRequested = current.reviewers?.contains { $0.id == userID } == true
        _ = try await write(alreadyRequested ? endpoint + "/rerequest" : endpoint, host: host,
            body: ["reviewers": [login]], preflight: {
                let latest = try await pull(current.projectID, current.iid, host)
                guard latest.isOpen, sameChange(current, latest),
                      latest.reviewers?.contains(where: { $0.id == userID }) == alreadyRequested,
                      try await activeHumanReviewerUsername(userID: userID, host: host) == login
                else { throw CancellationError() }
            }, shouldProceed: shouldProceed)
        let confirmed = try await pull(request.projectID, request.iid, host)
        guard confirmed.sha == request.sha, confirmed.reviewers?.contains(where: { $0.id == userID }) == true else {
            throw CodeHostError.decoding("GitHub did not confirm the requested reviewer")
        }
    }

    func searchProjectReviewers(projectID: Int, query: String, host: String) async throws -> [ReviewerCandidate] {
        struct Result: Decodable {
            struct Node: Decodable {
                struct People: Decodable { let nodes: [Actor] }
                let databaseId: Int
                let assignableUsers: People
            }
            let viewer: Viewer
            let node: Node
        }
        guard query.utf8.count <= 128 else { return [] }
        let repo = try await repository(projectID, host)
        let operation = """
            query Reviewers($repo:ID!, $term:String!) {
              viewer { databaseId login }
              node(id:$repo) { ... on Repository { databaseId
                assignableUsers(first:30, query:$term) { nodes { databaseId name login avatarUrl } }
              } }
            }
            """
        let response: Result = try await self.query(operation, host: host, fields: ["repo": repo.node_id, "term": query])
        try validateViewer(response.viewer)
        guard response.node.databaseId == projectID else { throw CancellationError() }
        return response.node.assignableUsers.nodes.compactMap { actor in
            guard let id = actor.databaseId, id > 0 else { return nil }
            return .init(id: id, name: actor.name ?? actor.login, username: actor.login, avatarURL: actor.avatarUrl)
        }
    }
}
