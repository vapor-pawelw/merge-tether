import AppKit
import SwiftUI
import Testing
@testable import MergeTether

@MainActor
struct BoardLaneLabelTests {
    @Test func boardLaneTitlesLeaveTheirCountsToTheBadges() {
        #expect(String(localized: .Board.boardLaneOwn) == "Mine")
        #expect(String(localized: .Board.boardLaneReviewing) == "Reviewing")
    }

    @Test func theLaneAndItsCountAreOneAccessibleButton() throws {
        var presses = 0
        let button = BoardLaneButton(title: .Board.boardLaneReviewing, count: 12, isSelected: false) {
            presses += 1
        }
        let host = NSHostingView(rootView: button.environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: .init(origin: .zero, size: host.fittingSize),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let center = CGPoint(x: host.bounds.midX, y: host.bounds.midY)
        let point = window.convertPoint(toScreen: host.convert(center, to: nil))
        let node = try #require(host.accessibilityHitTest(point) as AnyObject?)
        #expect(node.accessibilityRole?() == .button)
        #expect(node.accessibilityLabel?() == "Reviewing")
        let value: String? = node.accessibilityValue?()
        #expect(value == "12")
        let activated = node.accessibilityPerformPress?()
        #expect(activated == true)
        #expect(presses == 1)
    }

    @Test(arguments: [false, true])
    func theBadgeWidensOnlyWhenMoreDigitsNeedRoom(isSelected: Bool) {
        func size(_ count: Int) -> CGSize {
            NSHostingView(rootView: BoardLaneCountBadge(count: count, isSelected: isSelected)).fittingSize
        }

        let single = size(9)
        let double = size(10)
        let triple = size(100)
        #expect(single.height > 0 && single.width == single.height)
        #expect(size(0) == single)
        #expect(double.width > single.width && double.height == single.height)
        #expect(triple.width > double.width && triple.height == single.height)
    }

    @Test(arguments: [0, 4, 12, 108])
    func selectingALaneKeepsItsBadgeSize(count: Int) {
        let selected = NSHostingView(rootView: BoardLaneCountBadge(count: count, isSelected: true))
        let unselected = NSHostingView(rootView: BoardLaneCountBadge(count: count, isSelected: false))
        #expect(selected.fittingSize == unselected.fittingSize)
    }
}
