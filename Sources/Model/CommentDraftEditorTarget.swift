import Foundation

struct CommentDraftEditorTarget: Identifiable, Sendable {
    enum Destination: Sendable {
        case comment
        case reply(discussionID: String, noteID: Int)
        case edit(GitLabDraftNote)

        var discussionID: String? {
            switch self {
            case .comment: nil
            case .reply(let id, _): id
            case .edit(let draft): draft.discussionID
            }
        }

        var originalDraft: GitLabDraftNote? {
            if case .edit(let draft) = self { return draft }
            return nil
        }

        var maximumBodyBytes: Int { originalDraft == nil ? 6_000 : 12_000 }

        func accepts(_ body: String) -> Bool {
            DraftRegenerationGeneratedDraft.isValidBody(body) && body.utf8.count <= maximumBodyBytes
        }
    }

    enum SaveError: Error, Equatable {
        case changed, busy, duplicate, failed
    }

    let id = UUID()
    let request: GitLabMergeRequest
    let accountRevision: UInt64
    let destination: Destination
}
