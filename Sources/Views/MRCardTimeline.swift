import MergeTetherRemote
import SwiftUI

/// The two clients share the same order, emphasis and compact fallback.
struct MRCardTimeline: View {
    let steps: [String]
    let current: Int
    let style: RemoteCardStepStyle
    let startedAt: Date?

    @ScaledMetric(relativeTo: .caption) private var columnWidth: CGFloat = 88
    @ScaledMetric(relativeTo: .caption) private var verificationSideWidth: CGFloat = 78
    @ScaledMetric(relativeTo: .caption) private var badgeHeight: CGFloat = 20
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ViewThatFits(in: .horizontal) {
            if typeSize < .xxLarge {
                HStack(alignment: .top, spacing: 0) {
                    ForEach(steps.indices, id: \.self) { index in
                        let width = style.needsVerification == true && index != current ? verificationSideWidth : columnWidth
                        VStack(spacing: 4) {
                            HStack(spacing: 5) {
                                connector(to: index)
                                marker(index)
                                connector(to: index + 1)
                            }
                            .frame(height: badgeHeight)
                            caption(index).multilineTextAlignment(.center).padding(.horizontal, 3)
                                .frame(minWidth: width, idealWidth: width, maxWidth: .infinity)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(spokenStep(index))
                    }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(steps.indices, id: \.self) { index in
                    let layout = index == current && typeSize.isAccessibilitySize
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                        : AnyLayout(HStackLayout(spacing: 8))
                    layout {
                        marker(index)
                        caption(index)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(spokenStep(index))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func caption(_ index: Int) -> some View {
        Text(verbatim: steps[index])
            .font(.subheadline.weight(index == current ? .semibold : .medium))
            .foregroundStyle(index == current ? .primary : .secondary)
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
            .foregroundStyle(completed ? previousTint : Color.secondary)
            .opacity(steps.indices.contains(index) && index != 0 ? 0.6 : 0)
    }

    @ViewBuilder private func marker(_ index: Int) -> some View {
        if index == current {
            HStack(spacing: 4) {
                if style.phase == .active {
                    ProgressView().controlSize(.mini).tint(tint)
                } else {
                    Image(systemName: symbol)
                }
                badgeText.monospacedDigit().foregroundStyle(scheme == .light ? Color.primary : tint)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 8).padding(.vertical, 2)
            .background(tint.opacity(0.13), in: Capsule())
            .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: true)
        } else if index < current {
            Image(systemName: style.previousFailure == nil ? "checkmark.circle.fill" : "xmark.circle.fill")
                .font(.callout.weight(.semibold)).foregroundStyle(previousTint)
        } else {
            Circle().strokeBorder(style: .init(lineWidth: 1.25, dash: [3, 2]))
                .frame(width: 14, height: 14).foregroundStyle(.secondary)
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

    private var previousTint: Color { style.previousFailure == nil ? .green : .red }

    private var tint: Color {
        switch style.phase {
        case .action, .paused: .orange
        case .active, .queued: .blue
        case .waiting: .purple
        case .failed: .red
        }
    }

    private func spokenStep(_ index: Int) -> Text {
        let role: LocalizedStringResource = index == current ? .AutomationTimeline.now
            : index < current ? .AutomationTimeline.before : .AutomationTimeline.next
        let prefix = index == current ? Text(role) + Text(verbatim: ", ") + badgeText : Text(role)
        return prefix + Text(verbatim: ", " + steps[index])
    }
}
