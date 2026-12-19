import MergeTetherRemote
import SwiftUI

struct MergeRequestDescription: View {
    let source: String?
    let title: LocalizedStringResource
    let expandHint: LocalizedStringResource
    let collapseHint: LocalizedStringResource
    @State private var isExpanded = false

    var body: some View {
        if let source, source.contains(where: { !$0.isWhitespace }) {
            Button {
                isExpanded.toggle()
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    Text(title).font(.body.weight(.semibold))
                    VStack(alignment: .leading, spacing: 5) {
                        MRExpandableMarkdown(source: source, expanded: isExpanded)
                            .font(.callout)
                            .lineSpacing(3)
                            .lineLimit(isExpanded ? nil : 3)
                            .fixedSize(horizontal: false, vertical: true)
                            .allowsHitTesting(false)
                        Text(isExpanded ? collapseHint : expandHint)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    .modifier(MRDetailStatusCard())
                }
                .multilineTextAlignment(.leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text(isExpanded ? collapseHint : expandHint))
            .accessibilityIdentifier("mr.description")
        }
    }
}

/// A collapsed preview depends only on the visible prefix. Swift String equality
/// normalizes Unicode, so compare the actual source bytes when reusing formatting.
struct MRMarkdownInput: Equatable, Sendable {
    typealias Format = @Sendable (String) async -> AttributedString?
    private static let limit = 512
    let text: String
    private let truncated: Bool

    init(_ source: String, expanded: Bool) {
        let visible = expanded ? source[...] : Self.preview(source)
        truncated = visible.endIndex != source.endIndex
        text = truncated ? String(visible) : source
    }

    private static func preview(_ source: String) -> Substring {
        let prefix = source.prefix(limit)
        // The full marker is stripped by SafeMarkdown. Avoid exposing part of it at the cutoff.
        let marker = SafeMarkdown.publishAllOnlyMarker
        if prefix.endIndex != source.endIndex,
           let start = prefix.suffix(marker.count - 1).lastIndex(of: "<"),
           source[start...].hasPrefix(marker) { return source[..<start] }
        return prefix
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.truncated == rhs.truncated && lhs.text.utf8.elementsEqual(rhs.text.utf8)
    }

    var placeholder: String {
        let prefix = Self.preview(text)
        return SafeMarkdown.withoutPublicationMarker(String(prefix))
            + (truncated || prefix.endIndex != text.endIndex ? "…" : "")
    }

    @concurrent func render(using format: Format = SafeMarkdown.render) async -> AttributedString? {
        guard !Task.isCancelled else { return nil }
        let rendered = await format(text)
        guard !Task.isCancelled else { return nil }
        return display(rendered)
    }

    func display(_ rendered: AttributedString?) -> AttributedString {
        var result = rendered ?? AttributedString(SafeMarkdown.withoutPublicationMarker(text))
        if truncated { result.append(AttributedString("…")) }
        return result
    }
}

struct MRExpandableMarkdown: View {
    let source: String
    let expanded: Bool
    var format: MRMarkdownInput.Format = SafeMarkdown.render
    @State private var rendered: (input: MRMarkdownInput, text: AttributedString)?

    var body: some View {
        let input = MRMarkdownInput(source, expanded: expanded)
        let content = if let rendered, rendered.input == input {
            Text(rendered.text)
        } else {
            Text(verbatim: input.placeholder)
        }
        content.task(id: input) {
            guard rendered?.input != input, let text = await input.render(using: format), !Task.isCancelled else { return }
            rendered = (input, text)
        }
    }
}
