import Foundation
import MergeTetherRemote

struct RemoteDraftPublicationContext {
    let token: String

    @MainActor init?(item: MergeRequestAttentionMonitor.Item, account: String, revision: UInt64, workers: Set<UUID>) {
        guard let request = item.mergeRequest, let context = RemoteBoardAdapter.contextRevision(request),
              let snapshot = item.commentReviewSnapshot,
              let token = try? RemoteDigest.token([account, String(revision), context, snapshot.discussionFingerprint]
                  + workers.map(\.uuidString).sorted()) else { return nil }
        self.token = token
    }

    func actionToken(for drafts: [GitLabDraftNote]) -> String? {
        try? RemoteDigest.token([token, try RemoteDigest.token(drafts)])
    }
}

extension MergeRequestAttentionMonitor {
    /// Called after the command gate rechecks the Mac's current offer.
    func publishFromPhone(_ card: RemoteCard, action: RemoteAction, argument: String?,
                          item: Item, accountRevision: UInt64, target: MRDiscussionTarget) async -> RemoteCommandGate.Outcome {
        let workers = draftWorkerIDs(for: item.id)
        guard let context = RemoteDraftPublicationContext(item: item, account: "\(target.username)@\(target.host)",
            revision: accountRevision, workers: workers) else { return .init(.changed) }
        let result: DraftPublicationResult
        switch action.id {
        case RemoteDraftPublication.actionID:
            guard action.token == context.token, let publication = card.draftPublication,
                  let ids = publication.selectedIDs(argument: argument) else { return .init(.changed) }
            let eligible = remotelySelectableDrafts(in: item, contextMatches: true)
            let selected = ids.compactMap { id -> GitLabDraftNote? in
                guard let draft = eligible.first(where: { $0.id == id }),
                      let token = try? RemoteDigest.token(draft),
                      publication.drafts.contains(where: { $0.id == id && $0.token == token }) else { return nil }
                return draft
            }
            guard selected.count == ids.count else { return .init(.changed) }
            result = await publishDrafts(selected, for: target, confirmedWorkers: workers)
        case RemoteActionKind.publish.rawValue:
            guard action.token == context.actionToken(for: item.publishAllDrafts), let head = card.head,
                  workers.isEmpty ? argument == nil
                    : action.requiresExplicitConfirmation == true && argument == RemoteDraftPublication.confirmationArgument
            else { return .init(.changed) }
            result = await publishRemoteDrafts(of: item.id, head: head, expectedDrafts: item.drafts, confirmedWorkers: workers)
        default:
            guard action.kind == .publishDraft, workers.isEmpty, argument == nil,
                  let id = Int(action.id.dropFirst("publishDraft:".count)), action.id == "publishDraft:\(id)",
                  let draft = remotelySelectableDrafts(in: item, contextMatches: true).first(where: { $0.id == id }),
                  action.token == context.actionToken(for: [draft]),
                  !DraftPublicationRisk.hasSideEffects(draft) else { return .init(.changed) }
            result = await publishDrafts([draft], for: target)
        }
        return .init(result.remoteStatus, message: result.message)
    }
}

extension DraftPublicationResult {
    var remoteStatus: RemoteCommandResult.Status {
        if writeUnconfirmed { return .uncertain }
        if case .stopped = outcome { return confirmed > 0 ? .partial : .changed }
        return .completed
    }
}
