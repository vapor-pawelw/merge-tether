import SwiftUI
import MergeTetherRemote

struct RemoteDraftCard: View {
    let draft: RemoteDraft
    var ignoreFindingAction: RemoteAction? = nil
    var publishAction: RemoteAction? = nil
    var selection: Binding<Bool>? = nil
    var extraContext: String? = nil
    var proposedSolution = false
    var replyThread: RemoteDetailThread? = nil
    let canAct: Bool
    var canSelect = false
    var runningActionID: String? = nil
    let onAction: (RemoteAction) -> Void
    var onRegenerate: (() -> Void)? = nil

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var showingContext = false

    private var hasControls: Bool {
        selection != nil || ignoreFindingAction != nil || onRegenerate != nil || publishAction != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            let hasMenu = ignoreFindingAction != nil || onRegenerate != nil
            let separateContext = dynamicTypeSize.isAccessibilitySize && (selection != nil || hasMenu)
            if !hasControls { draftLabel }
            HStack(spacing: 6) {
                if let selection {
                    Button { selection.wrappedValue.toggle() } label: {
                        Image(systemName: selection.wrappedValue ? "checkmark.circle.fill" : "circle")
                            .font(.title3).dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text(.DraftPublication.draftPublicationSelect))
                    .accessibilityAddTraits(selection.wrappedValue ? .isSelected : [])
                    .accessibilityIdentifier("remote.select-draft.\(draft.id)")
                    .disabled(!canSelect)
                    .discussionControl()
                    .padding(.leading, -10)
                }
                if separateContext { Spacer(minLength: 0) }
                else { draftContext }
                if hasMenu {
                    if !separateContext { Spacer(minLength: 0) }
                    draftMenu.padding(.trailing, -10)
                }
            }
            if separateContext { draftContext }
            if showingContext, let context = draft.context {
                Text(verbatim: context).font(.caption.monospaced())
                    .foregroundStyle(.secondary).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let replyThread, !replyThread.notes.isEmpty {
                RemoteDraftReplyContext(thread: replyThread)
                    .accessibilityIdentifier("remote.draft-reply-context.\(draft.id)")
            }
            RemoteMarkdownText(source: draft.body).font(.callout).lineSpacing(4)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if let extraContext {
                RemoteExtraContextButton(markdown: extraContext, proposedSolution: proposedSolution)
                    .accessibilityIdentifier("remote.draft-extra-context.\(draft.id)")
            }
            ForEach(Array((draft.publicationWarnings ?? []).enumerated()), id: \.offset) { _, warning in
                Label { Text(verbatim: warning).textSelection(.enabled) } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
                .font(.caption).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(draft.aiReplyDecisions ?? []) { decision in
                VStack(alignment: .leading, spacing: 4) {
                    Text(.CommentReview.commentReviewAuthorQuestion(decision.authorLabel))
                        .font(.caption.weight(.semibold))
                    if let excerpt = decision.excerpt {
                        Text(verbatim: excerpt).font(.caption).lineLimit(3).foregroundStyle(.secondary)
                    }
                    Text(.CommentReview.commentReviewAuthorQuestionHelp).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    ViewThatFits(in: .horizontal) {
                        HStack { aiDecisionButtons(decision) }
                        VStack(alignment: .leading) { aiDecisionButtons(decision) }
                    }
                }
            }
            if let publishAction {
                Button { onAction(publishAction) } label: {
                    RemoteActionProgressLabel(running: runningActionID == publishAction.id) {
                        Label(.Remote.remotePublishDraft, systemImage: "paperplane")
                    }
                    .frame(minHeight: 44)
                }
                .buttonStyle(.bordered).disabled(!canAct)
                .discussionControl()
                .accessibilityIdentifier("remote.publish-draft.\(draft.id)")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(Color.accentColor.opacity(0.18), lineWidth: 0.5) }
        .accessibilityIdentifier("remote.draft.\(draft.id)")
    }

    private var draftLabel: some View {
        Label(.RemoteDetail.remoteDetailDraft, systemImage: "square.and.pencil")
            .font(.caption.weight(.medium)).foregroundStyle(.tint)
    }

    @ViewBuilder private var draftContext: some View {
        if let recipients = draft.replyRecipients,
           let message = RemotePeopleMessage(.Board.boardReplyTo, people: recipients.map(PersonIdentity.init)) {
            Label { PeopleMessageLabel(message: message, nameLineLimit: nil) } icon: { Image(systemName: "arrowshape.turn.up.left") }
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("remote.draft-recipients.\(draft.id)")
        } else if let context = draft.context, !context.isEmpty {
            let filename = context.split(separator: "/").last.map(String.init) ?? context
            if filename == context {
                Text(verbatim: context).font(.caption.monospaced()).foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("remote.draft-context.\(draft.id)")
            } else {
                Button { showingContext.toggle() } label: {
                    HStack(spacing: 5) {
                        Text(verbatim: filename).lineLimit(1).truncationMode(.middle)
                        Image(systemName: showingContext ? "chevron.up" : "chevron.down").imageScale(.small)
                    }
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(.RemoteDetail.remoteDetailContext) + Text(verbatim: ": " + context))
                .accessibilityIdentifier("remote.draft-context.\(draft.id)")
                .discussionControl()
            }
        } else if hasControls {
            draftLabel
        }
    }

    private var draftMenu: some View {
        let running = runningActionID != nil && runningActionID == ignoreFindingAction?.id
        return Menu {
            if let onRegenerate {
                Button(action: onRegenerate) {
                    Label(.DraftRegeneration.draftRegenerationOneAction, systemImage: "arrow.triangle.2.circlepath")
                }
                .accessibilityIdentifier("draft-regeneration.draft.\(draft.id)")
            }
            if let ignoreFindingAction {
                Button(role: .destructive) { onAction(ignoreFindingAction) } label: {
                    Label(.CommentReview.commentReviewIgnore, systemImage: "trash")
                }
                .accessibilityIdentifier("remote.ignore-draft.\(draft.id)")
            }
        } label: {
            Group {
                if running { ProgressView().controlSize(.small) }
                else { Image(systemName: "ellipsis").font(.body.weight(.semibold)).dynamicTypeSize(...DynamicTypeSize.xxxLarge) }
            }
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(running ? .Remote.remoteRunning : .RemoteDetail.remoteDetailDraftActions))
        .disabled(!canAct)
        .discussionControl()
    }

    @ViewBuilder
    private func aiDecisionButtons(_ decision: RemoteAIReplyDecision) -> some View {
        ForEach([decision.reply, decision.human]) { action in
            Button { onAction(action) } label: {
                RemoteActionProgressLabel(running: runningActionID == action.id) {
                    Text(action.kind.title).frame(minHeight: 44)
                }
            }
            .buttonStyle(.bordered).disabled(!canAct)
            .discussionControl()
        }
    }
}

private struct RemoteDraftReplyContext: View {
    let thread: RemoteDetailThread
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(.RemoteDetail.remoteDetailReplyingTo, systemImage: "quote.bubble")
                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
            if let location = thread.location {
                RemoteDiscussionLocationLabel(full: location)
            }
            ForEach(expanded ? thread.notes : Array(thread.notes.prefix(1))) { note in
                VStack(alignment: .leading, spacing: 6) {
                    PersonLabel(person: .init(name: note.author, username: note.username, avatarURL: note.avatarURL),
                                avatarSize: 16, fallback: Text(.RemoteDetail.remoteDetailUnknownAuthor), nameLineLimit: nil)
                        .font(.caption.weight(.medium))
                    RemoteMarkdownText(source: note.body).font(.callout).lineSpacing(3)
                        .lineLimit(expanded ? nil : 4).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if thread.truncated {
                Text(.RemoteDetail.remoteDetailTruncated).font(.caption).foregroundStyle(.orange)
            }
            Button { withAnimation(.snappy) { expanded.toggle() } } label: {
                Text(expanded ? .RemoteDetail.remoteDetailHideConversation : .RemoteDetail.remoteDetailShowConversation)
                    .font(.caption).frame(minHeight: 44)
            }
            .discussionControl()
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
    }
}
