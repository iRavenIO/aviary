import AppKit
import AviaryDesignSystem
import SwiftUI

/// The picture of the menu bar item: the raven, and the raven with a point while an agent asks
/// for access. Both are templates, so the menu bar gives them its own colour.
enum MenuBarIcon {
    static let side: CGFloat = 18
    /// The point stands at the lower right, where the raven leaves room.
    static let pointSide: CGFloat = 5.5
    static let pointGap: CGFloat = 1.5

    static func label(requestOpen: Bool) -> String {
        requestOpen ? "Aviary: an agent asks for access" : "Aviary"
    }

    /// `raven` is the template of the asset catalogue.
    static func image(raven: NSImage, requestOpen: Bool) -> NSImage {
        let size = NSSize(width: side, height: side)
        let image = NSImage(size: size, flipped: false) { bounds in
            raven.draw(in: bounds)
            if requestOpen {
                let point = NSRect(
                    x: bounds.maxX - pointSide, y: bounds.minY, width: pointSide,
                    height: pointSide)
                // A clear edge keeps the point apart from the raven's line.
                let context = NSGraphicsContext.current
                context?.compositingOperation = .destinationOut
                // Any solid ink: of a template only the shape counts.
                NSColor(Color.av.textPrimary).setFill()
                NSBezierPath(ovalIn: point.insetBy(dx: -pointGap, dy: -pointGap)).fill()
                context?.compositingOperation = .sourceOver
                NSBezierPath(ovalIn: point).fill()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = label(requestOpen: requestOpen)
        return image
    }
}
