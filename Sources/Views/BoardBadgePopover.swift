import SwiftUI

struct BoardBadgePopover<Label: View, PopoverContent: View>: View {
    @ViewBuilder let label: () -> Label
    @ViewBuilder let popover: () -> PopoverContent
    @State private var isPresented = false
    #if os(macOS)
    @State private var hover = BoardBadgeHoverState()
    @State private var hoverTask: Task<Void, Never>?
    #endif

    var body: some View {
        Button(action: openOnClick, label: label)
            .buttonStyle(.plain)
            #if os(macOS)
            .onHover { hovering in
                hover.badgeHovered = hovering
                updateHover()
            }
            .popover(isPresented: $isPresented, arrowEdge: .bottom) {
                popover().onHover { hovering in
                    hover.popoverHovered = hovering
                    updateHover()
                }
            }
            .onChange(of: isPresented) { _, visible in
                if !visible {
                    hoverTask?.cancel()
                    hover.dismiss()
                }
            }
            .onDisappear {
                hoverTask?.cancel()
                hover = .init()
                isPresented = false
            }
            .preference(key: BoardDetailPopoverPresentedKey.self, value: isPresented)
            #else
            .popover(isPresented: $isPresented, arrowEdge: .bottom) {
                popover().presentationCompactAdaptation(.popover)
            }
            #endif
    }

    private func openOnClick() {
        #if os(macOS)
        hoverTask?.cancel()
        hover.pin()
        isPresented = true
        #else
        isPresented.toggle()
        #endif
    }

    #if os(macOS)
    private func updateHover() {
        hoverTask?.cancel()
        guard let target = hover.target, target != isPresented else { return }
        hoverTask = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(target ? 250 : 180)) } catch { return }
            guard !Task.isCancelled else { return }
            isPresented = target
        }
    }
    #endif
}

#if os(macOS)
struct BoardBadgeHoverState {
    var badgeHovered = false
    var popoverHovered = false
    private var pinned = false

    var target: Bool? { pinned ? nil : badgeHovered || popoverHovered }

    mutating func pin() { pinned = true }

    mutating func dismiss() {
        pinned = false
        popoverHovered = false
    }
}
#endif
