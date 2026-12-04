import AppKit
import SwiftUI

/// A dot of the map, in degrees. The dot's area follows `weight` (0 to 1).
public struct WorldMapDot: Identifiable, Equatable, Sendable {
    public let id: String
    public let longitude: Double
    public let latitude: Double
    public let weight: Double
    /// Some of the connections were blocked: the dot takes the warning colour.
    public let hasBlocked: Bool
    /// What VoiceOver says for the dot.
    public let label: String

    public init(
        id: String, longitude: Double, latitude: Double, weight: Double, hasBlocked: Bool,
        label: String
    ) {
        self.id = id
        self.longitude = longitude
        self.latitude = latitude
        self.weight = weight
        self.hasBlocked = hasBlocked
        self.label = label
    }
}

/// The projection of the map: equirectangular, from 60 degrees south (no Antarctica) to 85 north.
public enum WorldMapGeometry {
    public static let minLatitude = -60.0
    public static let maxLatitude = 85.0
    public static let minRadius = 3.5
    public static let maxRadius = 16.0

    /// The place of a point in a frame of `size`: the whole world fits, centred, with square
    /// degrees.
    public static func point(
        longitude: Double, latitude: Double, in size: CGSize
    ) -> CGPoint {
        let scale = Self.scale(in: size)
        let width = 360 * scale
        let height = (maxLatitude - minLatitude) * scale
        let originX = (size.width - width) / 2
        let originY = (size.height - height) / 2
        return CGPoint(
            x: originX + (longitude + 180) * scale, y: originY + (maxLatitude - latitude) * scale)
    }

    public static func scale(in size: CGSize) -> Double {
        guard size.width > 0, size.height > 0 else { return 0 }
        return min(size.width / 360, size.height / (maxLatitude - minLatitude))
    }

    /// The radius of a dot: its area grows with the weight.
    public static func radius(weight: Double) -> Double {
        let w = min(1, max(0, weight.isFinite ? weight : 0))
        return (minRadius * minRadius + (maxRadius * maxRadius - minRadius * minRadius) * w)
            .squareRoot()
    }

    /// The dot a click at `location` hits: the nearest one whose circle (at least 8 points
    /// wide) holds it. Nil when none does.
    public static func hit(
        _ location: CGPoint, dots: [WorldMapDot], in size: CGSize
    ) -> WorldMapDot? {
        hit(location, dots: dots, in: size) { point(longitude: $0, latitude: $1, in: size) }
    }

    /// The same with the caller's projection (the zoomed and moved view).
    public static func hit(
        _ location: CGPoint, dots: [WorldMapDot], in size: CGSize,
        project: (Double, Double) -> CGPoint
    ) -> WorldMapDot? {
        var best: (WorldMapDot, Double)?
        for dot in dots {
            let center = project(dot.longitude, dot.latitude)
            let distance = hypot(location.x - center.x, location.y - center.y)
            let reach = max(8, radius(weight: dot.weight))
            if distance <= reach, best.map({ distance < $0.1 }) ?? true { best = (dot, distance) }
        }
        return best?.0
    }
}

/// A world map drawn from an outline, with one dot per country. About 220 pt high. A click on a
/// dot calls `onSelect` with its id; the selected dot has a ring. Dots can be reached with
/// VoiceOver, as a list of buttons.
public struct WorldMapView: View {
    public static let height = 220.0

    let land: [[CGPoint]]
    let dots: [WorldMapDot]
    let selection: String?
    let onSelect: (String) -> Void
    /// Where a point of the globe is in a frame: the caller's zoomed and moved view.
    let project: (Double, Double, CGSize) -> CGPoint
    /// A pinch or a scroll with Option: a factor over 1 zooms in.
    let onZoom: (Double) -> Void
    /// A drag moves the view by this many points.
    let onPan: (CGSize) -> Void
    @State private var lastDrag = CGSize.zero
    @State private var hovering = false
    @State private var monitor: Any?

