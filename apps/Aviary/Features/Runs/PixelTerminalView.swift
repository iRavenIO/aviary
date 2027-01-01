import AppKit
import SwiftTerm

/// A terminal whose cells are a whole number of the screen's pixels wide. SwiftTerm draws lines
/// and blocks itself and rounds their place to pixels, but places text by the exact width of a
/// letter. Only when both are the same does a line stand in its column far to the right.
class PixelTerminalView: TerminalView {
    private var nominal: NSFont?

    /// Sets a monospaced font at the size nearest to `font` that fits the screen.
    func setCellFont(_ font: NSFont) {
        nominal = font
        fitToPixels()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        fitToPixels()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        fitToPixels()
    }

    private func fitToPixels() {
        guard let nominal else { return }
        let scale =
            window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        let fitted = Self.fitted(nominal, scale: scale)
        if fitted != font { font = fitted }
    }

    static func cellWidth(_ font: NSFont) -> CGFloat {
        font.advancement(forGlyph: font.glyph(withName: "W")).width
    }

    static func fitted(_ font: NSFont, scale: CGFloat) -> NSFont {
        let width = cellWidth(font)
        guard width > 0, scale > 0 else { return font }
        let cell = max(1, (width * scale).rounded()) / scale
        return NSFont(descriptor: font.fontDescriptor, size: font.pointSize * cell / width) ?? font
    }
}
