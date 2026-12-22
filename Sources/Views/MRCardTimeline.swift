import MergeTetherRemote
import SwiftUI

/// The two clients share the same order, emphasis and compact fallback.
struct MRCardTimeline: View {
    let steps: [String]
    let current: Int
    let style: RemoteCardStepStyle
    let startedAt: Date?
    var onOpenDiscussion: ((Int?) -> Void)? = nil

    @ScaledMetric(relativeTo: .caption) private var minimumRowWidth: CGFloat = 276
    @ScaledMetric(relativeTo: .caption) private var badgeHeight: CGFloat = 20
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            timeline
            if let detail = style.detail {
                Text(verbatim: detail)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var timeline: some View {
        ViewThatFits(in: .horizontal) {
            if typeSize < .xxLarge {
                Columns(current: current, minimumWidth: minimumRowWidth) {
                    ForEach(steps.indices, id: \.self) { index in
                        step(index) {
                            VStack(spacing: 4) {
                                HStack(spacing: 5) {
                                    connector(to: index)
                                    marker(index)
                                    connector(to: index + 1)
                                }
                                .frame(height: badgeHeight)
                                // Side captions can use the card inset without moving their markers.
                                caption(index).multilineTextAlignment(.center)
                                    .padding(.horizontal, index == current ? 5 : -4)
                            }
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(steps.indices, id: \.self) { index in
                    let layout = index == current && (typeSize.isAccessibilitySize || startedAt != nil)
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                        : AnyLayout(HStackLayout(spacing: 8))
                    step(index) {
                        layout {
                            marker(index)
                            caption(index)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func step(_ index: Int, @ViewBuilder content: () -> some View) -> some View {
        let label = content().accessibilityElement(children: .ignore).accessibilityLabel(spokenStep(index))
        if let info = style.info(at: index, count: steps.count) {
            MRCardStepButton(info: info, onOpenDiscussion: onOpenDiscussion) { label }
        } else {
            label
        }
    }

    /// Keep the current step in the same place across cards, even when one side has no event.
    struct Columns: Layout {
        let current: Int
        let minimumWidth: CGFloat

        func column(_ index: Int, in width: CGFloat) -> (x: CGFloat, width: CGFloat) {
            let side = (width * 0.24).rounded()
            if index < current { return (0, side) }
            if index > current { return (width - side, side) }
            return (side, width - 2 * side)
        }

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            let offered = proposal.width ?? minimumWidth
            let width = offered.isFinite ? max(offered, minimumWidth) : minimumWidth
            let height = subviews.indices.reduce(CGFloat.zero) { height, index in
                let column = column(index, in: width)
                return max(height, subviews[index].sizeThatFits(.init(width: column.width, height: nil)).height)
            }
            return CGSize(width: width, height: height)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            for index in subviews.indices {
                let column = column(index, in: bounds.width)
                subviews[index].place(at: CGPoint(x: bounds.minX + column.x, y: bounds.minY),
                                      anchor: .topLeading, proposal: .init(width: column.width, height: nil))
            }
        }
    }

    private var sideFont: Font {
        #if os(macOS)
        .subheadline
        #else
        .caption
        #endif
    }

    private func caption(_ index: Int) -> some View {
        let needsAction = style.phase == .action || style.phase == .failed || style.phase == .paused
        let sideOpacity: Double = contrast == .increased ? 0.85 : (scheme == .light ? 0.67 : 0.56)
        return Text(verbatim: steps[index])
            .font(index == current ? .body.weight(needsAction ? .semibold : .medium) : sideFont)
            .foregroundStyle(Color.primary.opacity(index == current ? 1 : sideOpacity))
            .fixedSize(horizontal: false, vertical: true)
    }

    private struct Line: Shape {
        func path(in rect: CGRect) -> Path {
            Path { path in
                path.move(to: CGPoint(x: rect.minX, y: rect.midY))
                path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            }
        }
    }

    private func connector(to index: Int) -> some View {
        let completed = index <= current
        return Line()
            .stroke(style: .init(lineWidth: 1, dash: completed ? [] : [3, 3]))
            .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, minHeight: 1, maxHeight: 1)
            .foregroundStyle(.secondary)
            .opacity(steps.indices.contains(index) && index != 0 ? (contrast == .increased ? 0.65 : 0.35) : 0)
    }

    @ViewBuilder private func marker(_ index: Int) -> some View {
        if index == current {
            HStack(spacing: 4) {
                if style.phase == .active {
                    ProgressView().controlSize(.mini).tint(tint)
                } else {
                    Image(systemName: symbol).font(iconOnly ? .body : .caption)
                }
                if !iconOnly {
                    badgeText.monospacedDigit().foregroundStyle(badgeInk)
                }
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, iconOnly ? 3 : 7).padding(.vertical, 2)
            .background(tint.opacity(badgeOpacity), in: Capsule())
            .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: true)
        } else if index < current {
            if style.previousFailure != nil {
                Image(systemName: "xmark.circle.fill").font(.callout).foregroundStyle(.red)
            } else {
                Image(systemName: "checkmark.circle").font(.callout)
                    .foregroundStyle(Ink(base: .secondary, accent: .green, amount: 0.35))
            }
        } else {
            Circle().strokeBorder(style: .init(lineWidth: 1, dash: [2, 2]))
                .frame(width: 10, height: 10).foregroundStyle(.secondary)
        }
    }

    private var badgeText: Text {
        if style.phase == .active, let startedAt {
            return Text(verbatim: style.badge + " · ") + Text(startedAt, style: .timer)
        }
        return Text(verbatim: style.badge)
    }

    private var symbol: String {
        switch style.phase {
        case .action: style.needsVerification == true ? "exclamationmark.circle.fill" : "person.fill"
        case .active, .queued, .waiting: "clock"
        case .paused: "pause.fill"
        case .failed: "exclamationmark.triangle.fill"
        }
    }

    private var iconOnly: Bool { style.titleIncludesStatus == true && startedAt == nil }

    /// Resolve system colors in the active appearance. Color.mix requires macOS 15 and iOS 18.
    private struct Ink: ShapeStyle {
        let base: Color
        let accent: Color
        let amount: Float

        func resolve(in environment: EnvironmentValues) -> Color.Resolved {
            let a = base.resolve(in: environment)
            let b = accent.resolve(in: environment)
            func mix(_ x: Float, _ y: Float) -> Float { x + (y - x) * amount }
            return .init(red: mix(a.red, b.red), green: mix(a.green, b.green),
                         blue: mix(a.blue, b.blue), opacity: mix(a.opacity, b.opacity))
        }
    }

    private var badgeInk: Ink {
        let work = style.phase == .active || style.phase == .queued
        let amount: Float = work ? 0.40 : 0.78
        return Ink(base: work && scheme == .dark ? .secondary : .primary, accent: tint,
                   amount: contrast == .increased ? 0 : (scheme == .light ? 0.45 : amount))
    }

    private var badgeOpacity: Double {
        switch style.phase {
        case .active, .queued: 0.05
        case .waiting: 0
        case .action, .paused, .failed: 0.11
        }
    }

    private var tint: Color {
        switch style.phase {
        case .action, .paused: .orange
        case .active, .queued: .blue
        case .waiting: .secondary
        case .failed: .red
        }
    }

    private func spokenStep(_ index: Int) -> Text {
        let role: LocalizedStringResource = index == current ? .AutomationTimeline.now
            : index < current ? .AutomationTimeline.before : .AutomationTimeline.next
        let prefix = index == current && !iconOnly ? Text(role) + Text(verbatim: ", ") + badgeText : Text(role)
        return prefix + Text(verbatim: ", " + steps[index])
    }
}
