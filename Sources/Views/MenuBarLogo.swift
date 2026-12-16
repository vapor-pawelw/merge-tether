import AppKit

/// Two open branch tips and a solid merge node, simplified for the menu bar.
@MainActor
enum MenuBarLogo {
    private static let neutralImage = makeImage(needsAttention: false)
    private static let attentionImage = makeImage(needsAttention: true)

    static func image(needsAttention: Bool) -> NSImage {
        needsAttention ? attentionImage : neutralImage
    }

    private static func makeImage(needsAttention: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            (needsAttention ? NSColor.systemOrange : NSColor.labelColor).withAlphaComponent(1).setFill()
            let mark = NSBezierPath()
            mark.windingRule = .evenOdd
            func curve(_ x1: CGFloat, _ y1: CGFloat, _ x2: CGFloat, _ y2: CGFloat, _ x: CGFloat, _ y: CGFloat) {
                mark.curve(to: NSPoint(x: x, y: y),
                           controlPoint1: NSPoint(x: x1, y: y1), controlPoint2: NSPoint(x: x2, y: y2))
            }

            // The left branch disappears behind the right one.
            mark.move(to: NSPoint(x: 0.8, y: 4.65))
            curve(0.8, 3, 2.1, 1.7, 3.75, 1.7)
            curve(5.35, 1.7, 6.5, 2.85, 6.68, 4.35)
            curve(6.82, 5.34, 7.42, 5.66, 8.38, 6.04)
            curve(7.42, 6.55, 6.52, 7.1, 5.76, 7.85)
            curve(3.03, 7.56, 0.8, 7.02, 0.8, 4.65)
            mark.close()

            // The right branch wraps around the merge node.
            mark.move(to: NSPoint(x: 14.25, y: 0.75))
            curve(15.9, 0.75, 17.2, 2.03, 17.2, 3.7)
            curve(17.2, 7.64, 11.03, 7.94, 8.24, 10.22)
            curve(9.18, 9.93, 10.2, 9.7, 10.96, 9.54)
            curve(11.92, 10.32, 12.48, 11.36, 12.48, 12.68)
            curve(12.48, 14.97, 10.94, 16.7, 8.7, 16.7)
            curve(6.42, 16.7, 4.92, 15, 4.92, 12.75)
            curve(4.92, 7.35, 10.86, 8.12, 11.34, 3.37)
            curve(11.52, 1.85, 12.7, 0.75, 14.25, 0.75)
            mark.close()

            mark.appendOval(in: NSRect(x: 2.5, y: 3.4, width: 2.5, height: 2.5))
            mark.appendOval(in: NSRect(x: 13, y: 2.45, width: 2.5, height: 2.5))
            mark.fill()
            return true
        }
        image.isTemplate = !needsAttention
        return image
    }
}
