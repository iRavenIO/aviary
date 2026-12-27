// Draws one SVG file into square PNG files with what a Mac has (AppKit reads SVG).
// Usage: swift scripts/svg-to-png.swift <file.svg> <pixels>:<file.png> [<pixels>:<file.png> ...]
import AppKit

func fail(_ text: String) -> Never {
    FileHandle.standardError.write(Data("svg-to-png: \(text)\n".utf8))
    exit(1)
}

let arguments = CommandLine.arguments.dropFirst()
guard let source = arguments.first, arguments.count > 1 else {
    fail("usage: svg-to-png.swift <file.svg> <pixels>:<file.png> ...")
}
guard let image = NSImage(contentsOfFile: source), image.isValid else {
    fail("cannot read \(source)")
}

for target in arguments.dropFirst() {
    let parts = target.split(separator: ":", maxSplits: 1).map(String.init)
    guard parts.count == 2, let side = Int(parts[0]), side > 0 else {
        fail("cannot read \(target)")
    }
    guard
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)?.retagging(with: .sRGB),
        let context = NSGraphicsContext(bitmapImageRep: bitmap)
    else { fail("cannot make a picture of \(side) pixels") }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    context.imageInterpolation = .high
    image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
    NSGraphicsContext.restoreGraphicsState()
    guard let data = bitmap.representation(using: .png, properties: [:]) else {
        fail("cannot write \(parts[1])")
    }
    do { try data.write(to: URL(fileURLWithPath: parts[1])) } catch { fail("\(error)") }
}
