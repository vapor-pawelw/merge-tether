import Testing
@testable import MergeTether

struct BoardBadgePopoverTests {
    @Test func movingFromBadgeToPopoverKeepsTheHoverTargetOpen() {
        var hover = BoardBadgeHoverState()
        hover.badgeHovered = true
        #expect(hover.target == true)
        hover.badgeHovered = false
        #expect(hover.target == false)
        hover.popoverHovered = true
        #expect(hover.target == true)
        hover.popoverHovered = false
        #expect(hover.target == false)
    }

    @Test func clickingPinsThePopoverUntilItDismisses() {
        var hover = BoardBadgeHoverState()
        hover.badgeHovered = true
        hover.pin()
        hover.badgeHovered = false
        hover.popoverHovered = true
        #expect(hover.target == nil)
        hover.dismiss()
        #expect(hover.target == false)
        hover.badgeHovered = true
        #expect(hover.target == true)
    }
}
