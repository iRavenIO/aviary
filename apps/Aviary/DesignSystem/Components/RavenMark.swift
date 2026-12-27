import SwiftUI

/// The mark of the app: the raven as one line that looks to the right, with a filled beak. The
/// line is the text colour and the beak is the accent, in both appearances. Up to 32 pt it is
/// drawn with the thicker line. The drawing is that of `packaging/artwork/raven-ink.svg`;
/// nothing rotates it, fills it or gives it another colour.
public struct RavenMark: View {
    public init() {}

    public var body: some View {
        Canvas { context, size in
            let side = min(size.width, size.height)
            guard side > 0 else { return }
            let scale = side / RavenDrawing.side
            let place = CGAffineTransform(
                translationX: (size.width - side) / 2, y: (size.height - side) / 2
            ).scaledBy(x: scale, y: scale)
            let stroke = StrokeStyle(
                lineWidth: RavenDrawing.lineWidth(side: side) * scale, lineCap: .round,
                lineJoin: .round)
            let beak = RavenDrawing.beak.applying(place)
            context.fill(beak, with: .color(Color.av.accent))
            context.stroke(beak, with: .color(Color.av.accent), style: stroke)
            context.stroke(
                RavenDrawing.line.applying(place), with: .color(Color.av.textPrimary),
                style: stroke)
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
    }
}

/// The two parts of the raven, on a square of 430 by 430.
enum RavenDrawing {
    static let side = 430.0
    /// Up to this many points the thicker line is used, as in the `-small` drawings.
    static let smallSide = 32.0

    static func lineWidth(side: Double) -> Double { side <= smallSide ? 27 : 15 }

    static let beak = path(
        """
        M 337.67 107.18 L 408.00 95.39 L 395.63 79.37 C 390.38 72.57 382.47 68.35 373.90 67.78 \
        L 328.63 64.73
        """)

    static let line = path(
        """
        M 338.31 231.28 C 345.70 233.24 353.84 232.39 360.98 228.26 L 340.05 191.88 L 340.05 \
        191.91 M 340.00 190.80 C 347.28 194.39 357.44 196.61 368.97 190.25 L 334.77 130.75 M \
        339.05 90.99 C 338.20 67.80 318.20 49.48 294.56 51.25 C 275.90 52.65 260.50 66.37 \
        256.97 84.75 L 235.22 165.20 M 334.60 130.72 L 339.01 94.83 C 339.08 93.55 339.09 \
        92.27 339.05 90.98 M 235.22 165.20 L 22.00 378.42 L 51.70 382.66 C 64.16 384.44 76.74 \
        380.25 85.64 371.35 L 102.38 354.61 L 241.56 329.20 C 291.84 320.01 330.00 280.29 \
        338.31 231.28 M 270.35 243.20 L 229.72 283.83 C 218.22 295.33 200.92 298.72 185.93 \
        292.42 L 170.88 286.10 M 217.96 239.02 L 167.83 289.15 C 156.34 300.65 139.03 304.04 \
        124.04 297.74 L 112.52 292.90 M 211.43 337.50 L 197.50 351.84 L 220.00 375.00 L 259.32 \
        375.00 M 260.00 329.39 L 237.50 352.20 L 260.00 375.00 L 284.32 375.00
        """)

    /// Reads a drawing of absolute points: `M` starts a line, `L` draws one and `C` a curve.
    static func path(_ text: String) -> Path {
        var path = Path()
        var words = text.split(whereSeparator: \.isWhitespace)[...]
        func point() -> CGPoint {
            let x = words.popFirst().flatMap { Double($0) } ?? 0
            let y = words.popFirst().flatMap { Double($0) } ?? 0
            return CGPoint(x: x, y: y)
        }
        while let command = words.popFirst() {
            switch command {
            case "M": path.move(to: point())
            case "L": path.addLine(to: point())
            case "C":
                let first = point()
                let second = point()
                path.addCurve(to: point(), control1: first, control2: second)
            default: preconditionFailure("Unknown command \(command) in the raven's drawing")
            }
        }
        return path
    }
}

#Preview("RavenMark · Dark") {
    PreviewPanel(scheme: .dark) { RavenMarkGallery() }
}

#Preview("RavenMark · Light") {
    PreviewPanel(scheme: .light) { RavenMarkGallery() }
}

private struct RavenMarkGallery: View {
    var body: some View {
        HStack(alignment: .bottom, spacing: Tokens.Spacing.l) {
            ForEach([16.0, 24, 32, 64, 128], id: \.self) { side in
                RavenMark().frame(width: side, height: side)
            }
        }
    }
}
