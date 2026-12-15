import Foundation
import MergeTetherRemote

extension TodoMonitorService {
    func canEditReviewers(of request: GitLabMergeRequest) -> Bool {
        guard let host = glab.resolvedHost, let username = glab.currentUsername else { return false }
        return request.isOpen && settings.owns(request, username: username)
            && request.webURL.isGitLabMergeRequest(host: host, iid: request.iid)
    }

    func selfReviewerRemoval(for request: GitLabMergeRequest) -> ReviewerChange? {
        guard let target = scopeTarget(projectID: request.projectID, iid: request.iid, url: request.webURL),
              [.opened, .closed, .merged].contains(request.state), !settings.owns(request, username: target.username),
              let reviewer = request.reviewers?.first(where: { $0.username == target.username }), reviewer.id > 0
        else { return nil }
        return .init(.remove, reviewerID: reviewer.id, username: reviewer.username)
    }

    func leaveReview(_ request: GitLabMergeRequest, accountRevision: UInt64) async -> RemoteCommandResult.Status {
        guard let removal = selfReviewerRemoval(for: request) else { return .changed }
        return await changeReviewers([removal], of: request, accountRevision: accountRevision)
    }

    func searchReviewers(of request: GitLabMergeRequest, query: String, accountRevision: UInt64) async throws -> [ReviewerCandidate] {
        guard canEditReviewers(of: request), let host = glab.resolvedHost, accountRevision == glab.accountRevision else {
            throw CancellationError()
        }
        let matches = try await glab.searchProjectReviewers(projectID: request.projectID, query: query, host: host)
        guard canEditReviewers(of: request), accountRevision == glab.accountRevision else { throw CancellationError() }
        return query.isEmpty ? matches.filter { $0.id != request.author.id } : matches
    }

    func changeReviewers(_ changes: [ReviewerChange], of displayed: GitLabMergeRequest,
                         accountRevision: UInt64) async -> RemoteCommandResult.Status {
        let id = MergeRequestAttentionMonitor.Item.ID(projectID: displayed.projectID, iid: displayed.iid)
        let leavingReview = changes.count == 1 && changes.first == selfReviewerRemoval(for: displayed)
        guard let host = glab.resolvedHost, let username = glab.currentUsername,
              leavingReview || canEditReviewers(of: displayed),
              accountRevision == glab.accountRevision, reviewerEdits.insert(id).inserted else { return .changed }
        defer { reviewerEdits.remove(id) }
        let hiddenTarget = scopeTarget(projectID: displayed.projectID, iid: displayed.iid, url: displayed.webURL)
            .flatMap { self.settings.ignoredMergeRequests.contains($0) ? $0 : nil }
        let hideID = hiddenTarget.flatMap { settings.hiddenReviewDetails[$0]?.hideID }

        let authorized: @MainActor @Sendable () -> Bool = {
            !Task.isCancelled && self.glab.accountRevision == accountRevision
                && self.glab.currentUsername == username && self.glab.resolvedHost == host
        }
        var submitted = false
        let confirmed: GitLabMergeRequest
        do {
            confirmed = try await glab.changeMergeRequestReviewers(changes, of: displayed, host: host,
                username: username, willSubmit: { submitted = true }, shouldProceed: authorized)
        } catch is CancellationError {
            return submitted ? .uncertain : .changed
        } catch GlabError.notAuthenticated {
            return .changed
        } catch {
            if authorized() { await refreshFromGitLab(for: id) }
            return submitted ? .uncertain : .failed
        }
        guard authorized() else { return .uncertain }
        if leavingReview, let removal = changes.first, let hiddenTarget {
            settings.reconcileHiddenReview(hiddenTarget, request: confirmed, reviewerID: removal.reviewerID, hideID: hideID)
        }
        await refreshFromGitLab(for: id)
        return authorized() ? .completed : .uncertain
    }
}

extension GlabService {
    enum ReviewerEditIntent { case edit, assignSelf }

