import SwiftUI

struct DraftDeleteButton: View {
    let draft: GitLabDraftNote
    let disabled: Bool
    let onDelete: (GitLabDraftNote) -> Void
    @State private var pending: DraftRemoval?

    var body: some View {
        Button { pending = .delete(draft) } label: {
            Image(systemName: "trash")
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .disabled(disabled || (draft.id ?? 0) <= 0)
        .help(Text(.CommentReview.commentReviewDelete))
        .accessibilityLabel(Text(.CommentReview.commentReviewDelete))
        .accessibilityIdentifier("delete-draft-\(draft.id ?? 0)")
        .confirmDraftRemoval($pending, onDelete: onDelete)
    }
}

enum DraftRemoval {
    case delete(GitLabDraftNote)
    case ignore(GitLabDraftNote)
}

extension View {
    func confirmDraftRemoval(_ pending: Binding<DraftRemoval?>, onDelete: @escaping (GitLabDraftNote) -> Void,
                             onIgnore: ((GitLabDraftNote) -> Void)? = nil) -> some View {
        let ignoresFinding = if case .ignore = pending.wrappedValue { true } else { false }
        return confirmationDialog(Text(ignoresFinding ? .CommentReview.commentReviewIgnoreTitle : .CommentReview.commentReviewDeleteTitle), isPresented: Binding(
            get: { pending.wrappedValue != nil }, set: { if !$0 { pending.wrappedValue = nil } }
        ), titleVisibility: .visible) {
            Button(role: .destructive) {
                guard let removal = pending.wrappedValue else { return }
                pending.wrappedValue = nil
                switch removal {
                case .delete(let draft): onDelete(draft)
                case .ignore(let draft): onIgnore?(draft)
                }
            } label: { Text(ignoresFinding ? .CommentReview.commentReviewIgnore : .CommentReview.commentReviewDelete) }
            Button(role: .cancel) { pending.wrappedValue = nil } label: { Text(.Menu.menuScopeCancel) }
        } message: { Text(ignoresFinding ? .CommentReview.commentReviewIgnoreHelp : .CommentReview.commentReviewDeleteHelp) }
    }
}
