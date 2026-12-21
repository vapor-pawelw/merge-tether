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
    var isPresented = false
    private(set) var isPinned = false
    var wantsPresentation: Bool { isPinned || overLabel || overPopover }

    mutating func togglePin() {
        if isPinned {
            self = .init()
        } else {
            isPinned = true
            isPresented = true
        }
    }

    @MainActor
    func updatePresentation(_ isPresented: Binding<Bool>) async {
        guard wantsPresentation != isPresented.wrappedValue else { return }
        // Ignore quick passes and allow time to cross the gap to selectable text.
        do { try await Task.sleep(for: .milliseconds(wantsPresentation ? 200 : 120)) } catch { return }
        guard !Task.isCancelled else { return }
        isPresented.wrappedValue = wantsPresentation
    }
}

private struct BoardHoverPopover<Details: View>: ViewModifier {
    @Binding var hover: BoardHoverPopoverState
    let anchor: PopoverAttachmentAnchor
    @ViewBuilder let details: () -> Details

    func body(content: Content) -> some View {
        content
            .boardPopover(isPresented: $hover.isPresented, anchor: anchor) {
                details()
                    .contentShape(Rectangle())
                    .onHover { hover.overPopover = $0 }
            }
            .task(id: hover.wantsPresentation) { await hover.updatePresentation($hover.isPresented) }
            .onChange(of: hover.isPresented) { _, visible in
                if !visible { hover = .init() }
            }
            .onDisappear { hover = .init() }
    }
}

extension View {
    func boardHoverPopover<Details: View>(state: Binding<BoardHoverPopoverState>,
                                          anchor: PopoverAttachmentAnchor = .rect(.bounds),
                                          @ViewBuilder content: @escaping () -> Details) -> some View {
        modifier(BoardHoverPopover(hover: state, anchor: anchor, details: content))
    }

    func boardBadgePopover<Details: View>(isPresented: Binding<Bool>,
                                         @ViewBuilder content: @escaping () -> Details) -> some View {
        boardHeaderControlHover()
            .boardPopover(isPresented: isPresented, content: content)
    }

    fileprivate func boardPopover<Details: View>(isPresented: Binding<Bool>,
                                                anchor: PopoverAttachmentAnchor = .rect(.bounds),
                                                @ViewBuilder content: @escaping () -> Details) -> some View {
        popover(isPresented: isPresented, attachmentAnchor: anchor, arrowEdge: .bottom) {
            content().onExitCommand { isPresented.wrappedValue = false }
        }
        .preference(key: BoardDetailPopoverPresentedKey.self, value: isPresented.wrappedValue)
        .onDisappear { isPresented.wrappedValue = false }
    }
}
#endif
