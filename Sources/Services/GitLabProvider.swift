import CryptoKit
import Foundation
import MergeTetherRemote

@MainActor
struct GitLabProvider: CodeHostProvider {
    let service: CodeHostService

    func boardGroups(host: String) async throws -> [String] {
        struct Group: Decodable { let full_path: String }
        // A user may belong only to a subgroup. Include that root too, without
        // offering every public group on a self-managed instance.
        let memberships: [Group] = try await fetchMergeRequestPages("/groups?all_available=false&per_page=100", host: host)
        return BoardRepositoryFilter.topLevelGroups(memberships.map(\.full_path))
    }

    func fetchMergeRequestApprovalCounts(projectID: Int, iid: Int, host: String, timeout: TimeInterval = 15) async throws -> GitLabMergeRequestApprovalCounts {
        try await mergeRequestAPI("/projects/\(projectID)/merge_requests/\(iid)/approvals", host: host, timeout: timeout)
    }

    func readAuthenticatedUser(host: String) async throws -> GitLabAuthenticatedUser {
        let user: GitLabAuthenticatedUser = try await mergeRequestAPI("/user", host: host)
        guard user.id > 0, !user.username.isEmpty else { throw GlabError.notAuthenticated }
        return user
    }

    private func boardRequests(_ query: String, host: String) async throws -> [ChangeRequest] {
        let revision = service.accountRevision
        let filter = service.boardFilter
        guard !filter.isEmpty else { return [] }

        // GitLab's group endpoint includes subgroups. Personal projects have
        // no equivalent endpoint. In that case filter the role listing once,
        // before any request details or review threads are loaded.
        let scopes: [(prefix: String, filter: BoardRepositoryFilter)]
        if let owners = filter.owners, !owners.contains(service.currentUsername?.lowercased() ?? "") {
            // A project shared with multiple groups still has just one owning namespace.
            scopes = owners.sorted().map { ("/groups/\($0)", BoardRepositoryFilter(owners: [$0])) }
        } else {
            scopes = [("", filter)]
        }
        var requests: [ChangeRequest] = []
        for scope in scopes {
            guard revision == service.accountRevision, !Task.isCancelled else { throw CancellationError() }
            let rows: [ChangeRequest] = try await fetchMergeRequestPages("\(scope.prefix)/merge_requests?\(query)", host: host)
            guard revision == service.accountRevision, !Task.isCancelled else { throw CancellationError() }
            requests += rows.filter { scope.filter.includes($0.webURL) }
        }
        return requests
    }

    func fetchAuthoredMergeRequests(host: String) async throws -> [GitLabMergeRequest] {
        try await boardRequests("scope=created_by_me&state=opened&with_merge_status_recheck=true&per_page=100", host: host)
    }

    func fetchAssignedMergeRequests(userID: Int, host: String) async throws -> [GitLabMergeRequest] {
        guard userID > 0, service.ownershipSettings?.treatAssignedMergeRequestsAsOwn == true else { return [] }
        let assigned = try await boardRequests(
            "scope=all&state=opened&assignee_id=\(userID)&with_merge_status_recheck=true&per_page=100",
            host: host)
        return assigned.filter { $0.assignees?.contains { $0.id == userID } == true }
    }

    func markReady(_ current: GitLabMergeRequest, host: String, shouldProceed: @escaping CodeHostAuthorization) async throws {
        guard let executable = service.executableURL else { throw GlabError.cliNotInstalled }
        let iid = current.iid
        var repository = URLComponents(url: current.webURL, resolvingAgainstBaseURL: false)
        repository?.path = "/" + current.webURL.gitLabProjectPath
        repository?.query = nil
        repository?.fragment = nil
        guard let repositoryURL = repository?.url, !current.webURL.gitLabProjectPath.isEmpty else {
            throw GlabError.decoding("GitLab did not provide the merge request repository")
        }
        let output: ProcessRunner.Output
        do {
            output = try await service.runWriteCommand(
                executable,
                arguments: ["mr", "update", String(iid), "--ready", "--yes", "--repo", repositoryURL.absoluteString],
                environment: CodeHostService.shellEnvironment,
                timeout: 30, shouldProceed: shouldProceed
            )
        } catch ProcessRunner.RunError.timedOut {
            throw GlabError.timedOut
        }
        guard output.exitCode == 0 else {
            throw GlabError.classify(exitCode: output.exitCode, stderr: output.stderr)
        }
    }

