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
extension View {
    func boardBadgePopover<Details: View>(isPresented: Binding<Bool>,
                                         @ViewBuilder content: @escaping () -> Details) -> some View {
        boardHeaderControlHover()
            .boardPopover(isPresented: isPresented, content: content)
    }

    func boardPopover<Details: View>(isPresented: Binding<Bool>,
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
