import SwiftUI

struct BoardBadgePopover<Label: View, PopoverContent: View>: View {
    @ViewBuilder let label: () -> Label
    @ViewBuilder let popover: () -> PopoverContent
    @State private var isPresented = false

    var body: some View {
        Button(action: { isPresented.toggle() }, label: label)
            .buttonStyle(.plain)
            #if os(macOS)
            .boardBadgePopover(isPresented: $isPresented, content: popover)
            #else
            .popover(isPresented: $isPresented, arrowEdge: .bottom) {
                popover().presentationCompactAdaptation(.popover)
            }
            #endif
    }
}

#if os(macOS)
struct BoardHoverPopoverState {
    var overLabel = false
    var overPopover = false
    var isHovered: Bool { overLabel || overPopover }

    @MainActor
    func updatePresentation(_ isPresented: Binding<Bool>) async {
        guard isHovered != isPresented.wrappedValue else { return }
        // Ignore quick passes and allow time to cross the gap to selectable text.
        do { try await Task.sleep(for: .milliseconds(isHovered ? 200 : 120)) } catch { return }
        guard !Task.isCancelled else { return }
        isPresented.wrappedValue = isHovered
    }
}

private struct BoardHoverPopover<Details: View>: ViewModifier {
    @ViewBuilder let details: () -> Details
    @State private var hover = BoardHoverPopoverState()
    @State private var isPresented = false

    func body(content: Content) -> some View {
        content
            .onHover { hover.overLabel = $0 }
            .boardPopover(isPresented: $isPresented) {
                details()
                    .contentShape(Rectangle())
                    .onHover { hover.overPopover = $0 }
            }
            .task(id: hover.isHovered) { await hover.updatePresentation($isPresented) }
            .onChange(of: isPresented) { _, visible in
                if !visible { hover = .init() }
            }
            .onDisappear { hover = .init() }
    }
}

extension View {
    @ViewBuilder
    func boardHoverPopover<Details: View>(enabled: Bool, @ViewBuilder content: @escaping () -> Details) -> some View {
        if enabled {
            modifier(BoardHoverPopover(details: content))
        } else {
            self
        }
    }

    func boardBadgePopover<Details: View>(isPresented: Binding<Bool>,
                                         @ViewBuilder content: @escaping () -> Details) -> some View {
        boardHeaderControlHover()
            .boardPopover(isPresented: isPresented, content: content)
    }

    fileprivate func boardPopover<Details: View>(isPresented: Binding<Bool>,
                                                @ViewBuilder content: @escaping () -> Details) -> some View {
        popover(isPresented: isPresented, arrowEdge: .bottom) {
            content().onExitCommand { isPresented.wrappedValue = false }
        }
        .preference(key: BoardDetailPopoverPresentedKey.self, value: isPresented.wrappedValue)
        .onDisappear { isPresented.wrappedValue = false }
    }
}
#endif