    @discardableResult
    func changeMergeRequestReviewers(_ changes: [ReviewerChange], of displayed: GitLabMergeRequest, host: String,
                                     username: String, intent: ReviewerEditIntent = .edit, willSubmit: () -> Void = {},
                                     shouldProceed: @escaping @MainActor @Sendable () -> Bool) async throws -> GitLabMergeRequest {
        guard let first = changes.first, first.reviewerID > 0, !first.username.isEmpty,
              changes.count == 1 || ReviewerChange.Batch(changes) != nil else { throw CancellationError() }
        let user = try await fetchAuthenticatedUser(host: host, expectedUsername: username,
            expectedUserID: intent == .assignSelf ? first.reviewerID : nil)
        let changesOnlySelf = changes.count == 1 && first.reviewerID == user.id && first.username == user.username
        let leavingReview = changesOnlySelf && first.operation == .remove
        let joiningReview = intent == .assignSelf && changesOnlySelf && first.operation == .add
        guard intent == .edit || joiningReview else { throw CancellationError() }
        let live = try await fetchMergeRequest(projectID: displayed.projectID, iid: displayed.iid, host: host)
        guard shouldProceed(), live.projectID == displayed.projectID, live.iid == displayed.iid,
              live.webURL.isGitLabMergeRequest(host: host, iid: live.iid),
              live.webURL.gitLabProjectPath == displayed.webURL.gitLabProjectPath else { throw CancellationError() }
        if joiningReview, let finished = MergeRequestFinishedState(live) { throw finished }
        let canLeave = leavingReview && [.opened, .closed, .merged].contains(live.state)
        let canEdit = live.isOpen && (joiningReview ? !owns(live, userID: user.id) : owns(live, userID: user.id))
        guard canLeave || canEdit, let reviewers = live.reviewers else {
            throw CancellationError()
        }

        let adding = first.operation == .add
        let currentIDs = Set(reviewers.map(\.id))
        let pending = changes.filter { currentIDs.contains($0.reviewerID) != adding }
        guard !pending.isEmpty else { return live }
        if adding && !joiningReview {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for change in pending {
                    group.addTask { try await self.api.validateReviewer(change, host: host) }
                }
                try await group.waitForAll()
            }
        } else if !adding {
            guard pending.allSatisfy({ change in
                reviewers.contains { $0.id == change.reviewerID && $0.username == change.username }
            }) else {
                throw CancellationError()
            }
        }

        guard shouldProceed() else { throw CancellationError() }
        willSubmit()
        try await api.applyReviewers(pending, adding: adding, to: live, host: host, shouldProceed: shouldProceed)
        let confirmed = try await fetchMergeRequest(projectID: live.projectID, iid: live.iid, host: host)
        guard shouldProceed() else { throw CancellationError() }
        guard confirmed.mergeRequestID == live.mergeRequestID,
              confirmed.webURL.isGitLabMergeRequest(host: host, iid: live.iid),
              confirmed.webURL.gitLabProjectPath == live.webURL.gitLabProjectPath,
              let assignedIDs = confirmed.reviewers.map({ Set($0.map(\.id)) }),
              changes.allSatisfy({ assignedIDs.contains($0.reviewerID) == adding }) else {
            throw GlabError.decoding("The code host did not return the requested reviewer assignment")
        }
        return confirmed
    }

}

extension GitLabProvider {
    func searchProjectReviewers(projectID: Int, query: String, host: String) async throws -> [ReviewerCandidate] {
        guard projectID > 0, query.utf8.count <= 128 else { return [] }
        struct Member: Decodable {
            let id: Int
            let name: String
            let username: String
            let state: String
            let avatarURL: URL?
            enum CodingKeys: String, CodingKey {
                case id, name, username, state
                case avatarURL = "avatar_url"
            }
        }
        var queryParts = URLComponents()
        queryParts.queryItems = query.isEmpty ? [.init(name: "per_page", value: "100")] :
            [.init(name: "search", value: query), .init(name: "per_page", value: "30")]
        let encoded = queryParts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B") ?? ""
        async let activity = projectReviewerActivity(projectID: projectID, host: host)
        let people: [Member] = try await mergeRequestAPI("/projects/\(projectID)/users?\(encoded)", host: host)
        let ranks = await activity
        try Task.checkCancellation()
        let candidates = people.filter { $0.id > 0 && $0.state == "active" && !$0.username.isEmpty }
            .sorted { (ranks[$0.id] ?? Int.max) < (ranks[$1.id] ?? Int.max) }
        return candidates.prefix(30).map { .init(id: $0.id, name: $0.name, username: $0.username, avatarURL: $0.avatarURL) }
    }

