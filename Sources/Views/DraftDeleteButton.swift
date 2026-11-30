import SwiftUI

struct DraftDeleteButton: View {
    let draft: GitLabDraftNote
    let disabled: Bool
    let onDelete: (GitLabDraftNote) -> Void
    @State private var pending: GitLabDraftNote?

    var body: some View {
        Button { pending = draft } label: {
            Image(systemName: "trash")
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .disabled(disabled || (draft.id ?? 0) <= 0)
        .help(Text(.CommentReview.commentReviewDelete))
        .accessibilityLabel(Text(.CommentReview.commentReviewDelete))
        .accessibilityIdentifier("delete-draft-\(draft.id ?? 0)")
        .confirmDraftDeletion($pending, onDelete: onDelete)
    }
}

extension View {
    func confirmDraftDeletion(_ pending: Binding<GitLabDraftNote?>,
                              onDelete: @escaping (GitLabDraftNote) -> Void) -> some View {
        confirmationDialog(Text(.CommentReview.commentReviewDeleteTitle), isPresented: Binding(
            get: { pending.wrappedValue != nil }, set: { if !$0 { pending.wrappedValue = nil } }
        ), titleVisibility: .visible) {
            Button(role: .destructive) {
                guard let expected = pending.wrappedValue else { return }
                pending.wrappedValue = nil
                onDelete(expected)
            } label: { Text(.CommentReview.commentReviewDelete) }
            Button(role: .cancel) { pending.wrappedValue = nil } label: { Text(.Menu.menuScopeCancel) }
        } message: { Text(.CommentReview.commentReviewDeleteHelp) }
    }
}
