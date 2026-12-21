import MergeTetherRemote
import SwiftUI

/// Keep the decision or blocker next to its control, with a stacked layout for longer translations.
struct MRReviewSummaryView<Action: View>: View {
    let summary: RemoteReviewSummary
    let requestURL: URL?
    @ViewBuilder let action: () -> Action

    var body: some View {
        if summary.kind == .context {
            Text(verbatim: summary.title).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            highlightedSummary
        }
    }

    private var highlightedSummary: some View {
        VStack(alignment: .leading, spacing: 5) {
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
            if let detail = summary.detail {
                Text(verbatim: detail)
                    .font(.callout).lineLimit(2)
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

    private var headline: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: summary.kind == .action ? "exclamationmark.circle.fill" : "minus.circle")
                .foregroundStyle(summary.kind == .action ? Color.orange : .secondary)
                .accessibilityHidden(true)
            Text(verbatim: summary.title).fixedSize(horizontal: false, vertical: true)
        }
        .font(.body.weight(.semibold))
    }

    @ViewBuilder private var control: some View {
        if summary.kind == .blocker, let id = summary.noteID, let url = requestURL?.reviewNoteURL(id) {
            Link(destination: url) { Text(.AutomationTimeline.viewThread) }
                .buttonStyle(.bordered)
        } else {
            action()
        }
    }
}
