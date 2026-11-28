import SwiftUI

private struct DiscussionCardSpaceKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}

private struct DiscussionControlFrames: PreferenceKey {
    static let defaultValue: [CGRect] = []

    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) {
        value.append(contentsOf: nextValue())
    }
}

extension View {
    func discussionCardTap(_ toggle: @escaping () -> Void) -> some View {
        modifier(DiscussionCardTap(toggle: toggle))
    }

    func discussionControl() -> some View {
        modifier(DiscussionControlTap())
    }
}

private extension EnvironmentValues {
    var discussionCardSpace: Namespace.ID? {
        get { self[DiscussionCardSpaceKey.self] }
        set { self[DiscussionCardSpaceKey.self] = newValue }
    }
}

private struct DiscussionCardTap: ViewModifier {
    let toggle: () -> Void
    @Namespace private var space
    @State private var controlFrames: [CGRect] = []

    func body(content: Content) -> some View {
        content
            .environment(\.discussionCardSpace, space)
            .coordinateSpace(.named(space))
            .onPreferenceChange(DiscussionControlFrames.self) { controlFrames = $0 }
            .contentShape(Rectangle())
            .gesture(SpatialTapGesture(coordinateSpace: .named(space)).onEnded { tap in
                // Disabled controls can let taps fall through to the card.
                guard !controlFrames.contains(where: { $0.contains(tap.location) }) else { return }
                toggle()
            })
    }
}

private struct DiscussionControlTap: ViewModifier {
    @Environment(\.discussionCardSpace) private var space

    func body(content: Content) -> some View {
        content.background {
            if let space {
                GeometryReader { geometry in
                    Color.clear.preference(key: DiscussionControlFrames.self, value: [geometry.frame(in: .named(space))])
                }
                .allowsHitTesting(false)
            }
        }
    }
}
