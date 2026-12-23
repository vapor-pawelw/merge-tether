import CryptoKit
import Foundation

struct GitHubPullFacts: Codable, Sendable {
    let nodeID: String
    let committedAt: String
    let reviewDecision: String?
    let requiredApprovals: Int?
    let requiresResolution: Bool?
    let autoMergeAllowed: Bool
    let queueEnabled: Bool
    let inQueue: Bool
    let mergeMethod: String?
    let changedFiles: Int
}

extension GitHubProvider {
    struct Actor: Decodable, Sendable {
        let databaseId: Int?
        let login: String
        let name: String?
        let avatarUrl: URL?

        var author: Todo.Author {
            .init(id: databaseId ?? 0, username: login, name: name ?? login, avatarURL: avatarUrl)
        }

        var workflowUser: WorkflowUser {
            .init(id: databaseId ?? 0, username: login, name: name, avatarURL: avatarUrl)
        }
    }

    struct CheckIdentity: Hashable, Sendable {
        let projectID: Int
        let iid: Int
        let sha: String
        let node: String

        /// GitHub exposes a commit's combined status as an opaque GraphQL node, without
        /// a numeric pipeline ID. Use a deterministic local key, never a remote run ID.
        var id: Int {
            let input = "\(projectID)/\(iid)/\(sha)/\(node)"
            return SHA256.hash(data: Data(input.utf8)).prefix(7).reduce(0) { ($0 << 8) | Int($1) } + 1
        }
    }

    struct Pull: Decodable, Sendable {
        struct Repo: Decodable, Sendable {
            let id: String
            let databaseId: Int
            let nameWithOwner: String
            let viewerPermission: String?
            let viewerDefaultMergeMethod: String?
            let autoMergeAllowed: Bool?
            let mergeCommitAllowed: Bool?
            let squashMergeAllowed: Bool?
            let rebaseMergeAllowed: Bool?

            var repository: Repository {
                .init(id: databaseId, node_id: id, full_name: nameWithOwner, default_branch: nil, size: nil)
            }

            var method: String? {
                let allowed = [("MERGE", mergeCommitAllowed), ("SQUASH", squashMergeAllowed), ("REBASE", rebaseMergeAllowed)]
                    .filter { $0.1 == true }.map(\.0)
                return allowed.first { $0 == viewerDefaultMergeMethod } ?? allowed.first
            }
        }
        struct Base: Decodable, Sendable {
            struct Rule: Decodable, Sendable {
                let requiredApprovingReviewCount: Int?
                let requiresConversationResolution: Bool
            }
            let refUpdateRule: Rule?
        }
        struct ReviewRequest: Decodable, Sendable {
            struct Reviewer: Decodable, Sendable {
                let login: String?
                let name: String?
                let databaseId: Int?
                let avatarUrl: URL?
                var author: Todo.Author? {
                    guard let login, let databaseId, databaseId > 0 else { return nil }
                    return .init(id: databaseId, username: login, name: name ?? login, avatarURL: avatarUrl)
                }
            }
            let requestedReviewer: Reviewer?
        }
        struct Label: Decodable, Sendable { let name: String }
        struct CommitNode: Decodable, Sendable {
            struct Commit: Decodable, Sendable {
                struct Rollup: Decodable, Sendable {
                    let id: String
                    let state: String
                    var status: PipelineStatus {
                        switch state {
                        case "SUCCESS": .success
                        case "PENDING", "EXPECTED": .pending
                        case "FAILURE", "ERROR": .failed
                        default: .unknown(state)
                        }
                    }
                }
                let oid: String
                let committedDate: String
                let statusCheckRollup: Rollup?
            }
            let commit: Commit
        }
        struct Commits: Decodable, Sendable { let nodes: [CommitNode] }
        struct AutoMerge: Decodable, Sendable { let enabledAt: String }
        let id: String
        let number: Int
        let title: String
        let body: String
        let url: URL
        let state: String
        let isDraft: Bool
        let author: Actor?
        let repository: Repo
        let headRepository: Repo?
        let baseRefName: String
        let headRefName: String
        let headRefOid: String
        let baseRefOid: String
        let baseRef: Base?
        let reviewRequests: Connection<ReviewRequest>
        let assignees: Connection<Actor>
        let labels: Connection<Label>
        let mergeable: String
        let mergeStateStatus: String
        let reviewDecision: String?
        let commits: Commits
        let autoMergeRequest: AutoMerge?
        let isInMergeQueue: Bool
        let isMergeQueueEnabled: Bool
        let changedFiles: Int

