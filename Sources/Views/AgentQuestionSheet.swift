import AppKit
import MergeTetherRemote
import SwiftUI

struct AgentQuestionSheet: View {
    let conversation: AgentQuestionConversation
    let configuration: AgentQuestionCLI.Configuration
    let submit: (String) -> Void
    var canOpenLink: (URL) -> Bool = { _ in false }
    let openLink: (URL) -> OpenURLAction.Result
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var question = ""
    @State private var showingPerson = false
    @FocusState private var inputFocused: Bool

    private var canSend: Bool {
        !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var sendLabel: LocalizedStringResource {
        conversation.isRunning ? .AgentQuestion.agentQuestionSendFollowUp : .AgentQuestion.agentQuestionSend
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(.AgentQuestion.agentQuestionTitle).font(.headline)
                    Text(.AgentQuestion.agentQuestionModelAndEffort(configuration.modelName, String(localized: configuration.thinking.name)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button { conversation.clear(); inputFocused = true } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help(Text(.AgentQuestion.agentQuestionClear))
                .accessibilityLabel(Text(.AgentQuestion.agentQuestionClear))
                .disabled(conversation.messages.isEmpty && !conversation.isRunning)
                Button { dismiss() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .keyboardShortcut(.cancelAction)
                    .disabled(showingPerson)
                    .help(Text(.CommandCenter.commandCenterClose))
                    .accessibilityLabel(Text(.CommandCenter.commandCenterClose))
            }
            .padding(12)
            Divider()
            transcript
                .onPreferenceChange(BoardDetailPopoverPresentedKey.self) { showingPerson = $0 }
            Divider()
            if conversation.failure != nil || conversation.unansweredQuestion != nil {
                HStack {
                    if let failure = conversation.failure {
                        Text(failure.message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let text = conversation.unansweredQuestion {
                        Button { submit(text); inputFocused = true } label: { Text(.AgentQuestion.agentQuestionRetry) }
                            .controlSize(.small)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
            }
            HStack(alignment: .bottom, spacing: 8) {
                TextField(text: $question, prompt: Text(.AgentQuestion.agentQuestionPlaceholder)) {
                    Text(.AgentQuestion.agentQuestionPlaceholder)
                }
                .labelsHidden()
                .focused($inputFocused)
                .onSubmit(send)
                .onChange(of: question) { _, value in
                    if value.count > AgentQuestionInput.maximumLength {
                        question = String(value.prefix(AgentQuestionInput.maximumLength))
                    }
                }
                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill").font(.title2)
                }
                .buttonStyle(.borderless)
                .disabled(!canSend)
                .help(Text(sendLabel))
                .accessibilityLabel(Text(sendLabel))
            }
            .padding(12)
        }
        .frame(minWidth: 540, idealWidth: 690, minHeight: 460, idealHeight: 600)
        .interactiveDismissDisabled(showingPerson)
        .onAppear { inputFocused = true }
    }

    private var transcript: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(spacing: 10) {
                    bubble(user: false) { messageText(String(localized: .AgentQuestion.agentQuestionWelcome)) }
                    ForEach(conversation.messages) { message in
                        bubble(user: message.role == .user) {
                            switch message.role {
                            case .user: messageText(message.text)
                            case .refusal: messageText(String(localized: .AgentQuestion.agentQuestionReadOnly))
                            case .agent:
                                messageText(message.text, markdown: true, people: message.people ?? [:]) { url in
                                    if message.noteLinks?.contains(url) == true || canOpenLink(url) {
                                        return url.absoluteString
                                    }
                                    return nil
                                }
                                    .environment(\.openURL, OpenURLAction { url in
                                        if message.people?[url] != nil || message.noteLinks?.contains(url) == true {
                                            openURL(url)
                                            return .handled
                                        }
                                        return openLink(url)
                                    })
                                if let notice = message.sourceNotice {
                                    Text(notice == .mainFallback ? .AgentQuestion.agentQuestionSourceMain
                                         : .AgentQuestion.agentQuestionSourceUnavailable)
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    if conversation.isRunning {
                        bubble(user: false) {
                            ProgressView().controlSize(.small)
                                .accessibilityLabel(Text(.AgentQuestion.agentQuestionThinking))
                        }
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(12)
            }
            .onAppear { scroll.scrollTo("end", anchor: .bottom) }
            .onChange(of: conversation.messages.last?.id) { _, _ in scroll.scrollTo("end", anchor: .bottom) }
            .onChange(of: conversation.isRunning) { _, _ in scroll.scrollTo("end", anchor: .bottom) }
        }
    }

    @ViewBuilder private func messageText(_ text: String, markdown: Bool = false,
                                          people: [URL: RemotePerson] = [:],
                                          linkTooltip: (URL) -> String? = { _ in nil }) -> some View {
        let content = AgentQuestionMessageText.render(text, markdown: markdown, people: people, linkTooltip: linkTooltip)
        if people.isEmpty {
            AgentQuestionMessageText(content: content)
        } else {
            AgentQuestionPeopleText(content: content, people: people)
        }
    }

    private func bubble<Content: View>(user: Bool, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6, content: content)
            .font(.callout)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: 525, alignment: .leading)
            .background(user ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.1),
                        in: RoundedRectangle(cornerRadius: 12))
            .frame(maxWidth: .infinity, alignment: user ? .trailing : .leading)
    }

    private func send() {
        guard canSend else { return }
        submit(question)
        question = ""
        inputFocused = true
    }
}

private struct AgentPersonAnchor: Equatable {
    let url: URL
    let rect: CGRect
}

/// Keep one selectable text view across the whole answer, anchoring a preview to the linked name.
private struct AgentQuestionPeopleText: View {
    let content: NSAttributedString
    let people: [URL: RemotePerson]
    @State private var anchor: AgentPersonAnchor?

    var body: some View {
        let presented = Binding(get: { anchor != nil }, set: { if !$0 { anchor = nil } })
        AgentQuestionMessageText(content: content, people: people) { target in
            anchor = anchor == target ? nil : target
        }
        .boardPopover(isPresented: presented, anchor: .rect(.rect(anchor?.rect ?? .zero))) {
            if let anchor, let person = people[anchor.url] {
                PersonProfilePopover(person: .init(person), sourceURL: anchor.url)
            }
        }
    }
}

private struct AgentQuestionMessageText: NSViewRepresentable {
    let content: NSAttributedString
    var people: [URL: RemotePerson] = [:]
    var onPerson: ((AgentPersonAnchor) -> Void)?
    @Environment(\.openURL) private var openURL

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextView {
        let view = NSTextView(frame: .zero)
        view.isEditable = false
        view.isSelectable = true
        view.isVerticallyResizable = false
        view.drawsBackground = false
        view.displaysLinkToolTips = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.heightTracksTextView = false
        view.delegate = context.coordinator
        if !people.isEmpty {
            // TextKit's default link color would override the individual runs' colors.
            view.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        }
        return view
    }

    func updateNSView(_ view: NSTextView, context: Context) {
        context.coordinator.parent = self
        if let storage = view.textStorage, !storage.isEqual(to: content) { storage.setAttributedString(content) }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: NSTextView, context: Context) -> CGSize? {
        guard let container = view.textContainer, let layout = view.layoutManager else { return nil }
        let width = proposal.width ?? 505
        guard width.isFinite, width > 0 else { return .zero }
        container.size = .init(width: width, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        return .init(width: width, height: ceil(layout.usedRect(for: container).height))
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: AgentQuestionMessageText

        init(_ parent: AgentQuestionMessageText) { self.parent = parent }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = link as? URL else { return true }
            if parent.people[url] == nil {
                parent.openURL(url)
            } else if let rect = linkRect(in: textView, at: charIndex) {
                parent.onPerson?(AgentPersonAnchor(url: url, rect: rect))
            }
            return true
        }

        private func linkRect(in view: NSTextView, at index: Int) -> CGRect? {
            var range = NSRange()
            guard let storage = view.textStorage, index >= 0, index < storage.length,
                  storage.attribute(.link, at: index, effectiveRange: &range) != nil,
                  let layout = view.layoutManager, let container = view.textContainer else { return nil }
            let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let origin = view.textContainerOrigin
            return layout.boundingRect(forGlyphRange: glyphs, in: container).offsetBy(dx: origin.x, dy: origin.y)
        }
    }

    static func render(_ text: String, markdown: Bool, people: [URL: RemotePerson],
                       linkTooltip: (URL) -> String?) -> NSAttributedString {
        let body = NSFont.preferredFont(forTextStyle: .callout, options: [:])
        let plain: [NSAttributedString.Key: Any] = [.font: body, .foregroundColor: NSColor.labelColor]
        guard markdown else { return NSAttributedString(string: text, attributes: plain) }
        let content = NSMutableAttributedString()

        for block in ExtraContextMarkdownBlock.parse(text) {
            if content.length > 0 { content.append(NSAttributedString(string: "\n\n", attributes: plain)) }
            var attributes = plain
            let source: String
            switch block {
            case .paragraph(let text): source = text
            case .heading(let level, let text):
                let style: NSFont.TextStyle = level == 1 ? .title3 : level == 2 ? .headline : .subheadline
                let font = NSFont.preferredFont(forTextStyle: style, options: [:])
                attributes[.font] = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
                source = text
            case .item(let marker, let text, let indent):
                source = String(repeating: "    ", count: indent) + marker + " " + text
            case .quote(let text):
                let paragraph = NSMutableParagraphStyle()
                paragraph.headIndent = 10
                paragraph.firstLineHeadIndent = 10
                attributes[.paragraphStyle] = paragraph
                attributes[.foregroundColor] = NSColor.secondaryLabelColor
                source = text
            case .code(let text):
                attributes[.font] = NSFont.monospacedSystemFont(ofSize: body.pointSize, weight: .regular)
                content.append(NSAttributedString(string: text, attributes: attributes))
                continue
            case .rule:
                content.append(NSAttributedString(string: "────────", attributes: [.font: body, .foregroundColor: NSColor.separatorColor]))
                continue
            }
            let inline = ExtraContextMarkdownBlock.inline(source)
            for run in inline.runs {
                var style = attributes
                var font = attributes[.font] as? NSFont ?? body
                let intent = run.inlinePresentationIntent ?? []
                if intent.contains(.code) { font = NSFont.monospacedSystemFont(ofSize: font.pointSize, weight: .regular) }
                if intent.contains(.stronglyEmphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
                if intent.contains(.emphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
                if intent.contains(.strikethrough) { style[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                style[.font] = font
                if let url = run.link, people[url] != nil {
                    style[.link] = url
                    style[.foregroundColor] = NSColor.labelColor
                } else if let url = run.link, let tooltip = linkTooltip(url) {
                    style[.link] = url
                    style[.toolTip] = tooltip
                    if !people.isEmpty {
                        style[.foregroundColor] = NSColor.linkColor
                        style[.underlineStyle] = NSUnderlineStyle.single.rawValue
                    }
                }
                content.append(NSAttributedString(string: String(inline[run.range].characters), attributes: style))
            }
        }
        return content
    }
}
