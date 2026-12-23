import Foundation
import Testing
@testable import MergeTether

/// Stateful gh boundary for workflow tests. All review writes arrive as the same
/// JSON files, variables and authorization closures used by the real adapter.
@MainActor
final class InMemoryGitHub {
    typealias JSON = [String: Any]
    enum Failure: Error { case offline, unexpected, stale }

    var host = "code.example.test"
    var login = "reviewer"
    var userID = 9
    let project = 7
    let iid = 13
    var head = String(repeating: "a", count: 40)
    var base = String(repeating: "b", count: 40)
    var branch = "main"
    var isOpen = true
    var isDraft = false
    var queueEnabled = false
    var queued = false
    var autoMerge = false
    var merged = false
    var searches: [String] = []
    var requested: [String] = []
    var authorID = 4
    var checkState = "SUCCESS"
    var pendingReview: Int? = 80
    var summary = ""
    var nextID = 500
    var threads: [JSON] = []
    var publishedReviews: [JSON] = []
    var dismissals: [JSON] = []
    var issues: [JSON] = []
    var operations: [String] = []
    var submitted: [[String]] = []
    var offline = false
    var signedIn = true
    var stopAfter: String?
    var afterWrite: ((String) throws -> Void)?
    var onRead: ((String) throws -> Void)?
    var additionalEndpoint: ((String, [String], JSON?) throws -> Any)?
    var pullListingResponse: (([String]) throws -> Any)?
    var organizationAccessResponse: ((String) throws -> Any)?
    var transformPull: ((inout JSON) -> Void)?
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let date = "2026-03-20T13:00:00Z"
    var store: GitHubDraftStore {
        .init(directory: directory, key: .init(host: host, userID: userID, projectID: project, iid: iid))
    }

    var actor: JSON { ["login": login, "databaseId": userID] }
    var repository: JSON { ["id": "repo", "databaseId": project, "nameWithOwner": "org/example",
        "viewerPermission": "WRITE", "viewerDefaultMergeMethod": "SQUASH", "squashMergeAllowed": true, "autoMergeAllowed": true] }
    var url: URL { URL(string: "https://\(host)/org/example/pull/\(iid)")! }
    func cleanup() { try? FileManager.default.removeItem(at: directory) }