        var mergeStatus: DetailedMergeStatus {
            if state != "OPEN" { return .notOpen }
            if isDraft { return .draftStatus }
            if mergeable == "CONFLICTING" || mergeStateStatus == "DIRTY" { return .conflict }
            if reviewDecision == "CHANGES_REQUESTED" { return .requestedChanges }
            if reviewDecision == "REVIEW_REQUIRED" { return .notApproved }
            guard mergeable == "MERGEABLE" else { return .checking }
            let status = commits.nodes.last?.commit.statusCheckRollup?.status
            if status == .pending { return .ciStillRunning }
            if status == .failed { return .ciMustPass }
            switch mergeStateStatus {
            case "CLEAN", "HAS_HOOKS": return .mergeable
            case "BEHIND": return .needRebase
            case "BLOCKED": return .blockedStatus
            case "UNSTABLE": return .statusChecksMustPass
            default: return .checking
            }
        }
    }

    static let actorFields = """
        login avatarUrl ... on User { databaseId name } ... on Bot { databaseId }
        ... on Mannequin { databaseId name }
        """

    static let pullFields = """
        id number title body url state isDraft changedFiles author { \(actorFields) }
        repository { id databaseId nameWithOwner viewerPermission viewerDefaultMergeMethod
          mergeCommitAllowed squashMergeAllowed rebaseMergeAllowed autoMergeAllowed }
        headRepository { id databaseId nameWithOwner }
        baseRefName headRefName headRefOid baseRefOid
        baseRef { refUpdateRule { requiredApprovingReviewCount requiresConversationResolution } }
        reviewRequests(first:100) { nodes { requestedReviewer { ... on User { databaseId name login avatarUrl } } }
          pageInfo { hasNextPage endCursor } }
        assignees(first:100) { nodes { databaseId login name avatarUrl } pageInfo { hasNextPage endCursor } }
        labels(first:100) { nodes { name } pageInfo { hasNextPage endCursor } }
        mergeable mergeStateStatus reviewDecision isInMergeQueue isMergeQueueEnabled autoMergeRequest { enabledAt }
        commits(last:1) { nodes { commit { oid committedDate statusCheckRollup { id state } } } }
        """

    struct PullResponse<Value: Decodable>: Decodable {
        struct Repo: Decodable {
            let databaseId: Int
            let pullRequest: Value
        }
        let viewer: Viewer
        let node: Repo
    }

    func readPull<T: Decodable>(_ projectID: Int, _ iid: Int, _ host: String, fields: String,
                                cursor: String? = nil, paged: Bool = false,
                                diagnosticLabel: String = "PR details") async throws -> T {
        guard iid > 0 else { throw CodeHostError.decoding("Invalid GitHub pull request number") }
        let repo = try await repository(projectID, host)
        let operation = """
            query Pull($repository:ID!, $number:Int!\(paged ? ", $cursor:String" : "")) {
              viewer { databaseId login }
              node(id:$repository) { ... on Repository { databaseId pullRequest(number:$number) { \(fields) } } }
            }
            """
        let data: PullResponse<T> = try await query(operation, host: host, fields: ["repository": repo.node_id],
                                                    numbers: ["number": iid], cursor: cursor, diagnosticLabel: diagnosticLabel)
        try validateViewer(data.viewer)
        guard data.node.databaseId == projectID else { throw ReadValidation.repositoryChanged.error }
        return data.node.pullRequest
    }

    func pull(_ projectID: Int, _ iid: Int, _ host: String) async throws -> ChangeRequest {
        let response: Pull = try await readPull(projectID, iid, host, fields: Self.pullFields)
        guard response.repository.databaseId == projectID, response.number == iid else {
            throw CodeHostError.decoding("GitHub returned a different pull request")
        }
        return try convert(response, host: host)
    }

