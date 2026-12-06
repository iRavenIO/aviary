// Draws the background of the Aviary disk image window: a dark surface like the app's,
// Aviary's raven as a faint outline at the lower left, two tiles where Finder puts the app
// and the Applications folder, an arrow between them and the line "Drag Aviary to
// Applications". The picture is fixed, so it has its own surface; the tiles are a middle
// tone, so Finder's black label (light mode) and white label (dark mode) both read on them.
//
// Usage, from the repository root:
//   swift packaging/dmg/make-background.swift
// It writes packaging/dmg/background.png (1x) and packaging/dmg/background@2x.png (2x).
// The positions below must match the layout in scripts/make-dmg.sh.
import AppKit

let width: CGFloat = 660
let height: CGFloat = 400
let appCenter = CGPoint(x: 260, y: 205)  // Finder coordinates: from the top left
let appsCenter = CGPoint(x: 510, y: 205)

let root = FileManager.default.currentDirectoryPath
let ravenPath = root + "/apps/Aviary/Resources/Brand/raven-2048.png"
let outDir = root + "/packaging/dmg"

func hex(_ value: String, _ alpha: CGFloat = 1) -> NSColor {
    let scanner = Scanner(string: String(value.dropFirst()))
    var number: UInt64 = 0
    scanner.scanHexInt64(&number)
    return NSColor(
        srgbRed: CGFloat((number >> 16) & 0xFF) / 255,
        green: CGFloat((number >> 8) & 0xFF) / 255,
        blue: CGFloat(number & 0xFF) / 255,
        alpha: alpha)
}

// Tokens.swift, dark appearance.
let bgWindow = hex("#14151F")
let accent = hex("#6335C4")
let accentChart = hex("#8E5BEB")
let textPrimary = hex("#F0F2F3")
let textSecondary = hex("#A8AEB4")
// A middle tone: about 5.6:1 against white text and 3.7:1 against black text.
let tile = hex("#6B5F9A")

guard let raven = NSImage(contentsOfFile: ravenPath) else {
    FileHandle.standardError.write("make-background: cannot read \(ravenPath)\n".data(using: .utf8)!)
    exit(1)
}

/// Converts a Finder point (top left origin) to a drawing point (bottom left origin).
func flip(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x, y: height - point.y) }

func draw() {
    // The surface, with a soft accent glow at the top, as in the app's window ground.
    bgWindow.setFill()
    NSRect(x: 0, y: 0, width: width, height: height).fill()
    let glow = NSGradient(colors: [accent.withAlphaComponent(0.35), accent.withAlphaComponent(0)])!
    glow.draw(fromCenter: NSPoint(x: width / 2, y: height + 40), radius: 0,
              toCenter: NSPoint(x: width / 2, y: height + 40), radius: 360, options: [])

    // The raven, faint, at the lower left, beak to the right.
    let ravenSize: CGFloat = 190
    raven.draw(in: NSRect(x: -28, y: -14, width: ravenSize, height: ravenSize),
               from: .zero, operation: .sourceOver, fraction: 0.30)

    // The tiles under the two icons and their labels.
    for center in [appCenter, appsCenter] {
        let c = flip(center)
        let rect = NSRect(x: c.x - 82, y: c.y - 104, width: 164, height: 184)
        let path = NSBezierPath(roundedRect: rect, xRadius: 18, yRadius: 18)
        tile.withAlphaComponent(0.92).setFill()
        path.fill()
        accentChart.withAlphaComponent(0.55).setStroke()
        path.lineWidth = 1
        path.stroke()
    }

    // The arrow between the tiles.
    let y = height - appCenter.y
    let start = NSPoint(x: appCenter.x + 92, y: y)
    let end = NSPoint(x: appsCenter.x - 92, y: y)
    let shaft = NSBezierPath()
    shaft.move(to: start)
    shaft.line(to: NSPoint(x: end.x - 4, y: y))
    shaft.lineWidth = 4
    shaft.lineCapStyle = .round
    accentChart.setStroke()
    shaft.stroke()
    let head = NSBezierPath()
    head.move(to: NSPoint(x: end.x - 14, y: y + 11))
    head.line(to: end)
    head.line(to: NSPoint(x: end.x - 14, y: y - 11))
    head.lineWidth = 4
    head.lineCapStyle = .round
    head.lineJoinStyle = .round
    head.stroke()

    // The line on top, and a quieter second line.
    let style = NSMutableParagraphStyle()
    style.alignment = .center
    let title = NSAttributedString(
        string: "Drag Aviary to Applications",
        attributes: [
            .font: NSFont.systemFont(ofSize: 22, weight: .semibold),
            .foregroundColor: textPrimary,
            .paragraphStyle: style,
        ])
    title.draw(in: NSRect(x: 0, y: height - 62, width: width, height: 30))
    let hint = NSAttributedString(
        string: "Then open Aviary from your Applications folder.",
        attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .regular),
            .foregroundColor: textSecondary,
            .paragraphStyle: style,
        ])
    hint.draw(in: NSRect(x: 0, y: height - 86, width: width, height: 20))
}

func render(scale: CGFloat, to path: String) {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(width * scale), pixelsHigh: Int(height * scale),
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: width, height: height)  // sets the DPI to 72 * scale
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current?.imageInterpolation = .high
    draw()
    NSGraphicsContext.restoreGraphicsState()
    guard let data = rep.representation(using: .png, properties: [:]) else {
        FileHandle.standardError.write("make-background: cannot encode \(path)\n".data(using: .utf8)!)
        exit(1)
    }
    try! data.write(to: URL(fileURLWithPath: path))
    print("make-background: wrote \(path)")
}

render(scale: 1, to: outDir + "/background.png")
render(scale: 2, to: outDir + "/background@2x.png")
