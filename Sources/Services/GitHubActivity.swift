import CryptoKit
import Foundation
import MergeTetherRemote

extension GitHubProvider {
    private func reactionSubject(_ project: Int, _ iid: Int, _ note: Int, _ host: String) async throws -> String {
        guard let (kind, id) = GitHubCommentKind.unpack(note) else { throw CancellationError() }
        let live = try await conversation(project, iid, host)
        let node: String? = switch kind {
        case .issue: live.comments.first { $0.fullDatabaseId.value == id }?.id
        case .inline: live.threads.lazy.flatMap(\.comments.nodes).first {
            $0.fullDatabaseId.value == id && $0.state == "SUBMITTED"
        }?.id
        case .review: live.reviews.first { $0.fullDatabaseId.value == id && $0.state != "PENDING" }?.id
        }
        guard let node, !node.isEmpty else { throw CancellationError() }
        return node
    }

    private func reacted(_ node: String, userID: Int, host: String) async throws -> Bool {
        struct Response: Decodable {
            struct Subject: Decodable {
                struct Group: Decodable { let content: String; let viewerHasReacted: Bool }
                let id: String
                let reactionGroups: [Group]
            }
            let viewer: Viewer
            let node: Subject
        }
        let response: Response = try await query("""
            query Reactions($id:ID!) {
              viewer { databaseId login }
              node(id:$id) { id ... on Reactable { reactionGroups { content viewerHasReacted } } }
            }
            """, host: host, fields: ["id": node])
        try validateViewer(response.viewer)
        guard response.viewer.databaseId == userID, response.node.id == node else { throw CancellationError() }
        return response.node.reactionGroups.contains { $0.content == "THUMBS_UP" && $0.viewerHasReacted }
    }

    func activity(for target: MRDiscussionTarget, timeout: TimeInterval) async -> [ChangeActivity.Resource: [ChangeActivity]] {
        struct Event: Decodable {
            let id: Int
            let actor: User?
            let event: String
            let created_at: String
            let label: ChangeActivity.ResourceEvent.Label?
            let milestone: ChangeActivity.ResourceEvent.Milestone?
        }
        guard target.url.gitHubPullRequest?.number == target.iid,
              target.username == service.currentUsername, target.url.host == target.host,
              let path = try? await repoPath(target.projectID, target.host),
              let events: [Event] = try? await list("\(path)/issues/\(target.iid)/events", host: target.host) else { return [:] }
        var result = Dictionary(uniqueKeysWithValues: ChangeActivity.Resource.allCases.map { ($0, [ChangeActivity]()) })
        for event in events {
            let resource: ChangeActivity.Resource
            var state: ChangeRequestState?
            switch event.event {
            case "reopened": resource = .state; state = .reopened
            case "closed": resource = .state; state = .closed
            case "merged": resource = .state; state = .merged
            case "labeled", "unlabeled": resource = .label
            case "milestoned", "demilestoned": resource = .milestone
            default: continue
            }
            let actor = event.actor.map { WorkflowUser(id: $0.id, username: $0.login, name: $0.name, avatarURL: $0.avatar_url) }
            let added = ["labeled", "milestoned"].contains(event.event)
            let change = ChangeActivity.ResourceEvent(id: event.id, createdAt: event.created_at, user: actor,
                action: added ? "add" : "remove", state: state, label: event.label, milestone: event.milestone)
            if let activity = change.activity(for: resource) { result[resource]?.append(activity) }
        }
        return result
    }

    func pushActor(projectID: Int, branch: String, previous: String, current: String, startedAt: Date,
                   observedAt: Date, host: String) async -> Int? {
        struct Event: Decodable {
            struct Payload: Decodable { let ref: String?; let before: String?; let head: String? }
            struct Identity: Decodable { let id: Int }
            let type: String
            let actor: Identity?
            let repo: Identity
            let created_at: String?
            let payload: Payload
        }
        guard projectID > 0, !branch.isEmpty, startedAt <= observedAt,
              let path = try? await repoPath(projectID, host),
              let events: [Event] = try? await get("\(path)/events?per_page=100", host: host),
              events.count < 100 || MergeRequestReviewHistory.date(events.last?.created_at).map({ $0 < startedAt }) == true
        else { return nil }
        let ref = "refs/heads/" + branch
        let relevant = events.filter { item in
            guard item.type == "PushEvent", item.repo.id == projectID else { return false }
            guard let time = MergeRequestReviewHistory.date(item.created_at) else { return true }
            return time >= startedAt && time <= observedAt && (item.payload.ref == ref || item.payload.ref == nil)
        }
        guard relevant.count == 1, let event = relevant.first, MergeRequestReviewHistory.date(event.created_at) != nil,
              event.payload.ref == ref, event.payload.before == previous, event.payload.head == current,
              let actor = event.actor?.id, actor > 0 else { return nil }
        return actor
    }

    func hasOwnThumbsUp(projectID: Int, iid: Int, noteID: Int, host: String, userID: Int) async throws -> Bool {
        let node = try await reactionSubject(projectID, iid, noteID, host)
        return try await reacted(node, userID: userID, host: host)
    }

    func addOwnThumbsUp(projectID: Int, iid: Int, noteID: Int, host: String, userID: Int,
        shouldProceed: @escaping CodeHostAuthorization) async throws {
        let node = try await reactionSubject(projectID, iid, noteID, host)
        if try await reacted(node, userID: userID, host: host) { return }
        try await mutate("addReaction", input: ["subjectId": node, "content": "THUMBS_UP"], host: host,
                         shouldProceed: shouldProceed)
        guard try await reacted(node, userID: userID, host: host) else {
            throw CodeHostError.decoding("GitHub did not confirm the reaction")
        }
    }
}
