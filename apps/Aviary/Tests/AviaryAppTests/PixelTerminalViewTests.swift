import AppKit
import SwiftTerm
import Testing

/// Lines and letters in the same, far column. The view draws into a bitmap, as in
/// `cacheDisplay`; the window says which scale its screen has.
@MainActor @Suite struct PixelTerminalViewTests {
    private final class ScaledWindow: NSWindow {
        var scale: CGFloat = 1
        override var backingScaleFactor: CGFloat { scale }
    }

    private static let column = 210
    private static let size = NSSize(width: 1900, height: 60)

    @Test(arguments: [1, 2]) func aCellIsAWholeNumberOfPixels(scale: Int) {
        for points in [11.0, 12, 13] {
            let font = NSFont.monospacedSystemFont(ofSize: points, weight: .regular)
            let fitted = PixelTerminalView.fitted(font, scale: CGFloat(scale))
            let pixels = PixelTerminalView.cellWidth(fitted) * CGFloat(scale)
            #expect(abs(pixels - pixels.rounded()) < 0.0001)
            #expect(abs(fitted.pointSize - points) < 1)
        }
    }

    /// Row 1 holds a line, which the view draws itself, and row 2 a letter under it.
    @Test(arguments: [1, 2]) func aLineStandsInTheColumnOfALetter(scale: Int) throws {
        let window = ScaledWindow(
            contentRect: NSRect(origin: .zero, size: Self.size), styleMask: [.borderless],
            backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.scale = CGFloat(scale)
        let view = PixelTerminalView(frame: NSRect(origin: .zero, size: Self.size))
        view.setCellFont(NSFont.monospacedSystemFont(ofSize: 12, weight: .regular))
        view.nativeBackgroundColor = .black
        view.nativeForegroundColor = .white
        window.contentView?.addSubview(view)
        let blank = String(repeating: " ", count: Self.column)
        view.feed(text: "\(blank)│\r\n\(blank)|\u{1b}[?25l")

        let rep = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(Self.size.width) * scale,
                pixelsHigh: Int(Self.size.height) * scale, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                bitsPerPixel: 0))
        rep.size = Self.size
        view.cacheDisplay(in: view.bounds, to: rep)

        let cell = PixelTerminalView.cellWidth(view.font)
        let row = Int((view.font.ascender - view.font.descender + view.font.leading).rounded(.up))
        let line = try #require(middle(rep, y: row * scale / 2, scale: scale))
        let letter = try #require(middle(rep, y: (row + row / 2) * scale, scale: scale))
        #expect(abs(line - letter) <= 1)
        #expect(Int(line / cell) == Self.column)
    }

    /// The middle, in points, of what is bright in one row of pixels left of the scroll bar.
    private func middle(_ rep: NSBitmapImageRep, y: Int, scale: Int) -> CGFloat? {
        let bright = (0..<(rep.pixelsWide - 30 * scale)).filter {
            (rep.colorAt(x: $0, y: y)?.brightnessComponent ?? 0) > 0.4
        }
        guard let first = bright.first, let last = bright.last else { return nil }
        return CGFloat(first + last + 1) / 2 / CGFloat(scale)
    }
}