    func fetchMergeRequestStackSnapshot(projectID: Int, host: String) async throws -> MergeRequestStackSnapshot {
        async let requests: [GitLabMergeRequest] = fetchMergeRequestPages(
            "/projects/\(projectID)/merge_requests?state=opened&scope=all&per_page=100", host: host
        )
        async let branch = fetchProjectDefaultBranch(projectID: projectID, host: host)
        let (open, defaultBranch) = try await (requests, branch)
        guard let defaultBranch, !defaultBranch.isEmpty else {
            throw GlabError.decoding("GitLab did not provide the project's default branch")
        }
        return MergeRequestStackSnapshot(requests: open.filter { $0.projectID == projectID }, defaultBranch: defaultBranch)
    }

    func fetchMergeRequest(projectID: Int, iid: Int, host: String) async throws -> GitLabMergeRequest {
        let request: GitLabMergeRequest = try await mergeRequestAPI(
            "/projects/\(projectID)/merge_requests/\(iid)",
            host: host
        )
        guard request.projectID == projectID, request.iid == iid, request.webURL.gitHubPullRequest == nil else {
            throw GlabError.decoding("GitLab returned a different merge request")
        }
        return request
    }

    func fetchCurrentDiffVersionDate(for request: GitLabMergeRequest, host: String) async throws -> Date? {
        struct Version: Decodable {
            let head: String
            let base: String
            let start: String?
            let createdAt: String

            enum CodingKeys: String, CodingKey {
                case head = "head_commit_sha", base = "base_commit_sha", start = "start_commit_sha", createdAt = "created_at"
            }
        }

        guard let target = request.evidenceTarget else { return nil }
        let versions: [Version] = try await mergeRequestAPI(
            "/projects/\(request.projectID)/merge_requests/\(request.iid)/versions?per_page=1", host: host)
        guard let latest = versions.first, EvidenceContext.sameHead(request.sha, latest.head), latest.base == target.base,
              request.diffRefs?.startSHA.map({ $0 == latest.start }) != false else { return nil }
        return MergeRequestReviewHistory.date(latest.createdAt)
    }

    private struct ApprovalDiffVersion: Decodable {
        let id: Int?
        let head: String
        let createdAt: String
        enum CodingKeys: String, CodingKey { case id; case head = "head_commit_sha"; case createdAt = "created_at" }
    }

    private func approvedDiffVersion(projectID: Int, iid: Int, approvedAt: Date, host: String) async throws -> ApprovalDiffVersion? {
        let versions: [ApprovalDiffVersion] = try await fetchMergeRequestPages(
            "/projects/\(projectID)/merge_requests/\(iid)/versions?per_page=100", host: host)
        let dated = versions.compactMap { version in
            MergeRequestReviewHistory.date(version.createdAt).map { (version: version, date: $0) }
        }
        guard dated.count == versions.count,
              let newest = dated.lazy.filter({ $0.date <= approvedAt }).map(\.date).max() else { return nil }
        let matching = dated.filter { $0.date == newest }
        guard matching.count == 1, let version = matching.first?.version, CodeHostService.isFullGitSHA(version.head) else { return nil }
        return version
    }

    func fetchReviewHead(projectID: Int, iid: Int, approvedAt: Date, host: String) async throws -> String? {
        try await approvedDiffVersion(projectID: projectID, iid: iid, approvedAt: approvedAt, host: host)?.head
    }

    func fetchApprovedReviewDiff(projectID: Int, iid: Int, approvedAt: Date, head: String, host: String) async throws -> Data {
        guard let version = try await approvedDiffVersion(projectID: projectID, iid: iid, approvedAt: approvedAt, host: host),
              version.head == head, let id = version.id, id > 0 else { throw ReviewReadService.Error.unavailable }
        return try await mergeRequestAPI("/projects/\(projectID)/merge_requests/\(iid)/versions/\(id)", host: host) { data in
            let result = try JSONDecoder().decode(ApprovalDiffVersion.self, from: data)
            guard result.id == id, result.head == head,
                  let details = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  details["diffs"] is [[String: Any]] else { throw ReviewReadService.Error.unavailable }
            let fields: Set<String> = ["head_commit_sha", "base_commit_sha", "start_commit_sha", "diffs", "state", "real_size"]
            return try JSONSerialization.data(withJSONObject: details.filter { fields.contains($0.key) })
        }
    }

    func fetchClosingIssues(projectID: Int, iid: Int, host: String) async throws -> [RemoteMRIssue] {
        guard projectID > 0, iid > 0 else { throw GlabError.decoding("Invalid merge request identity") }
        let issues: [GitLabClosingIssue] = try await fetchMergeRequestPages(
            "/projects/\(projectID)/merge_requests/\(iid)/closes_issues", host: host)
        return issues.compactMap(\.displayIssue)
    }

