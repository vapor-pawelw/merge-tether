import SwiftUI

struct BoardLaneCountBadge: View {
    let count: Int
    let isSelected: Bool
    #if os(iOS)
    @ScaledMetric(relativeTo: .caption) private var diameter: CGFloat = 20
    #else
    private let diameter: CGFloat = 17
    #endif

    var body: some View {
        Text(count, format: .number)
            .font(.caption.weight(.bold))
            .monospacedDigit()
            .foregroundStyle(isSelected ? Color.white : Color.primary.opacity(0.74))
            .padding(.horizontal, diameter / 4)
            .frame(minWidth: diameter, minHeight: diameter)
            .background(isSelected ? Color(red: 0.02, green: 0.42, blue: 0.83) : Color.secondary.opacity(0.18),
                        in: Capsule())
            .fixedSize()
    }
}

struct BoardLaneLabel: View {
    let title: LocalizedStringResource
    let count: Int
    var isSelected = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 6))
        layout {
            Text(title)
            BoardLaneCountBadge(count: count, isSelected: isSelected)
        }
        .accessibilityElement(children: .combine)
    }
}

struct BoardLaneButton: View {
    let title: LocalizedStringResource
    let count: Int
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            BoardLaneLabel(title: title, count: count, isSelected: isSelected)
                #if os(iOS)
                .font(.subheadline.weight(isSelected ? .bold : .medium))
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: 44, maxHeight: .infinity)
                .background(isSelected ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.07),
                            in: RoundedRectangle(cornerRadius: 12))
                #else
                .font(.callout.weight(.medium))
                .padding(.horizontal, 10)
                .frame(minHeight: 24)
                .background {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 5)
                            .fill(Color(nsColor: .controlBackgroundColor))
                            .shadow(color: .black.opacity(0.12), radius: 1, y: 1)
                    }
                }
                #endif
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(count, format: .number))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
