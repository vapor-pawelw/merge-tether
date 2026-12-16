import AppKit

/// The owl sleeps until an item needs attention, then looks down at its card.
@MainActor
enum MenuBarLogo {
    private static let neutralImage = makeImage(needsAttention: false)
    private static let attentionImage = makeImage(needsAttention: true)

    static func image(needsAttention: Bool) -> NSImage {
        needsAttention ? attentionImage : neutralImage
    }

    private static func makeImage(needsAttention: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            (needsAttention ? NSColor.systemOrange : NSColor.labelColor).withAlphaComponent(1).setFill()
            drawOwl(in: context, needsAttention: needsAttention)
            return true
        }
        image.isTemplate = !needsAttention
        return image
    }

    private nonisolated static func drawOwl(in context: CGContext, needsAttention: Bool) {
        context.saveGState()
        defer { context.restoreGState() }
        // Fit the 24-unit artwork into the 18-point menu bar image.
        context.scaleBy(x: 18.0 / 24, y: 18.0 / 24)
        func move(_ x: CGFloat, _ y: CGFloat) { context.move(to: CGPoint(x: x, y: y)) }
        func line(_ x: CGFloat, _ y: CGFloat) { context.addLine(to: CGPoint(x: x, y: y)) }
        func quad(_ a: CGFloat, _ b: CGFloat, _ x: CGFloat, _ y: CGFloat) {
            context.addQuadCurve(to: CGPoint(x: x, y: y), control: CGPoint(x: a, y: b))
        }
        func curve(_ a: CGFloat, _ b: CGFloat, _ c: CGFloat, _ d: CGFloat, _ x: CGFloat, _ y: CGFloat) {
            context.addCurve(to: CGPoint(x: x, y: y),
                             control1: CGPoint(x: a, y: b), control2: CGPoint(x: c, y: d))
        }

        // Ear tufts and wings.
        move(3.55, 1.65)
        quad(3.49, 0.83, 4.29, 1.23)
        line(7.53, 2.95)
        quad(12, 1.29, 16.47, 2.95)
        line(19.71, 1.23)
        quad(20.51, 0.83, 20.45, 1.65)
        quad(20.42, 3.18, 19.97, 5.19)
        curve(21.72, 7.16, 22.09, 9.91, 21.58, 12.02)
        curve(22.49, 13.34, 22.88, 14.69, 22.64, 16.12)
        curve(22.01, 20.23, 17.68, 23.07, 12, 23.07)
        curve(6.32, 23.07, 1.99, 20.23, 1.36, 16.12)
        curve(1.12, 14.69, 1.51, 13.34, 2.42, 12.02)
        curve(1.91, 9.91, 2.28, 7.16, 4.03, 5.19)
        quad(3.58, 3.18, 3.55, 1.65)
        context.closePath()

        // Cutouts for the card and beak.
        move(7.46, 14.38)
        line(14.46, 14.38)
        line(16.54, 16.35)
        line(19.62, 14.25)
        curve(18.49, 16.11, 15.26, 17.12, 15.26, 18.73)
        quad(15.26, 19.89, 16.58, 20.45)
        line(7.42, 20.45)
        quad(8.74, 19.89, 8.74, 18.73)
        curve(8.74, 17.12, 5.51, 16.11, 4.38, 14.25)
        line(7.46, 16.35)
        context.closePath()
        move(10.6, 11.9)
        line(13.4, 11.9)
        line(12, 13.62)
        context.closePath()

        if needsAttention {
            context.addEllipse(in: CGRect(x: 3.64, y: 4.72, width: 7.71, height: 7.9))
            context.addEllipse(in: CGRect(x: 12.65, y: 4.72, width: 7.71, height: 7.9))
        } else {
            for x in [CGFloat(0), 8.75] {
                move(x + 4.53, 7.79)
                curve(x + 5.13, 7.36, x + 5.57, 7.75, x + 5.98, 8.26)
                quad(x + 7.62, 10.37, x + 9.24, 8.26)
                curve(x + 9.71, 7.67, x + 10.17, 7.41, x + 10.72, 7.79)
                curve(x + 11.21, 8.17, x + 11.13, 8.86, x + 10.65, 9.63)
                curve(x + 9.1, 12.06, x + 6.09, 12.06, x + 4.54, 9.63)
                curve(x + 4.05, 8.86, x + 3.99, 8.17, x + 4.53, 7.79)
                context.closePath()
            }
        }
        context.fillPath(using: .evenOdd)

        // The pupils meet the lower edge of each eye. Fill them separately to avoid seams.
        if needsAttention {
            context.fillEllipse(in: CGRect(x: 5.92, y: 8.12, width: 4.58, height: 4.58))
            context.fillEllipse(in: CGRect(x: 13.5, y: 8.12, width: 4.58, height: 4.58))
        }
    }
}