    func fetchReviewSourceFile(projectID: Int, path: String, head: String, host: String) async throws -> Data {
        guard projectID > 0 else { throw CancellationError() }
        let encoded = try Self.encodeRepositoryFilePath(path, ref: head)
        return try await mergeRequestAPI("/projects/\(projectID)/repository/files/\(encoded)/raw?ref=\(head)",
            host: host, decode: { $0 })
    }

    func fetchIssueCandidates(for request: GitLabMergeRequest, host: String) async throws -> [MRIssueCandidate] {
        guard request.projectID > 0, request.iid > 0, request.webURL.isGitLabMergeRequest(host: host, iid: request.iid)
        else { throw GlabError.decoding("Invalid merge request identity") }
        if let relations = try? await fetchWorkItemRelations(for: request, host: host) {
            return relations
        }
        try Task.checkCancellation()
        let endpoint = "/projects/\(request.projectID)/merge_requests/\(request.iid)"
        async let closing = fetchLegacyIssueCandidates("\(endpoint)/closes_issues", request: request, host: host, relation: .closing)
        async let related = fetchLegacyIssueCandidates("\(endpoint)/related_issues", request: request, host: host, relation: .related)
        let (closingIssues, relatedIssues) = try await (closing, related)
        return closingIssues + relatedIssues
    }