    func connect() async throws -> CodeHostService {
        let service = CodeHostService(provider: .gitHub) { [self] tool, arguments, env, _, authorization in
            guard tool.path == "/fixture/gh", arguments.count >= 4, Array(arguments.prefix(3)) == ["api", "--hostname", host],
                  env["GH_TOKEN"] == nil else { throw Failure.unexpected }
            if offline { throw Failure.offline }
            let target = arguments[3]
            requested.append(target)
            if !signedIn {
                return .init(stdout: Data(), stderr: "To get started with GitHub CLI, please run: gh auth login", exitCode: 4)
            }
            var payload: JSON?
            if let i = arguments.firstIndex(of: "--input") {
                let file = URL(fileURLWithPath: arguments[i+1])
                payload = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? JSON
            }
            if arguments.contains("--method") {
                guard authorization?() == true else { throw Failure.stale }
            } else {
                guard authorization == nil else { throw Failure.unexpected }
                try onRead?(target)
            }
            let result: Any
            switch target {
            case "user": result = ["id": userID, "login": login] as JSON
            case "repositories/7", "repos/org/example":
                result = ["id": project, "node_id": "repo", "full_name": "org/example", "default_branch": "main", "size": 20] as JSON
            case "graphql":
                if let payload {
                    result = try mutate(payload)
                } else if let query = arguments.first(where: { $0.hasPrefix("query=") }) {
                    if query.contains("query Inbox(") {
                        guard let search = arguments.first(where: { $0.hasPrefix("search=") }) else { throw Failure.unexpected }
                        searches.append(String(search.dropFirst(7)))
                        result = try pullListingResponse?(arguments) ?? ["data": ["viewer": actor, "search": connection([pull()])]]
                    } else if query.contains("query BoardOrganizationAccess(") {
                        guard let login = arguments.first(where: { $0.hasPrefix("login=") })?.dropFirst(6) else {
                            throw Failure.unexpected
                        }
                        result = try organizationAccessResponse?(String(login)) ?? ["data": ["viewer": actor,
                            "organization": ["login": String(login), "repositories": ["totalCount": 1]] as JSON]]
                    } else if query.contains("query RepositoryPulls(") {
                        guard arguments.contains("repo=repo") else { throw Failure.unexpected }
                        result = try pullListingResponse?(arguments) ?? ["data": ["viewer": actor,
                            "node": ["databaseId": project, "pullRequests": connection([pull()])] as JSON]]
                    } else if query.contains("query Pull(") {
                        guard arguments.contains("repository=repo"), arguments.contains("number=13") else { throw Failure.unexpected }
                        let pull = pull(pendingReviewsOnly: query.contains("states:[PENDING]"))
                        result = ["data": ["viewer": actor, "node": ["databaseId": project, "pullRequest": pull] as JSON]]
                    } else if let additionalEndpoint {
                        result = try additionalEndpoint(target, arguments, payload)
                    } else { throw Failure.unexpected }
                } else { throw Failure.unexpected }
            default:
                guard let additionalEndpoint else { throw Failure.unexpected }
                result = try additionalEndpoint(target, arguments, payload)
            }
            if let output = result as? ProcessRunner.Output { return output }
            if let data = result as? Data { return .init(stdout: data, stderr: "", exitCode: 0) }
            return .init(stdout: try JSONSerialization.data(withJSONObject: result), stderr: "", exitCode: 0)
        }
        let tool = URL(fileURLWithPath: "/fixture/gh")
        service.resolvedHost = host
        service.glabPath = tool
        service.githubState.draftDirectory = directory
        if let error = await service.api.authenticate(executable: tool) { throw error }
        return service
    }

    func drafts(_ service: CodeHostService) async throws -> [ReviewDraft] {
        try await service.fetchOwnDraftNotes(projectID: project, iid: iid, host: host, userID: userID)
    }

    func publish(_ selection: [ReviewDraft], using service: CodeHostService,
                 authorize: @escaping CodeHostAuthorization = { true }) async throws {
        try await service.api.publishSelection(selection, projectID: project, iid: iid, host: host, head: head,
                                               shouldProceed: authorize)
    }

    func connection(_ nodes: [JSON]) -> JSON {
        ["totalCount": nodes.count, "pageInfo": ["hasNextPage": false], "nodes": nodes]
    }

    func comments(_ index: Int) -> [JSON] {
        (threads[index]["comments"] as? JSON)?["nodes"] as? [JSON] ?? []
    }

    func inline(_ id: Int, _ body: String, line: Int = 8, side: String = "RIGHT", start: Int? = nil,
                submitted: Bool = false, subject: String = "LINE") {
        var thread: JSON = ["id": "thread\(id)", "isResolved": false, "viewerCanResolve": true, "isOutdated": false,
                            "path": "File.swift", "subjectType": subject, "diffSide": side,
                            "comments": connection([comment(id, body, submitted: submitted)])]
        if subject != "FILE" { thread["line"] = line }
        if let start { thread["startLine"] = start; thread["startDiffSide"] = side }
        threads.append(thread)
    }

    func comment(_ id: Int, _ body: String, submitted: Bool = false, parent: String? = nil) -> JSON {
        var value: JSON = ["id": "node\(id)", "fullDatabaseId": String(id), "body": body, "author": actor,
                           "createdAt": date, "updatedAt": date, "commit": ["oid": head], "originalCommit": ["oid": head],
                           "state": submitted ? "SUBMITTED" : "PENDING"]
        if let parent { value["replyTo"] = ["id": parent] }
        if !submitted, let pendingReview { value["pullRequestReview"] = ["id": "review\(pendingReview)"] }
        return value
    }