    private func projectReviewerActivity(projectID: Int, host: String) async -> [Int: Int] {
        if Task.isCancelled { return [:] }
        if let cached = service.reviewerActivity[projectID], cached.host == host, cached.expiresAt > Date() {
            return await cached.ranks.value
        }
        struct Event: Decodable {
            let authorID: Int?
            enum CodingKeys: String, CodingKey { case authorID = "author_id" }
        }
        service.reviewerActivity[projectID]?.ranks.cancel()
        let ranks = Task { [weak service] in
            guard let service, let events: [Event] = try? await GitLabProvider(service: service).mergeRequestAPI(
                "/projects/\(projectID)/events?sort=desc&per_page=100", host: host, timeout: 4
            ) else { return [Int: Int]() }
            var result: [Int: Int] = [:]
            for (index, event) in events.enumerated() {
                if let id = event.authorID, result[id] == nil { result[id] = index }
            }
            return result
        }
        service.reviewerActivity[projectID] = (host, Date().addingTimeInterval(300), ranks)
        if service.reviewerActivity.count > 16, let oldest = service.reviewerActivity.min(by: { $0.value.expiresAt < $1.value.expiresAt }) {
            service.reviewerActivity.removeValue(forKey: oldest.key)?.ranks.cancel()
        }
        return await ranks.value
    }

    func applyReviewers(_ pending: [ReviewerChange], adding: Bool, to live: GitLabMergeRequest, host: String,
                        shouldProceed: @escaping CodeHostAuthorization) async throws {
        struct Response: Decodable {
            struct Payload: Decodable {
                struct Request: Decodable { let iid: String }
                let mergeRequest: Request?
                let errors: [String]
            }
            struct Data: Decodable { let mergeRequestSetReviewers: Payload? }
            struct Failure: Decodable { let message: String }
            let data: Data?
            let errors: [Failure]?
        }
        let variables = pending.count == 1 ? ["username"] : pending.indices.map { "username\($0)" }
        let declarations = variables.map { "$\($0): String!" }.joined(separator: ", ")
        let usernames = variables.map { "$\($0)" }.joined(separator: ", ")
        let query = """
            mutation($projectPath: ID!, $iid: String!, \(declarations), $mode: MutationOperationMode!) {
              mergeRequestSetReviewers(input: {projectPath: $projectPath, iid: $iid, reviewerUsernames: [\(usernames)], operationMode: $mode}) {
                mergeRequest { iid } errors
              }
            }
            """
        guard shouldProceed() else { throw CancellationError() }
        let fields = zip(variables, pending).flatMap { ["--raw-field", "\($0.0)=\($0.1.username)"] }
        let result: Response = try await mergeRequestWriteAPI("graphql", host: host, arguments: [
            "--raw-field", "query=\(query)", "--raw-field", "projectPath=\(live.webURL.gitLabProjectPath)",
            "--raw-field", "iid=\(live.iid)"
        ] + fields + ["--raw-field", "mode=\(adding ? "APPEND" : "REMOVE")"], shouldProceed: shouldProceed)
        guard result.errors?.isEmpty != false, let payload = result.data?.mergeRequestSetReviewers,
              payload.errors.isEmpty, payload.mergeRequest?.iid == String(live.iid) else {
            throw GlabError.decoding("GitLab did not confirm the reviewer change")
        }
    }

    func validateReviewer(_ change: ReviewerChange, host: String) async throws {
        struct Account: Decodable { let id: Int; let username: String; let state: String }
        let target: Account = try await mergeRequestAPI("/users/\(change.reviewerID)", host: host)
        guard target.id == change.reviewerID, target.state == "active", target.username == change.username else {
            throw CancellationError()
        }
    }
}