    /// - Parameter land: rings of (longitude, latitude) points; filled with the even-odd rule.
    public init(
        land: [[CGPoint]], dots: [WorldMapDot], selection: String? = nil,
        project: ((Double, Double, CGSize) -> CGPoint)? = nil,
        onSelect: @escaping (String) -> Void = { _ in },
        onZoom: @escaping (Double) -> Void = { _ in }, onPan: @escaping (CGSize) -> Void = { _ in }
    ) {
        self.land = land
        self.dots = dots
        self.selection = selection
        self.project = project ?? { WorldMapGeometry.point(longitude: $0, latitude: $1, in: $2) }
        self.onSelect = onSelect
        self.onZoom = onZoom
        self.onPan = onPan
    }

    public var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            Canvas { context, size in
                var path = Path()
                for ring in land where ring.count >= 3 {
                    for (index, p) in ring.enumerated() {
                        let place = project(p.x, p.y, size)
                        if index == 0 { path.move(to: place) } else { path.addLine(to: place) }
                    }
                    path.closeSubpath()
                }
                // Map tokens of amendment C40 (ruling L12): the 1 pt border and the dot's
                // full-colour stroke reach 3:1 against what is behind them in both modes.
                context.fill(path, with: .color(Color.av.mapLand), style: FillStyle(eoFill: true))
                context.stroke(path, with: .color(Color.av.mapBorder), lineWidth: 1)
                for dot in dots {
                    let center = project(dot.longitude, dot.latitude, size)
                    let r = WorldMapGeometry.radius(weight: dot.weight)
                    let rect = CGRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r)
                    let colour = dot.hasBlocked ? Color.av.relaxed : Color.av.mapDot
                    context.fill(Path(ellipseIn: rect), with: .color(colour.opacity(0.75)))
                    context.stroke(Path(ellipseIn: rect), with: .color(colour), lineWidth: 1)
                    if dot.id == selection {
                        let ring = rect.insetBy(dx: -3, dy: -3)
                        context.stroke(
                            Path(ellipseIn: ring), with: .color(Color.av.textPrimary),
                            lineWidth: 1.5)
                    }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .local) { location in
                if let hit = WorldMapGeometry.hit(
                    location, dots: dots, in: size,
                    project: { project($0, $1, size) })
                {
                    onSelect(hit.id)
                }
            }
            .gesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { value in
                        onPan(
                            CGSize(
                                width: value.translation.width - lastDrag.width,
                                height: value.translation.height - lastDrag.height))
                        lastDrag = value.translation
                    }
                    .onEnded { _ in lastDrag = .zero }
            )
            .gesture(MagnifyGesture().onEnded { onZoom($0.magnification) })
            .onHover { hovering = $0 }
            .onAppear {
                // A scroll with Option held over the map zooms it; a plain scroll is left alone.
                monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
                    guard hovering, event.modifierFlags.contains(.option) else { return event }
                    onZoom(exp(event.scrollingDeltaY * 0.01))
                    return nil
                }
            }
            .onDisappear {
                if let monitor { NSEvent.removeMonitor(monitor) }
                monitor = nil
            }
            .accessibilityRepresentation {
                VStack {
                    ForEach(dots) { dot in
                        Button(dot.label) { onSelect(dot.id) }
                    }
                }
            }
        }
        .frame(height: Self.height)
        .background(Color.av.bgCard, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
        .clipShape(RoundedRectangle(cornerRadius: Tokens.Radius.card))
    }
}

/// Reads the map data sets that the design system bundles (`tools/geo/README.md`).
public enum GeoResources {
    /// The IP table, as bytes; nil when the resource is missing.
    public static func ipTable() -> Data? { NSDataAsset(name: "GeoIP", bundle: .module)?.data }

    /// The land outline and country label points, as bytes.
    public static func mapData() -> Data? { NSDataAsset(name: "GeoMap", bundle: .module)?.data }
}

#Preview("WorldMapView · Dark") {
    PreviewPanel(scheme: .dark) {
        WorldMapView(
            land: [[CGPoint(x: -10, y: 35), CGPoint(x: 40, y: 35), CGPoint(x: 20, y: 60)]],
            dots: [
                WorldMapDot(
                    id: "DE", longitude: 10, latitude: 51, weight: 0.6, hasBlocked: false,
                    label: "Germany")
            ]
        )
        .frame(width: 520)
    }
}
