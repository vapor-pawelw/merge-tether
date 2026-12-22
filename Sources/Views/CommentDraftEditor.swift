import AppKit
import SwiftUI

struct CommentDraftEditor: View {
    let target: CommentDraftEditorTarget
    let save: @MainActor (String) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var tab: Tab = .write
    @State private var isSaving = false
    @State private var error: LocalizedStringResource?
    @State private var input = CommentTextInput()
    @State private var markdownCache = MRDiscussionMarkdownCache()

    private enum Tab: Hashable { case write, preview }

    init(target: CommentDraftEditorTarget, save: @escaping @MainActor (String) async throws -> Void) {
        self.target = target
        self.save = save
        _text = State(initialValue: target.destination.originalDraft?.note ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            HStack {
                Picker(selection: $tab) {
                    Text(.CommentEditor.commentEditorWrite).tag(Tab.write)
                    Text(.CommentEditor.commentEditorPreview).tag(Tab.preview)
                } label: { Text(.CommentEditor.commentEditorMode) }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer()
                HStack(spacing: 5) {
                    ForEach(CommentMarkdownFormat.allCases, id: \.self) { format in
                        Button { input.apply(format) } label: {
                            Image(systemName: format.symbol)
                                .frame(minWidth: 24, minHeight: 24)
                                .contentShape(Rectangle())
                        }
                            .buttonStyle(.borderless)
                            .help(Text(format.label))
                            .accessibilityLabel(Text(format.label))
                    }
                }
                .disabled(tab == .preview || isSaving)
            }
            editor
            if let message = validationMessage ?? error {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(role: .cancel) { dismiss() } label: { Text(.Menu.menuScopeCancel) }
                    .disabled(isSaving)
                Button(action: saveDraft) { Text(.CommentEditor.commentEditorSaveDraft) }
                    .buttonStyle(.borderedProminent)
                    .disabled(isSaving || !target.destination.accepts(text) || text == target.destination.originalDraft?.note)
                if isSaving { ProgressView().controlSize(.small) }
            }
        }
        .padding(20)
        .frame(width: 560)
        .interactiveDismissDisabled(isSaving)
        .task { input.setFocused(true) }
        .onChange(of: text) { _, _ in error = nil }
        .onChange(of: tab) { _, tab in input.setFocused(tab == .write) }
    }

    private var editor: some View {
        ZStack {
            CommentMarkdownTextView(text: $text, input: input, editable: !isSaving)
                .accessibilityLabel(Text(.CommentEditor.commentEditorWrite))
                .accessibilityIdentifier("comment-editor.text")
                .opacity(tab == .write ? 1 : 0)
                .allowsHitTesting(tab == .write)
                .accessibilityHidden(tab != .write)
            if tab == .preview {
                ScrollView {
                    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(.CommentEditor.commentEditorEmptyPreview).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                    } else {
                        MRDiscussionBody(source: text, markdownCache: markdownCache).padding(10)
                    }
                }
            }
        }
        .frame(height: 270)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.secondary.opacity(0.35)).allowsHitTesting(false) }
    }

    private var title: LocalizedStringResource {
        switch target.destination {
        case .comment: .CommentEditor.commentEditorNewComment
        case .reply: .CommentEditor.commentEditorReply
        case .edit: .CommentEditor.commentEditorEditDraft
        }
    }

    private var validationMessage: LocalizedStringResource? {
        if text.utf8.count > target.destination.maximumBodyBytes {
            return .CommentEditor.commentEditorTooLong(target.destination.maximumBodyBytes)
        }
        if DraftPublicationRisk.hasQuickAction(in: text) { return .CommentEditor.commentEditorQuickAction }
        if text.utf8.contains(0) { return .CommentEditor.commentEditorInvalidCharacter }
        return nil
    }

    private func saveDraft() {
        guard !isSaving, target.destination.accepts(text) else { return }
        let body = text
        isSaving = true
        error = nil
        Task {
            defer { isSaving = false }
            do {
                try await save(body)
                dismiss()
            } catch let failure {
                switch failure as? CommentDraftEditorTarget.SaveError {
                case .changed?: error = .CommentEditor.commentEditorChanged
                case .busy?: error = .CommentEditor.commentEditorBusy
                case .duplicate?: error = .CommentEditor.commentEditorDuplicate
                case .failed?, nil: error = .CommentEditor.commentEditorSaveFailed
                }
            }
        }
    }
}

@MainActor
private final class CommentTextInput {
    weak var textView: NSTextView?

    func setFocused(_ focused: Bool) {
        guard let textView, let window = textView.window else { return }
        if focused { window.makeFirstResponder(textView) }
        else if window.firstResponder === textView { window.makeFirstResponder(nil) }
    }

    func apply(_ format: CommentMarkdownFormat) {
        guard let textView, textView.isEditable, !textView.hasMarkedText(),
              let edit = format.edit(textView.string, selection: textView.selectedRange()) else { return }
        setFocused(true)
        textView.insertText(edit.replacement, replacementRange: edit.range)
        textView.setSelectedRange(edit.selection)
        textView.scrollRangeToVisible(edit.selection)
    }
}

private struct CommentMarkdownTextView: NSViewRepresentable {
    @Binding var text: String
    let input: CommentTextInput
    let editable: Bool

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.font = .systemFont(ofSize: NSFont.systemFontSize)
        view.textContainerInset = NSSize(width: 6, height: 8)
        view.drawsBackground = false
        scroll.drawsBackground = false
        view.string = text
        view.delegate = context.coordinator
        input.textView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.text = $text
        guard let view = scroll.documentView as? NSTextView else { return }
        view.isEditable = editable
        if view.string != text && !view.hasMarkedText() { view.string = text }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>

        init(text: Binding<String>) { self.text = text }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView, !view.hasMarkedText() else { return }
            text.wrappedValue = view.string
        }
    }
}

private extension CommentMarkdownFormat {
    var symbol: String {
        switch self {
        case .bold: "bold"
        case .italic: "italic"
        case .inlineCode: "chevron.left.forwardslash.chevron.right"
        case .codeBlock: "curlybraces"
        case .list: "list.bullet"
        case .quote: "quote.opening"
        case .link: "link"
        }
    }

    var label: LocalizedStringResource {
        switch self {
        case .bold: .CommentEditor.commentEditorBold
        case .italic: .CommentEditor.commentEditorItalic
        case .inlineCode: .CommentEditor.commentEditorInlineCode
        case .codeBlock: .CommentEditor.commentEditorCodeBlock
        case .list: .CommentEditor.commentEditorList
        case .quote: .CommentEditor.commentEditorQuote
        case .link: .CommentEditor.commentEditorLink
        }
    }
}