    func resolveIssueLinks(_ issues: [RemoteMRIssue], for request: GitLabMergeRequest, host: String) async -> [RemoteMRIssue] {
        guard issues.contains(where: { $0.linkURL == nil }), request.projectID > 0, request.iid > 0,
              service.resolvedHost == host, request.webURL.isGitLabMergeRequest(host: host, iid: request.iid) else { return issues }
        let revision = service.accountRevision
        let source = MRIssueAssessor.Input(request: request)
        let text = source.title + "\n" + source.description
        let references = text.matches(of: /(?:^|[^\w.\/#\\%-])(((?:[\w.-]+\/)*[\w.-]*)#([1-9][0-9]*))(?![\w\/#-]|\.\w|\]\()/)
        var resolved = issues
        for (index, issue) in issues.enumerated() where issue.linkURL == nil {
            guard !Task.isCancelled, revision == service.accountRevision else { return issues }
            guard let match = references.first(where: { $0.output.1 == issue.reference })?.output,
                  let iid = Int(match.3),
                  let project = Self.issueProject(match.2, in: request) else { continue }
            do {
                let response: GitLabClosingIssue = try await mergeRequestAPI("/projects/\(project.id)/issues/\(iid)",
                    host: host, timeout: 8)
                guard !Task.isCancelled, revision == service.accountRevision else { return issues }
                guard response.iid == iid, let projectID = response.projectID, projectID > 0,
                      Int(project.id).map({ $0 == projectID }) ?? true,
                      let url = response.displayIssue?.linkURL,
                      Self.matchesIssueLink(url, projectPath: project.path, iid: iid, mergeRequest: request.webURL) else { continue }
                resolved[index] = .init(reference: issue.reference, title: issue.title, url: url)
            } catch let GlabError.nonZeroExit(_, diagnostic) where
                GlabError.hasHTTPStatus(403, in: diagnostic) || GlabError.hasHTTPStatus(404, in: diagnostic) {
                continue
            } catch {
                break
            }
        }
        return !Task.isCancelled && revision == service.accountRevision ? resolved : issues
    }

    private static func issueProject(_ qualifier: Substring, in request: GitLabMergeRequest) -> (id: String, path: String)? {
        let mergeRequestProject = request.webURL.gitLabProjectPath
        guard !mergeRequestProject.isEmpty else { return nil }
        if qualifier.isEmpty { return (String(request.projectID), mergeRequestProject) }
        let path = qualifier.contains("/") ? String(qualifier)
            : (mergeRequestProject.split(separator: "/").dropLast() + [qualifier]).joined(separator: "/")
        guard path.split(separator: "/").allSatisfy({ $0 != "." && $0 != ".." }) else { return nil }
        if path == mergeRequestProject { return (String(request.projectID), path) }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._"))
        return path.addingPercentEncoding(withAllowedCharacters: allowed).map { ($0, path) }
    }

    private static func matchesIssueLink(_ url: URL, projectPath: String, iid: Int, mergeRequest: URL) -> Bool {
        let defaultPort = mergeRequest.scheme == "https" ? 443 : 80
        guard url.scheme == mergeRequest.scheme, url.host?.lowercased() == mergeRequest.host?.lowercased(),
              (url.port ?? defaultPort) == (mergeRequest.port ?? defaultPort),
              let issue = url.path.wholeMatch(of: /\/(.+?)\/(?:-\/)?(?:issues|work_items)\/([1-9][0-9]*)\/?/),
              Int(issue.2) == iid else { return false }
        return issue.1 == projectPath || issue.1.hasSuffix("/\(projectPath)")
    }

    func fetchIssueReferencedMergeRequests(for request: GitLabMergeRequest, host: String) async throws -> [GitLabMergeRequest] {
        // A local !123 reference stays in the MR's project. Ignore qualified references and deduplicate before fetching.
        let text = String(request.title.prefix(300)) + "\n" + String((request.description ?? "").prefix(6_000))
        let matches = text.matches(of: /(?:^|[^\w\/!])!([1-9][0-9]*)\b/)
        var seen = Set([request.iid])
        let ids = matches.compactMap { Int($0.1) }.filter { seen.insert($0).inserted }.prefix(2)
        var results: [GitLabMergeRequest] = []
        for iid in ids {
            try Task.checkCancellation()
            do {
                let related = try await fetchMergeRequest(projectID: request.projectID, iid: iid, host: host)
                if related.webURL.isGitLabMergeRequest(host: host, iid: iid) { results.append(related) }
            } catch let GlabError.nonZeroExit(_, diagnostic) where
                GlabError.hasHTTPStatus(403, in: diagnostic) || GlabError.hasHTTPStatus(404, in: diagnostic) {
                continue
            }
        }
        return results
    }

    private func fetchLegacyIssueCandidates(_ endpoint: String, request: GitLabMergeRequest, host: String,
                                            relation: MRIssueCandidate.Relation) async throws -> [MRIssueCandidate] {
        let data = try await readMergeRequestAPIResponse(endpoint, host: host, arguments: ["--paginate"], timeout: 15,
                                                         authorizeLaunch: nil)
        return try await Self.decodeLegacyIssueCandidates(data, request: request, relation: relation)
    }

    private nonisolated static func decodeLegacyIssueCandidates(_ data: Data, request: GitLabMergeRequest,
                                                               relation: MRIssueCandidate.Relation) async throws -> [MRIssueCandidate] {
        try GlabPaginatedJSON.decode(GitLabClosingIssue.self, from: data).compactMap { $0.candidate(in: request, relation: relation) }
    }

    private func fetchWorkItemRelations(for request: GitLabMergeRequest, host: String) async throws -> [MRIssueCandidate]? {
        let query = """
        query MergeTetherWorkItems($projectPath: ID!, $iid: String!) {
          project(fullPath: $projectPath) {
            mergeRequest(iid: $iid) {
              workItemRelations(first: 100) {
                nodes { linkType workItem { iid title webUrl description } }
              }
            }
          }
        }
        """
        // Fixed query with variables. This path can only read work item relations.
        let data = try await readMergeRequestAPIResponse("graphql", host: host,
            arguments: ["--raw-field", "query=\(query)", "--raw-field", "projectPath=\(request.webURL.gitLabProjectPath)",
                        "--raw-field", "iid=\(request.iid)"], timeout: 15, authorizeLaunch: nil)
        return try await Self.decodeWorkItemRelations(data)
    }

    private nonisolated static func decodeWorkItemRelations(_ data: Data) async throws -> [MRIssueCandidate]? {
        struct Envelope: Decodable {
            let data: Data?
            struct Data: Decodable { let project: Project? }
            struct Project: Decodable { let mergeRequest: MergeRequest? }
            struct MergeRequest: Decodable { let workItemRelations: Connection? }
            struct Connection: Decodable { let nodes: [Node] }
            struct Node: Decodable {
                let linkType: String
                let workItem: WorkItem?
                struct WorkItem: Decodable {
                    let iid: String
                    let title: String
                    let webUrl: URL?
                    let description: String?
                }
            }
        }
        let response = try JSONDecoder().decode(Envelope.self, from: data)
        return response.data?.project?.mergeRequest?.workItemRelations?.nodes.compactMap { node in
            guard let item = node.workItem, let iid = Int(item.iid), iid > 0 else { return nil }
            let issue = RemoteMRIssue(reference: "#\(iid)", title: GitLabClosingIssue.singleLine(item.title, limit: 160), url: item.webUrl)
            let relation: MRIssueCandidate.Relation = switch node.linkType.uppercased() {
            case "CLOSES": .closing
            case "RELATED": .related
            default: .mentioned
            }
            return .init(issue: .init(reference: issue.reference, title: issue.title, url: issue.linkURL),
                         relation: relation, description: item.description)
        }
    }

    func fetchFileSHA256(projectID: Int, path: String, ref: String, host: String) async throws -> String {
        struct File: Decodable {
            let filePath: String
            let encoding: String
            let content: String
            enum CodingKeys: String, CodingKey { case filePath = "file_path"; case encoding, content }
        }
        let encoded = try Self.encodeRepositoryFilePath(path, ref: ref)
        let file: File = try await mergeRequestAPI("/projects/\(projectID)/repository/files/\(encoded)?ref=\(ref)", host: host)
        let base64 = file.content.components(separatedBy: .whitespacesAndNewlines).joined()
        guard file.filePath == path, file.encoding == "base64", let bytes = Data(base64Encoded: base64) else {
            throw GlabError.decoding("Could not verify the remote source file")
        }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private static func encodeRepositoryFilePath(_ path: String, ref: String) throws -> String {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard !path.isEmpty, !path.hasPrefix("/"), !path.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
              CodeHostService.isFullGitSHA(ref), let encoded = path.addingPercentEncoding(withAllowedCharacters: unreserved) else {
            throw GlabError.decoding("Invalid remote source evidence")
        }
        return encoded
    }

    func fetchMergeRequestApprovalState(
        projectID: Int,
        iid: Int,
        host: String
    ) async throws -> GitLabMergeRequestApprovalState {
        try await mergeRequestAPI("/projects/\(projectID)/merge_requests/\(iid)/approval_state", host: host)
    }

    func projectRequiresResolvedDiscussions(projectID: Int, host: String) async throws -> Bool {
        struct Project: Decodable {
            let onlyAllowMergeIfAllDiscussionsAreResolved: Bool

            enum CodingKeys: String, CodingKey {
                case onlyAllowMergeIfAllDiscussionsAreResolved = "only_allow_merge_if_all_discussions_are_resolved"
            }
        }

        let project: Project = try await mergeRequestAPI("/projects/\(projectID)", host: host)
        return project.onlyAllowMergeIfAllDiscussionsAreResolved
    }

    func fetchOwnDraftNotes(projectID: Int, iid: Int, host: String, userID: Int) async throws -> [GitLabDraftNote] {
        let drafts: [GitLabDraftNote] = try await fetchMergeRequestPages(
            "/projects/\(projectID)/merge_requests/\(iid)/draft_notes?per_page=100", host: host
        )
        return drafts.filter { $0.authorID == userID }
    }

    func createDraftReply(projectID: Int, iid: Int, host: String, userID: Int, discussionID: String, body: String,
                          shouldProceed: @escaping @MainActor @Sendable () -> Bool) async throws -> GitLabDraftNote {
        guard projectID > 0, iid > 0, userID > 0, !discussionID.isEmpty,
              !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !DraftPublicationRisk.hasQuickAction(in: body) else { throw CancellationError() }
        let draft: GitLabDraftNote = try await mergeRequestWriteAPI(
            "/projects/\(projectID)/merge_requests/\(iid)/draft_notes", host: host,
            arguments: ["--method", "POST", "--raw-field", "note=\(body)",
                "--raw-field", "in_reply_to_discussion_id=\(discussionID)", "--field", "resolve_discussion=false"],
            timeout: 30, shouldProceed: shouldProceed
        )
        guard (draft.id ?? 0) > 0, draft.authorID == userID, draft.discussionID == discussionID,
              draft.note == body, AutomaticPublicationPolicy.safeForAutomaticPublication(draft) else {
            throw GlabError.decoding("Unexpected private draft reply response")
        }
        return draft
    }

    /// Selective publication avoids sending unrelated human replies in the same review.
    func publishDraftNote(projectID: Int, iid: Int, draftID: Int, host: String, expected: GitLabDraftNote?, head: String?, shouldProceed: @escaping @MainActor @Sendable () -> Bool) async throws {
        struct NoContent: Decodable {}
        let _: NoContent = try await mergeRequestWriteAPI(
            "/projects/\(projectID)/merge_requests/\(iid)/draft_notes/\(draftID)/publish",
            host: host, arguments: ["--method", "PUT"], timeout: 30, shouldProceed: shouldProceed, decode: { _ in NoContent() }
        )
    }

    func deleteDraftNote(projectID: Int, iid: Int, draftID: Int, host: String, expected: GitLabDraftNote?, shouldProceed: @escaping @MainActor @Sendable () -> Bool) async throws {
        struct NoContent: Decodable {}
        let _: NoContent = try await mergeRequestWriteAPI(
            "/projects/\(projectID)/merge_requests/\(iid)/draft_notes/\(draftID)",
            host: host, arguments: ["--method", "DELETE"], timeout: 30, shouldProceed: shouldProceed, decode: { _ in NoContent() }
        )
    }

    func updateDraftNote(_ draft: GitLabDraftNote, body: String, projectID: Int, iid: Int, host: String,
                         shouldProceed: @escaping @MainActor @Sendable () -> Bool) async throws -> GitLabDraftNote {
        guard projectID > 0, iid > 0, let draftID = draft.id, draftID > 0,
              DraftRegenerationGeneratedDraft.isValidBody(body) else { throw CancellationError() }
        let updated: GitLabDraftNote = try await mergeRequestWriteAPI(
            "/projects/\(projectID)/merge_requests/\(iid)/draft_notes/\(draftID)",
            host: host, arguments: ["--method", "PUT", "--raw-field", "note=\(body)"],
            timeout: 30, shouldProceed: shouldProceed
        )
        guard updated.matchesBodyUpdate(draft.replacingBody(body)) else {
            throw GlabError.decoding("Unexpected private draft update response")
        }
        return updated
    }

    /// Read stable account metadata rather than inferring identity from names or AI-like prose.
    func feedbackAccountKind(userID: Int, host: String) async throws -> AuthorFeedbackPolicy.AccountKind {
        struct Account: Decodable {
            let id: Int
            let bot: Bool?
            let userType: String?
            enum CodingKeys: String, CodingKey { case id, bot; case userType = "user_type" }
        }
        guard userID > 0 else { return .unknown }
        let revision = service.accountRevision, username = service.currentUsername
        let account: Account = try await mergeRequestAPI("/users/\(userID)", host: host)
        guard account.id == userID, let username, service.resolvedHost == host, service.currentUsername == username,
              EvidenceContext.sameAccountRevision(revision, service.accountRevision), !Task.isCancelled else { return .unknown }
        let kind = AuthorFeedbackPolicy.AccountKind.classify(bot: account.bot, userType: account.userType)
        service.notifyFeedbackAccountKind(userID: userID, kind: kind, host: host, username: username, accountRevision: revision)
        return kind
    }

    func isNativeReviewAssistant(userID: Int, host: String) async throws -> Bool {
        struct User: Decodable { let id: Int; let username: String; let bot: Bool? }
        let user: User = try await mergeRequestAPI("/users/\(userID)", host: host)
        return user.id == userID && user.bot == true && user.username.lowercased() == "gitlabduo"
    }

    func submitMergeRequestApproval(projectID: Int, iid: Int, host: String, userID: Int,
                                            change: ReviewApprovalChange,
                                            willSubmit: (() -> Void)?,
                                            shouldProceed: @escaping @MainActor @Sendable () -> Bool) async throws -> MergeRequestApprovalProgress? {
        let currentUser: GitLabAuthenticatedUser = try await mergeRequestAPI("/user", host: host)
        guard currentUser.id == userID else { throw GlabError.notAuthenticated }
        let headToApprove = change.headToApprove
        if case let .withdraw(requestToUnapprove) = change {
            // GitLab accepts a SHA for approval only, so read the revision again before removal.
            let current = try await fetchMergeRequest(projectID: projectID, iid: iid, host: host)
            guard current.state == .opened, MRAttentionRecord.sameContext(current, requestToUnapprove) else {
                throw CancellationError()
            }
        }
        guard shouldProceed() else { throw CancellationError() }
        let operation = headToApprove == nil ? "unapprove" : "approve"
        var arguments = ["--method", "POST"]
        if let headToApprove { arguments += ["--raw-field", "sha=\(headToApprove)"] }
        willSubmit?()
        let result: GitLabMergeRequestApprovalCounts = try await mergeRequestWriteAPI(
            "/projects/\(projectID)/merge_requests/\(iid)/\(operation)",
            host: host, arguments: arguments, timeout: 30, shouldProceed: shouldProceed)
        guard let approverIDs = result.approverIDs, approverIDs.contains(userID) == (headToApprove != nil) else {
            throw GlabError.decoding("GitLab did not confirm the approval change")
        }
        return result.progress(projectID: projectID, iid: iid)
    }

    func readDiscussions(projectID: Int, iid: Int, host: String, timeout: TimeInterval) async throws -> [GitLabMergeRequestDiscussion] {
        try await fetchMergeRequestPages("/projects/\(projectID)/merge_requests/\(iid)/discussions?per_page=100",
                                         host: host, timeout: timeout)
    }

    func fetchReviewAssignedMergeRequests(userID: Int, host: String) async throws -> [GitLabMergeRequest] {
        try await boardRequests(
            "scope=all&state=opened&reviewer_id=\(userID)&per_page=100",
            host: host
        )
    }

    func fetchMergeRequestReviewers(projectID: Int, iid: Int, host: String) async throws -> [GitLabMergeRequestReviewer] {
        try await fetchMergeRequestPages(
            "/projects/\(projectID)/merge_requests/\(iid)/reviewers?per_page=100",
            host: host
        )
    }

    func activeHumanReviewerUsername(userID: Int, host: String) async throws -> String? {
        struct Reviewer: Decodable {
            let id: Int
            let username: String
            let bot: Bool?
            let state: String
            let userType: String?
            enum CodingKeys: String, CodingKey { case id, username, bot, state; case userType = "user_type" }
        }
        guard userID > 0, service.resolvedHost == host, let username = service.currentUsername else { return nil }
        let revision = service.accountRevision
        let user: Reviewer = try await mergeRequestAPI("/users/\(userID)", host: host)
        guard !Task.isCancelled, service.resolvedHost == host, service.currentUsername == username, EvidenceContext.sameAccountRevision(revision, service.accountRevision),
              user.id == userID, AuthorFeedbackPolicy.AccountKind.classify(bot: user.bot, userType: user.userType) == .regular,
              user.state == "active", !user.username.isEmpty else { return nil }
        return user.username
    }

    func requestReReview(of request: GitLabMergeRequest, userID: Int,
                         host: String, shouldProceed: @escaping @MainActor @Sendable () -> Bool) async throws {
        struct Response: Decodable {
            struct Payload: Decodable {
                struct Request: Decodable { let iid: String }
                let mergeRequest: Request?
                let errors: [String]
            }
            struct Data: Decodable {
                let mergeRequestReviewerRereview: Payload?
            }
            struct Failure: Decodable { let message: String }
            let data: Data?
            let errors: [Failure]?
        }
        let query = """
            mutation($projectPath: ID!, $iid: String!, $userId: UserID!) {
              mergeRequestReviewerRereview(input: {projectPath: $projectPath, iid: $iid, userId: $userId}) {
                mergeRequest { iid } errors
              }
            }
            """
        let result: Response = try await mergeRequestWriteAPI(
            "graphql", host: host, arguments: [
                "--raw-field", "query=\(query)", "--raw-field", "projectPath=\(request.webURL.gitLabProjectPath)",
                "--raw-field", "iid=\(request.iid)", "--raw-field", "userId=gid://gitlab/User/\(userID)"
            ], shouldProceed: shouldProceed
        )
        let payload = result.data?.mergeRequestReviewerRereview
        guard result.errors?.isEmpty != false, let payload, payload.errors.isEmpty,
              payload.mergeRequest?.iid == String(request.iid) else {
            throw GlabError.decoding("GitLab did not confirm the review request")
        }
    }

    func fetchPipelineFailedJobs(projectID: Int, pipelineID: Int, host: String) async throws -> [GitLabPipelineJob] {
        try await fetchMergeRequestPages(
            "/projects/\(projectID)/pipelines/\(pipelineID)/jobs?scope=failed&per_page=100",
            host: host
        )
    }

    func fetchActiveMergeTrainIIDs(projectID: Int, host: String) async throws -> Set<Int> {
        struct TrainEntry: Decodable {
            struct Request: Decodable {
                let iid: Int
                let projectID: Int

                enum CodingKeys: String, CodingKey {
                    case iid
                    case projectID = "project_id"
                }
            }

            let mergeRequest: Request

            enum CodingKeys: String, CodingKey {
                case mergeRequest = "merge_request"
            }
        }

        let entries: [TrainEntry] = try await fetchMergeRequestPages(
            "/projects/\(projectID)/merge_trains?scope=active&per_page=100",
            host: host
        )
        return Set(entries.compactMap { $0.mergeRequest.projectID == projectID ? $0.mergeRequest.iid : nil })
    }

    func branchRequests(projectID: Int, branch: String, host: String) async throws -> [GitLabMergeRequest] {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let encoded = branch.addingPercentEncoding(withAllowedCharacters: allowed) else { throw CancellationError() }
        return try await fetchMergeRequestPages(
            "/projects/\(projectID)/merge_requests?state=all&scope=all&source_branch=\(encoded)&per_page=100", host: host)
    }

    /// A dependency without its nested MR is inaccessible, rather than absent.
    func fetchMergeRequestDependencySnapshot(projectID: Int, iid: Int, host: String) async throws -> GitLabMRDependencySnapshot {
        struct Dependency: Decodable {
            let blockingMergeRequest: GitLabMergeRequest?
            enum CodingKeys: String, CodingKey { case blockingMergeRequest = "blocking_merge_request" }
        }
        let dependencies: [Dependency] = try await fetchMergeRequestPages(
            "/projects/\(projectID)/merge_requests/\(iid)/blocks?per_page=100", host: host
        )
        return .init(requests: dependencies.compactMap(\.blockingMergeRequest),
                     hasHiddenDependency: dependencies.contains { $0.blockingMergeRequest == nil })
    }

    func fetchProjectDefaultBranch(projectID: Int, host: String) async throws -> String? {
        struct Project: Decodable {
            let defaultBranch: String?

            enum CodingKeys: String, CodingKey {
                case defaultBranch = "default_branch"
            }
        }

        let project: Project = try await mergeRequestAPI("/projects/\(projectID)", host: host)
        return project.defaultBranch
    }

    func resolveAutomationProject(path: String, host: String) async throws -> Int {
        struct Project: Decodable {
            let id: Int
            let path: String
            enum CodingKeys: String, CodingKey { case id; case path = "path_with_namespace" }
        }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let escaped = path.addingPercentEncoding(withAllowedCharacters: allowed), !escaped.isEmpty else {
            throw GlabError.decoding("Invalid GitLab project path")
        }
        let project: Project = try await mergeRequestAPI("/projects/\(escaped)", host: host)
        guard project.id > 0, project.path == path else { throw GlabError.decoding("GitLab returned a different project") }
        return project.id
    }

    func fetchBranchHeadSHA(projectID: Int, branch: String, host: String) async throws -> String {
        struct Branch: Decodable {
            struct Commit: Decodable {
                let id: String
            }

            let commit: Commit
        }

        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard !branch.isEmpty, let encodedBranch = branch.addingPercentEncoding(withAllowedCharacters: unreserved) else {
            throw GlabError.decoding("GitLab did not provide a branch name")
        }
        let result: Branch = try await mergeRequestAPI(
            "/projects/\(projectID)/repository/branches/\(encodedBranch)",
            host: host
        )
        guard CodeHostService.isFullGitSHA(result.commit.id) else {
            throw GlabError.decoding("GitLab did not provide a full branch SHA")
        }
        return result.commit.id
    }

    func submitMerge(_ current: GitLabMergeRequest, headSHA: String, host: String, action: MergeSubmissionAction,
                     expectedPolicy: GitLabMergeActionPolicy?, beforeWrite: @MainActor () throws -> Void,
                     shouldProceed permitsWrite: @escaping CodeHostAuthorization) async throws -> MergeSubmissionState {
        let projectID = current.projectID, iid = current.iid
        struct MergeResult: Decodable {
            let projectID: Int
            let iid: Int
            let state: GitLabMergeRequestState

            enum CodingKeys: String, CodingKey {
                case projectID = "project_id"
                case iid, state
            }
        }

        try Task.checkCancellation()
        guard permitsWrite() else { throw CancellationError() }
        try beforeWrite()
        if action == .enqueue {
            let usesTrain = expectedPolicy?.usesMergeTrain == true
            let endpoint = usesTrain ? "/projects/\(projectID)/merge_trains/merge_requests/\(iid)"
                : "/projects/\(projectID)/merge_requests/\(iid)/merge"
            let _: Data = try await mergeRequestWriteAPI(endpoint, host: host,
                arguments: ["--method", usesTrain ? "POST" : "PUT", "--raw-field", "sha=\(headSHA)", "--field", "auto_merge=true"],
                timeout: 30, shouldProceed: permitsWrite, decode: { $0 })
            let updated = try await fetchMergeRequest(projectID: projectID, iid: iid, host: host)
            guard updated.projectID == projectID, updated.iid == iid, EvidenceContext.sameHead(headSHA, updated.sha),
                  updated.webURL == current.webURL, updated.sourceBranch == current.sourceBranch,
                  updated.targetBranch == current.targetBranch, updated.sourceProjectID == current.sourceProjectID,
                  updated.targetProjectID == current.targetProjectID else {
                throw GlabError.decoding("GitLab merge queue context changed")
            }
            let outcome = try await observedMergeSubmission(updated, action: action, host: host, usesMergeTrain: usesTrain)
            if outcome == .none, usesTrain,
               let conflict = try await service.fetchMergeTrainPreparationConflict(updated, host: host) { throw conflict }
            guard outcome == .merged || outcome.isDelegated else {
                throw GlabError.decoding("GitLab did not confirm the merge queue request")
            }
            return outcome
        }
        let result: MergeResult = try await mergeRequestWriteAPI(
            "/projects/\(projectID)/merge_requests/\(iid)/merge",
            host: host,
            arguments: ["--method", "PUT", "--raw-field", "sha=\(headSHA)"],
            timeout: 30, shouldProceed: permitsWrite
        )
        guard result.projectID == projectID, result.iid == iid, result.state == .merged else {
            throw GlabError.decoding("GitLab did not confirm the merge")
        }
        return .merged
    }

    private func fetchMergeRequestPages<Item: Decodable>(_ endpoint: String, host: String, timeout: TimeInterval = 45) async throws -> [Item] {
        try await mergeRequestAPI(
            endpoint,
            host: host,
            arguments: ["--paginate"],
            timeout: timeout,
            decode: { try GlabPaginatedJSON.decode(Item.self, from: $0) }
        )
    }

}
