import MergeTetherRemote
import SwiftUI

struct MRCardStepButton<Label: View>: View {
    let info: RemoteCardStepDetail
    let onOpenDiscussion: ((Int?) -> Void)?
    @ViewBuilder let label: () -> Label
    @State private var isPresented = false
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var pendingNavigation: (() -> Void)?
    #endif

    var body: some View {
        let button = Button { isPresented.toggle() } label: {
            label().contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text(.AutomationTimeline.showStepDetails))
        .onChange(of: info) { isPresented = false }

        #if os(macOS)
        button
            .help(Text(.AutomationTimeline.showStepDetails))
            .boardBadgePopover(isPresented: $isPresented) { popover }
        #else
        if sizeClass == .compact || typeSize.isAccessibilitySize {
            button.sheet(isPresented: $isPresented, onDismiss: finishNavigation) {
                ScrollView { details.padding(.top, 12) }
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
        } else {
            button.popover(isPresented: $isPresented) {
                popover.onDisappear(perform: finishNavigation)
            }
        }
        #endif
    }

    private var popover: some View {
        ViewThatFits(in: .vertical) {
            details
            ScrollView { details }
        }
        .frame(width: 350)
        .frame(maxHeight: 460)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var details: some View {
        if let onOpenDiscussion {
            MRCardStepPopover(info: info) { noteID in
                #if os(macOS)
                isPresented = false
                onOpenDiscussion(noteID)
                #else
                // The card itself opens in a sheet. Release this presentation first.
                pendingNavigation = { onOpenDiscussion(noteID) }
                isPresented = false
                #endif
            }
        } else {
            MRCardStepPopover(info: info, onOpenDiscussion: nil)
        }
    }

    #if os(iOS)
    private func finishNavigation() {
        pendingNavigation?()
        pendingNavigation = nil
    }
    #endif
}

struct MRCardStepPopover: View {
    let info: RemoteCardStepDetail
    let onOpenDiscussion: ((Int?) -> Void)?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: info.title)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                if let explanation = info.explanation {
                    Text(verbatim: explanation)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            if !info.facts.isEmpty {
                Divider()
                facts
            }
            ForEach(Array(info.comments.prefix(3).enumerated()), id: \.offset) { _, comment in
                if let onOpenDiscussion, comment.noteID > 0, !comment.excerpt.isEmpty {
                    Button { onOpenDiscussion(comment.noteID) } label: {
                        preview(comment, opensThread: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(Text(.AutomationTimeline.showCommentInDetails))
                    #if os(macOS)
                    .boardHeaderControlHover()
                    .help(Text(.AutomationTimeline.showCommentInDetails))
                    #endif
                } else {
                    preview(comment, opensThread: false)
                }
            }
            if info.showsDiscussions == true, let onOpenDiscussion {
                Button(.AutomationTimeline.viewDiscussions) { onOpenDiscussion(nil) }
                    .buttonStyle(.borderless)
                    .font(.callout)
            }
        }
        .foregroundStyle(.primary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .padding(16)
    }

    private var facts: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 8) {
            ForEach(Array(info.facts.enumerated()), id: \.offset) { _, fact in
                let label = Text(verbatim: fact.label).font(.subheadline).foregroundStyle(.secondary)
                let value = Text(verbatim: fact.value).font(.callout.weight(.medium))
                if typeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 2) {
                        label
                        value
                    }
                } else {
                    GridRow {
                        label
                        value
                    }
                }
            }
        }
        .textSelection(.enabled)
    }

    private func preview(_ comment: RemoteCardStepDetail.Comment, opensThread: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                if let author = comment.author {
                    Text(verbatim: author).font(.subheadline.weight(.semibold))
                }
                Text(verbatim: comment.label).font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if opensThread {
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary).accessibilityHidden(true)
                }
            }
            Text(SafeInlineMarkdown.cardQuote(comment.excerpt))
                .font(.callout)
                .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                .multilineTextAlignment(.leading)
        }
        .padding(10)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 7))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