    /// GitHub's mutation preconditions bind a commit, but a retarget, change of
    /// ownership or edited instructions can leave the source commit unchanged.
    func sameChange(_ left: ChangeRequest, _ right: ChangeRequest) -> Bool {
        guard let user = service.authenticatedUserID else { return false }
        return left.github?.nodeID != nil && left.github?.nodeID == right.github?.nodeID
            && left.webURL == right.webURL && left.sha == right.sha && left.evidenceTarget == right.evidenceTarget
            && left.sourceProjectID == right.sourceProjectID && left.sourceBranch == right.sourceBranch
            && left.author.id == right.author.id && service.owns(left, userID: user) == service.owns(right, userID: user)
            && left.semanticContextFingerprint == right.semanticContextFingerprint
    }

    func convert(_ item: Pull, host: String) throws -> ChangeRequest {
        let repo = item.repository.repository
        try repo.validate()
        guard let link = item.url.gitHubPullRequest, link.number == item.number, link.repository == repo.full_name,
              item.url.host?.lowercased() == host, item.url.query == nil, item.url.fragment == nil,
              !item.id.isEmpty, !item.headRefName.isEmpty, !item.baseRefName.isEmpty,
              CodeHostService.isFullGitSHA(item.headRefOid), CodeHostService.isFullGitSHA(item.baseRefOid),
              item.commits.nodes.count == 1, let commit = item.commits.nodes.first?.commit,
              commit.oid == item.headRefOid else { throw CodeHostError.decoding("Incomplete GitHub pull request identity") }
        service.githubState.repositories[repo.id] = repo
        if let source = item.headRepository?.repository {
            try source.validate()
            service.githubState.repositories[source.id] = source
        }
        let state: ChangeRequestState = switch item.state {
        case "OPEN": .opened
        case "CLOSED": .closed
        case "MERGED": .merged
        default: .unknown(item.state)
        }
        var pipeline: ChangeRequest.Pipeline?
        if let checks = commit.statusCheckRollup {
            let identity = CheckIdentity(projectID: repo.id, iid: item.number, sha: commit.oid, node: checks.id)
            service.githubState.checks[identity.id] = identity
            pipeline = .init(id: identity.id, projectID: repo.id, status: checks.status, sha: commit.oid, ref: item.headRefName)
        }
        let permission = item.repository.viewerPermission.map { ["ADMIN", "MAINTAIN", "WRITE"].contains($0) }
        var request = ChangeRequest(projectID: repo.id, iid: item.number,
            author: item.author?.author ?? .init(id: 0, username: "ghost", name: "ghost", avatarURL: nil),
            title: item.title, description: item.body, webURL: item.url, state: state, draft: item.isDraft,
            sha: item.headRefOid, sourceProjectID: item.headRepository?.databaseId, sourceBranch: item.headRefName,
            targetProjectID: repo.id, targetBranch: item.baseRefName, detailedMergeStatus: item.mergeStatus,
            hasConflicts: item.mergeable == "UNKNOWN" ? nil : item.mergeable == "CONFLICTING",
            labels: try item.labels.complete().map(\.name), blockingDiscussionsResolved: nil,
            mergeWhenPipelineSucceeds: item.isInMergeQueue || item.autoMergeRequest != nil,
            headPipeline: pipeline, reviewers: try item.reviewRequests.complete().compactMap { $0.requestedReviewer?.author },
            assignees: try item.assignees.complete().map(\.author), user: .init(canMerge: permission),
            diffRefs: .init(baseSHA: item.baseRefOid, headSHA: item.headRefOid, startSHA: item.baseRefOid))
        request.github = .init(nodeID: item.id, committedAt: commit.committedDate, reviewDecision: item.reviewDecision,
            requiredApprovals: item.baseRef?.refUpdateRule?.requiredApprovingReviewCount,
            requiresResolution: item.baseRef?.refUpdateRule?.requiresConversationResolution,
            autoMergeAllowed: item.repository.autoMergeAllowed == true, queueEnabled: item.isMergeQueueEnabled, inQueue: item.isInMergeQueue,
            mergeMethod: item.repository.method, changedFiles: item.changedFiles)
        return request
    }

    enum Search: String {
        case authored = "author:@me", assigned = "assignee:@me", reviewing = "review-requested:@me"
    }