    var pending: [JSON] { threads.indices.flatMap { comments($0) }.filter { $0["state"] as? String == "PENDING" } }

    func review(_ id: Int, state: String = "PENDING") -> JSON {
        var value: JSON = ["id": "review\(id)", "fullDatabaseId": id, "body": summary, "author": actor,
                            "state": state, "updatedAt": date, "commit": ["oid": head], "comments": ["totalCount": pending.count]]
        if state != "PENDING" { value["submittedAt"] = date }
        return value
    }

    func pull(pendingReviewsOnly: Bool = false) -> JSON {
        let reviews = (pendingReviewsOnly ? [] : publishedReviews) + (pendingReview.map { [review($0)] } ?? [])
        let author: JSON = authorID == userID ? actor : ["login": "author", "databaseId": authorID]
        let commit: JSON = ["oid": head, "committedDate": date, "statusCheckRollup": ["id": "rollup", "state": checkState]]
        var value: JSON = [
            "id": "pr13", "number": iid, "title": "Feature", "body": "Details", "url": url.absoluteString,
            "state": merged ? "MERGED" : isOpen ? "OPEN" : "CLOSED", "headRefOid": head, "baseRefOid": base, "baseRefName": branch,
            "headRefName": "feature", "author": author, "isDraft": isDraft, "changedFiles": 1,
            "repository": repository, "headRepository": repository, "reviewRequests": connection([["requestedReviewer": actor]]),
            "assignees": connection([]), "labels": connection([["name": "backend"]]),
            "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "isInMergeQueue": queued, "isMergeQueueEnabled": queueEnabled,
            "commits": ["nodes": [["commit": commit]]], "comments": connection(issues),
            "reviewThreads": connection(threads), "reviews": connection(reviews), "timelineItems": connection(dismissals),
            "latestOpinionatedReviews": connection(publishedReviews.filter { ["APPROVED", "CHANGES_REQUESTED"].contains($0["state"] as? String ?? "") }),
            "viewerDidAuthor": authorID == userID
        ]
        if autoMerge { value["autoMergeRequest"] = ["enabledAt": date] }
        transformPull?(&value)
        if pendingReviewsOnly {
            value.removeValue(forKey: "comments")
            value.removeValue(forKey: "timelineItems")
        }
        return value
    }

