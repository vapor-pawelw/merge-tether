import MergeTetherRemote
import SwiftUI

/// Keep the decision or blocker next to its control, with a stacked layout for longer translations.
struct MRReviewSummaryView<Action: View>: View {
    let summary: RemoteReviewSummary
    let requestURL: URL?
    var isApprovalNotice = false
    var onOpenQuote: ((Int) -> Void)? = nil
    @ViewBuilder let action: () -> Action

    var body: some View {
        if isApprovalNotice {
            highlightedSummary
                .padding(9)
                .background(noticeTint.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))
                .accessibilityElement(children: .contain)
        } else if summary.kind == .context {
            Text(verbatim: summary.title).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            highlightedSummary.accessibilityElement(children: .contain)
        }
    }

    private var highlightedSummary: some View {
        VStack(alignment: .leading, spacing: 5) {
            header
            if let quote = summary.renderedQuote {
                quotedComment(quote)
            } else if let detail = summary.detail {
                Text(verbatim: detail)
                    .font(.callout).lineLimit(summary.kind == .blocker && summary.noteID == nil ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(detail)
            }
            if let context = summary.context {
                Text(verbatim: context)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func quotedComment(_ quote: AttributedString) -> some View {
        let preview = Text(quote)
            .font(.subheadline)
            .lineLimit(4)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 6))
            .overlay(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.65)).frame(width: 3).padding(.vertical, 4)
            }
            .contentShape(Rectangle())
        if let id = summary.quotedNoteID, let onOpenQuote {
            #if os(macOS)
            BoardCardButton(gitLabURL: requestURL?.reviewNoteURL(id), onActivate: { onOpenQuote(id) }) { preview }
                .boardHeaderControlHover()
                .help(Text(.AutomationTimeline.showCommentInDetails) + Text(verbatim: "\n\n\(String(quote.characters))"))
            #else
            Button { onOpenQuote(id) } label: { preview }
                .buttonStyle(.plain)
                .accessibilityHint(Text(.AutomationTimeline.showCommentInDetails))
            #endif
        } else {
            preview.help(String(quote.characters))
        }
    }

    private var noticeTint: Color { summary.kind == .blocker ? .orange : .blue }

    private var headline: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if isApprovalNotice {
                Image(systemName: summary.kind == .blocker ? "exclamationmark.triangle.fill" : "info.circle.fill")
                    .foregroundStyle(noticeTint)
                    .accessibilityHidden(true)
            } else {
                Image(systemName: summary.kind == .action ? "exclamationmark.circle.fill" : "minus.circle")
                    .foregroundStyle(summary.kind == .action ? Color.orange : .secondary)
                    .accessibilityHidden(true)
            }
            Text(verbatim: summary.title).fixedSize(horizontal: false, vertical: true)
        }
        .font(.body.weight(.semibold))
    }

    @ViewBuilder private var header: some View {
        if summary.showsChangesLink == true, let requestURL {
            let path = requestURL.requestProvider == .gitHub ? "files" : "diffs"
            let changes = Link(destination: requestURL.appending(path: path)) {
                Text(.AutomationTimeline.approvalDeltaView)
            }
            adaptiveHeader(with: changes.buttonStyle(.bordered))
        } else if summary.kind == .blocker, let id = summary.noteID, let url = requestURL?.reviewNoteURL(id) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                headline.frame(maxWidth: .infinity, alignment: .leading)
                threadLink(url)
            }
        } else {
            adaptiveHeader(with: action())
        }
    }

    private func adaptiveHeader(with control: some View) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                headline.fixedSize()
                Spacer(minLength: 0)
                control.fixedSize()
            }
            VStack(alignment: .leading, spacing: 6) {
                headline
                control
            }
        }
    }

    private func threadLink(_ url: URL) -> some View {
        Link(destination: url) {
            #if os(macOS)
            BoardCardActionIcon(systemName: "arrow.up.right.square")
                .foregroundStyle(.secondary)
            #else
            Image(systemName: "arrow.up.right.square")
                .foregroundStyle(.tint)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            #endif
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .boardHeaderControlHover()
        #endif
        .help(Text(.AutomationTimeline.viewThread))
        .accessibilityLabel(Text(.AutomationTimeline.viewThread))
    }
}

struct MRApprovalNoticeView: View {
    let notice: RemoteReviewSummary

    var body: some View {
        MRReviewSummaryView(summary: notice, requestURL: nil, isApprovalNotice: true) { EmptyView() }
    }
}

extension RemoteReviewSummary {
    var renderedQuote: AttributedString? {
        guard detailIsQuote == true, let detail else { return nil }
        return SafeInlineMarkdown.cardQuote(detail)
    }
}

extension SafeInlineMarkdown {
    static func cardQuote(_ detail: String) -> AttributedString {
        var quote = SafeInlineMarkdown.render(detail) ?? AttributedString(SafeMarkdown.withoutPublicationMarker(detail))
        // The card has a single destination for the quote, even when the comment contains links.
        quote.link = nil
        return quote
    }
}