    private func pullPages(_ read: (String?, Int) async throws -> Connection<Pull>) async throws -> [Pull] {
        let revision = service.accountRevision
        var pageSize = 10
        return try await pages { cursor in
            guard revision == service.accountRevision else { throw CancellationError() }
            do {
                return try await read(cursor, pageSize)
            } catch CodeHostError.nonZeroExit(_, let diagnostic) where pageSize == 10
                && (CodeHostError.hasHTTPStatus(502, in: diagnostic) || CodeHostError.hasHTTPStatus(504, in: diagnostic)) {
                try Task.checkCancellation()
                guard revision == service.accountRevision else { throw CancellationError() }
                // Retry the same cursor once and keep the smaller page size for the rest of the listing.
                pageSize = 3
                return try await read(cursor, pageSize)
            }
        }
    }

    func search(_ scope: Search, host: String) async throws -> [ChangeRequest] {
        struct Response: Decodable { let viewer: Viewer; let search: Connection<Pull> }
        let operation = """
            query Inbox($search:String!, $cursor:String, $pageSize:Int!) {
              viewer { databaseId login }
              search(query:$search, type:ISSUE, first:$pageSize, after:$cursor) {
                totalCount:issueCount pageInfo { hasNextPage endCursor }
                nodes { ... on PullRequest { \(Self.pullFields) } }
              }
            }
            """
        let revision = service.accountRevision
        let filter = service.boardFilter
        let username = service.currentUsername?.lowercased()
        try await checkBoardOrganizationAccess(host: host)
        // Separate searches work with the legacy search syntax on Enterprise
        // and give each namespace its own pagination limit.
        let owners: [String?] = filter.owners?.sorted().map { Optional($0) } ?? [nil]
        var requests: [ChangeRequest] = []
        for owner in owners {
            var search = "is:pr is:open \(scope.rawValue)"
            if let owner { search += owner == username ? " user:\(owner)" : " org:\(owner)" }
            let pulls = try await pullPages { cursor, pageSize in
                guard revision == service.accountRevision, !Task.isCancelled else { throw CancellationError() }
                let response: Response = try await query(operation, host: host, fields: ["search": search],
                                                          numbers: ["pageSize": pageSize], cursor: cursor,
                                                          diagnosticLabel: "PR search (\(scope))")
                try validateViewer(response.viewer)
                return response.search
            }
            guard revision == service.accountRevision, !Task.isCancelled else { throw CancellationError() }
            let source = owner.map { BoardRepositoryFilter(owners: [$0]) } ?? .all
            for pull in pulls where source.includes(path: pull.repository.nameWithOwner) {
                requests.append(try convert(pull, host: host))
            }
        }
        guard Set(requests.map(\.mergeRequestID)).count == requests.count else {
            throw CodeHostError.decoding("GitHub search results changed during pagination")
        }
        return requests.filter(\.isOpen)
    }

    func repositoryPulls(_ projectID: Int, host: String, source: String? = nil) async throws -> [ChangeRequest] {
        struct Response: Decodable {
            struct Repo: Decodable { let databaseId: Int; let pullRequests: Connection<Pull> }
            let viewer: Viewer
            let node: Repo
        }
        let revision = service.accountRevision
        let repo = try await repository(projectID, host)
        guard revision == service.accountRevision else { throw CancellationError() }
        let operation = """
            query RepositoryPulls($repo:ID!, $cursor:String, $pageSize:Int!\(source != nil ? ", $source:String!" : "")) {
              viewer { databaseId login }
              node(id:$repo) { ... on Repository {
                databaseId pullRequests(first:$pageSize, after:$cursor, \(source != nil ? "headRefName:$source" : "states:[OPEN]")) {
                  totalCount pageInfo { hasNextPage endCursor } nodes { \(Self.pullFields) }
                }
              } }
            }
            """
        var fields = ["repo": repo.node_id]
        fields["source"] = source
        let pulls = try await pullPages { cursor, pageSize in
            let result: Response = try await query(operation, host: host, fields: fields,
                                                   numbers: ["pageSize": pageSize], cursor: cursor)
            try validateViewer(result.viewer)
            guard result.node.databaseId == projectID else { throw ReadValidation.repositoryChanged.error }
            return result.node.pullRequests
        }
        guard revision == service.accountRevision, !Task.isCancelled else { throw CancellationError() }
        guard Set(pulls.map(\.number)).count == pulls.count,
              pulls.allSatisfy({ $0.repository.databaseId == projectID }) else {
            throw CodeHostError.decoding("Inconsistent GitHub repository results")
        }
        return try pulls.map { try convert($0, host: host) }
    }
}