    private func mutate(_ payload: JSON) throws -> JSON {
        guard let query = payload["query"] as? String,
              let name = query.components(separatedBy: "operation: ").last?.split(separator: "(").first.map(String.init),
              let input = (payload["variables"] as? JSON)?["input"] as? JSON,
              let mutationID = input["clientMutationId"] as? String else { throw Failure.unexpected }
        operations.append(name)
        var response: JSON = ["clientMutationId": mutationID]
        let body = input["body"] as? String ?? ""
        func setComment(_ id: String?, remove: Bool) throws {
            for i in threads.indices {
                var values = comments(i)
                guard let j = values.firstIndex(where: { $0["id"] as? String == id }) else { continue }
                guard values[j]["state"] as? String == "PENDING" else { throw Failure.unexpected }
                if remove { values.remove(at: j) }
                else {
                    values[j]["body"] = body
                    response["record"] = values[j]
                }
                if values.isEmpty { threads.remove(at: i) }
                else { threads[i]["comments"] = connection(values) }
                return
            }
            throw Failure.unexpected
        }
        switch name {
        case "deletePullRequestReviewComment":
            try setComment(input["id"] as? String, remove: true)
        case "updatePullRequestReviewComment":
            try setComment(input["pullRequestReviewCommentId"] as? String, remove: false)
        case "updatePullRequestReview":
            guard let pendingReview, input["pullRequestReviewId"] as? String == "review\(pendingReview)" else { throw Failure.unexpected }
            summary = body
            response["record"] = review(pendingReview)
        case "submitPullRequestReview":
            guard let id = pendingReview, input["pullRequestReviewId"] as? String == "review\(id)",
                  input["event"] as? String == "COMMENT", body == summary else { throw Failure.unexpected }
            submitted.append(pending.compactMap { $0["body"] as? String } + (summary.isEmpty ? [] : [summary]))
            response["record"] = review(id, state: "COMMENTED")
            publishedReviews.append(review(id, state: "COMMENTED"))
            for i in threads.indices {
                var items = comments(i)
                for j in items.indices { items[j]["state"] = "SUBMITTED" }
                threads[i]["comments"] = connection(items)
            }
            summary = ""
            pendingReview = nil
        case "addPullRequestReview":
            guard pendingReview == nil, input["commitOID"] as? String == head else { throw Failure.unexpected }
            nextID += 1
            if let event = input["event"] as? String, event == "APPROVE" {
                let value = review(nextID, state: "APPROVED")
                publishedReviews.append(value)
                response["record"] = value
            } else {
                pendingReview = nextID
                summary = body
                response["record"] = review(nextID)
            }
        case "addPullRequestReviewThread":
            guard let pendingReview, input["pullRequestReviewId"] as? String == "review\(pendingReview)" else { throw Failure.unexpected }
            nextID += 1
            inline(nextID, body, line: input["line"] as? Int ?? 0, side: input["side"] as? String ?? "RIGHT",
                   start: input["startLine"] as? Int, subject: input["subjectType"] as? String ?? "LINE")
            response["record"] = threads.last
        case "addPullRequestReviewThreadReply":
            guard let pendingReview, input["pullRequestReviewId"] as? String == "review\(pendingReview)",
                  let i = threads.firstIndex(where: { ($0["id"] as? String) == input["pullRequestReviewThreadId"] as? String }),
                  let original = comments(i).first?["id"] as? String else { throw Failure.unexpected }
            nextID += 1
            let reply = comment(nextID, body, parent: original)
            threads[i]["comments"] = connection(comments(i) + [reply])
            response["record"] = reply
        case "dismissPullRequestReview":
            guard let index = publishedReviews.firstIndex(where: { ($0["id"] as? String) == input["pullRequestReviewId"] as? String }),
                  publishedReviews[index]["state"] as? String == "APPROVED" else { throw Failure.unexpected }
            dismissals.append(["review": ["id": publishedReviews[index]["id"]!], "actor": actor,
                               "previousReviewState": "APPROVED", "createdAt": date])
            publishedReviews[index]["state"] = "DISMISSED"
            response["record"] = publishedReviews[index]
        case "markPullRequestReadyForReview":
            guard input["pullRequestId"] as? String == "pr13", isDraft else { throw Failure.unexpected }
            isDraft = false
            response["record"] = ["id": "pr13"]
        case "mergePullRequest", "enqueuePullRequest", "enablePullRequestAutoMerge":
            guard input["expectedHeadOid"] as? String == head, input["pullRequestId"] as? String == "pr13",
                  input["mergeMethod"] as? String == (queueEnabled ? nil : "SQUASH") else { throw Failure.unexpected }
            if name == "enqueuePullRequest" { queued = true }
            if name == "mergePullRequest" { merged = true }
            if name == "enablePullRequestAutoMerge" { autoMerge = true }
            response["record"] = ["id": "pr13", "state": merged ? "MERGED" : "OPEN"]
        case "resolveReviewThread":
            guard let i = threads.firstIndex(where: { ($0["id"] as? String) == input["threadId"] as? String }) else {
                throw Failure.unexpected
            }
            threads[i]["isResolved"] = true
        default: throw Failure.unexpected
        }
        if var record = response["record"] as? JSON, !query.contains("comments(first:") {
            record["comments"] = nil
            response["record"] = record
        }
        try afterWrite?(name)
        if stopAfter == name {
            offline = true
            stopAfter = nil
            throw Failure.offline
        }
        return ["data": ["operation": response]]
    }
}
