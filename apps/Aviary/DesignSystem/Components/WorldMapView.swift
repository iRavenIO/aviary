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
    /// When the newest request to the place was seen: a live map sends a ring from then. Nil
    /// for none; the point then only breathes.
    public let lastRequestAt: Date?

    public init(
        id: String, longitude: Double, latitude: Double, weight: Double, hasBlocked: Bool,
        label: String, lastRequestAt: Date? = nil
    ) {
        self.id = id
        self.longitude = longitude
        self.latitude = latitude
        self.weight = weight
        self.hasBlocked = hasBlocked
        self.label = label
        self.lastRequestAt = lastRequestAt
    }
}

/// The projection of the map: equirectangular, from 60 degrees south (no Antarctica) to 85 north.
public enum WorldMapGeometry {
    public static let minLatitude = -60.0
    public static let maxLatitude = 85.0
    /// 4 pt for the smallest place, so its shape can be told, and 10 pt for the largest.
    public static let minRadius = 4.0
    public static let maxRadius = 10.0
    /// The least reach of a click around a place, for a target of 24 pt.
    static let leastReach = 12.0

    /// The place the arrow keys go to from `current`: the places in reading order, from west to
    /// east, round at the ends. Nil without places.
    static func next(after current: String?, forward: Bool, dots: [WorldMapDot]) -> String? {
        let order = dots.sorted { ($0.longitude, $0.id) < ($1.longitude, $1.id) }.map(\.id)
        guard !order.isEmpty else { return nil }
        guard let current, let at = order.firstIndex(of: current) else {
            return forward ? order.first : order.last
        }
        return order[(at + (forward ? 1 : order.count - 1)) % order.count]
    }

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

    /// The dot a click at `location` hits: the nearest one whose circle (at least `leastReach`
    /// in radius) holds it. Nil when none does.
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
            let reach = max(leastReach, radius(weight: dot.weight))
            if distance <= reach, best.map({ distance < $0.1 }) ?? true { best = (dot, distance) }
        }
        return best?.0
    }
}

/// The motion of the map, as pure functions of a dot's id and the time: each
/// point breathes like a lamp on two slow sines of its own, and sends a soft ring when a new
/// request to its place is seen, at most one every 4 seconds.
public enum WorldMapMotion {
    /// The map redraws at most this often while it moves.
    public static let frameInterval: TimeInterval = 1.0 / 30
    /// A point is a solid core inside a flat, lighter circle: the core's radius over the
    /// point's, and the opacity of the circle.
    public static let core = 0.5
    public static let haloOpacity = 0.35
    /// A place sends at most one ring in this many seconds.
    public static let ringEvery: TimeInterval = 4
    /// A ring lives 1.4 to 2.2 seconds and grows to three times the point's radius.
    public static let ringDurations: ClosedRange<Double> = 1.4...2.2
    public static let ringGrowth = 3.0
    public static let ringStartOpacity = 0.5

    /// The FNV-1a hash (64 bits) of `key`'s UTF-8: stable from run to run, unlike `hashValue`.
    public static func stableHash(_ key: String) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in key.utf8 {
            h ^= UInt64(b)
            h = h &* 0x0000_0100_0000_01b3
        }
        return h
    }

    private static func part(_ hash: UInt64, _ shift: UInt64) -> Double {
        Double((hash >> shift) & 0xFFFF) / 65535
    }

    /// How far a point has breathed in at `at`, 0 to 1: two slow sines whose periods (2.3 to
    /// 3.7 and 5.1 to 7.9 seconds) and starts come from the key's hash, so no two points move
    /// in step.
    public static func breath(key: String, at: Date) -> Double {
        let h = stableHash(key)
        let p1 = 2.3 + 1.4 * part(h, 0)
        let p2 = 5.1 + 2.8 * part(h, 16)
        let s1 = 2 * Double.pi * part(h, 32)
        let s2 = 2 * Double.pi * part(h, 48)
        let t = at.timeIntervalSinceReferenceDate
        let wave = 0.6 * sin(2 * .pi * t / p1 + s1) + 0.4 * sin(2 * .pi * t / p2 + s2)
        return min(1, max(0, (wave + 1) / 2))
    }

    /// The radius a point is drawn at: `r · (0.45 + 0.55 · breath)`.
    public static func drawnRadius(_ radius: Double, breath: Double) -> Double {
        radius * (0.45 + 0.55 * min(1, max(0, breath)))
    }

    /// How long the ring of a place lives: 1.4 to 2.2 seconds, from the key's hash.
    public static func ringLife(key: String) -> TimeInterval {
        ringDurations.lowerBound
            + (ringDurations.upperBound - ringDurations.lowerBound) * part(stableHash(key), 24)
    }

    /// The ring of a place at `at`, for a ring that started at `since` (when the newest request
    /// to the place was seen): its radius grows from `radius` to three times it and its opacity
    /// falls from `ringStartOpacity` to 0 over the ring's life. Nil with no start, before the
    /// start, from the end of the life on, or for a point of no size.
    public static func ring(since: Date?, radius: Double, at: Date, key: String) -> (
        radius: Double, opacity: Double
    )? {
        guard let since, radius > 0 else { return nil }
        let life = ringLife(key: key)
        let age = at.timeIntervalSince(since)
        guard age >= 0, age < life else { return nil }
        let progress = age / life
        return (
            radius + (radius * ringGrowth - radius) * progress, ringStartOpacity * (1 - progress)
        )
    }

    /// The ring starts after a look at the places' newest requests. `newest` holds, per place,
    /// the time of its newest request; `seen` the same from the last look, nil on the first look
    /// (requests from before the map was shown send no ring). A place whose newest request is
    /// newer than at the last look starts a ring at `now`, unless its last ring started less
    /// than `ringEvery` seconds ago. Starts older than `ringEvery` seconds are let go.
    public static func ringStarts(
        seen: [String: Double]?, newest: [String: Double], rings: [String: Date], now: Date
    ) -> [String: Date] {
        var out = rings.filter { now.timeIntervalSince($0.value) < ringEvery }
        guard let seen else { return out }
        for (key, time) in newest where time > (seen[key] ?? -.infinity) {
            if let last = out[key], now.timeIntervalSince(last) < ringEvery { continue }
            out[key] = now
        }
        return out
    }
}

/// The world map, drawn from Aviary's outline: the land in the colour of a line with
/// borders in that of the card, and at each place a point in `data1`. While the map is live
/// the points breathe and a place sends a soft ring from its dot's `lastRequestAt`; with Reduce
/// Motion, in a still picture or when not live it stands still. A place with a blocked connection
/// takes `degraded` and is a square on its corner, so the colour is not alone. A click on a point
/// calls `onSelect` with its id; the selected point has a ring. Pointing at a point shows its
/// line. With the keyboard the left and right arrows go from place to place and Return chooses.
/// VoiceOver reads the places as a list of buttons.
public struct WorldMapView: View {
    /// With its card and the words under it the map takes about a third of a page 800 pt high.
    public static let height = 160.0
    static let popoverWidth = 240.0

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
    /// True while the run is live: the points breathe and ring.
    let live: Bool
    @State private var lastDrag = CGSize.zero
    @State private var hovering = false
    @State private var monitor: Any?
    @State private var onScreen = false
    @State private var pointing: WorldMapDot?
    @State private var pointAt = CGPoint.zero
    /// The place the arrow keys stand on.
    @State private var keyPlace: String?
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.avStaticLayout) private var staticLayout

    /// - Parameter land: rings of (longitude, latitude) points; filled with the even-odd rule.
    public init(
        land: [[CGPoint]], dots: [WorldMapDot], selection: String? = nil,
        project: ((Double, Double, CGSize) -> CGPoint)? = nil, live: Bool = false,
        onSelect: @escaping (String) -> Void = { _ in },
        onZoom: @escaping (Double) -> Void = { _ in }, onPan: @escaping (CGSize) -> Void = { _ in }
    ) {
        self.land = land
        self.dots = dots
        self.selection = selection
        self.project = project ?? { WorldMapGeometry.point(longitude: $0, latitude: $1, in: $2) }
        self.live = live
        self.onSelect = onSelect
        self.onZoom = onZoom
        self.onPan = onPan
    }

    /// Still with Reduce Motion, in a still picture, off screen, or when not live.
    private var still: Bool { reduceMotion || staticLayout || !live || dots.isEmpty }

    public var body: some View {
        // Read here: the drawing below runs outside of the body, where a focus state has no value.
        let marked = focused ? keyPlace : nil
        return GeometryReader { proxy in
            let size = proxy.size
            TimelineView(
                .animation(
                    minimumInterval: WorldMapMotion.frameInterval, paused: still || !onScreen)
            ) { timeline in
                Canvas { context, size in
                    draw(in: context, size: size, now: timeline.date, keyPlace: marked)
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
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    let hit = WorldMapGeometry.hit(
                        location, dots: dots, in: size, project: { project($0, $1, size) })
                    pointing = hit
                    if let hit { pointAt = project(hit.longitude, hit.latitude, size) }
                case .ended:
                    pointing = nil
                }
            }
            .overlay(alignment: .topLeading) {
                let keyDot = dots.first { $0.id == marked }
                if let dot = pointing ?? keyDot {
                    let at =
                        pointing == nil ? project(dot.longitude, dot.latitude, size) : pointAt
                    popover(dot)
                        .offset(
                            x: min(max(0, at.x + 12), max(0, size.width - Self.popoverWidth)),
                            y: min(max(0, at.y + 12), max(0, size.height - 60))
                        )
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .onAppear {
                onScreen = true
                // A scroll with Option held over the map zooms it; a plain scroll is left alone.
                monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
                    guard hovering, event.modifierFlags.contains(.option) else { return event }
                    onZoom(exp(event.scrollingDeltaY * 0.01))
                    return nil
                }
            }
            .onDisappear {
                onScreen = false
                if let monitor { NSEvent.removeMonitor(monitor) }
                monitor = nil
            }
            .accessibilityRepresentation {
                VStack {
                    ForEach(dots) { dot in
                        Button(dot.label) { onSelect(dot.id) }
                            .accessibilityAddTraits(dot.id == selection ? .isSelected : [])
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Places on the map")
            }
        }
        .frame(height: Self.height)
        .clipShape(RoundedRectangle(cornerRadius: Tokens.Radius.row, style: .continuous))
        .logFocusRing(focused, radius: Tokens.Radius.row)
        .focusable(!dots.isEmpty)
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .rightArrow], phases: [.down, .repeat]) { press in
            keyPlace = WorldMapGeometry.next(
                after: keyPlace ?? selection, forward: press.key == .rightArrow, dots: dots)
            return keyPlace == nil ? .ignored : .handled
        }
        .onKeyPress(keys: [.return, .space]) { _ in
            guard let keyPlace, dots.contains(where: { $0.id == keyPlace }) else { return .ignored }
            onSelect(keyPlace)
            return .handled
        }
    }

    private func draw(
        in context: GraphicsContext, size: CGSize, now: Date, keyPlace: String?
    ) {
        var path = Path()
        for ring in land where ring.count >= 3 {
            for (index, p) in ring.enumerated() {
                let place = project(p.x, p.y, size)
                if index == 0 { path.move(to: place) } else { path.addLine(to: place) }
            }
            path.closeSubpath()
        }
        context.fill(path, with: .color(Color.av.separator), style: FillStyle(eoFill: true))
        context.stroke(path, with: .color(Color.av.bgCard), lineWidth: Self.borderWidth)
        let moving = !still
        for dot in dots {
            let center = project(dot.longitude, dot.latitude, size)
            let r = WorldMapGeometry.radius(weight: dot.weight)
            let tint = dot.hasBlocked ? Color.av.degraded : Color.av.data(.first)
            let breath = moving ? WorldMapMotion.breath(key: dot.id, at: now) : 1
            spot(
                context, at: center, radius: r, breath: breath, tint: tint,
                blocked: dot.hasBlocked)
            if moving,
                let ring = WorldMapMotion.ring(
                    since: dot.lastRequestAt, radius: r, at: now, key: dot.id)
            {
                let rr = ring.radius
                let circle = Path(
                    ellipseIn: CGRect(
                        x: center.x - rr, y: center.y - rr, width: 2 * rr, height: 2 * rr))
                context.stroke(circle, with: .color(tint.opacity(ring.opacity)), lineWidth: 1.5)
            }
            let ringed = [
                (dot.id == selection, Color.av.textPrimary),
                (dot.id == keyPlace, Color.av.focusRing),
            ]
            for (index, (shown, color)) in ringed.enumerated() where shown {
                let out = -3.0 - 3.0 * Double(index)
                let ring = CGRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r)
                    .insetBy(dx: out, dy: out)
                context.stroke(
                    Path(ellipseIn: ring), with: .color(color), lineWidth: Self.ringWidth)
            }
        }
    }

    static let borderWidth = 0.5
    static let ringWidth = 2.0

    /// One point: the flat shape with a line around it, then the solid core. The line keeps the
    /// point visible on the land in both appearances. The core never shrinks under its share of
    /// the full radius while the point breathes. A blocked place is a square on its corner.
    private func spot(
        _ context: GraphicsContext, at c: CGPoint, radius: Double, breath: Double, tint: Color,
        blocked: Bool
    ) {
        guard radius > 0 else { return }
        func shape(_ r: Double) -> Path {
            guard blocked else {
                return Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
            }
            // A little longer than the radius, so the square covers about the circle's area.
            let half = r * 1.25
            var path = Path()
            path.addLines([
                CGPoint(x: c.x, y: c.y - half), CGPoint(x: c.x + half, y: c.y),
                CGPoint(x: c.x, y: c.y + half), CGPoint(x: c.x - half, y: c.y),
            ])
            path.closeSubpath()
            return path
        }
        let drawn = WorldMapMotion.drawnRadius(radius, breath: breath)
        context.fill(
            shape(drawn), with: .color(tint.opacity(WorldMapMotion.haloOpacity)))
        context.stroke(shape(drawn), with: .color(tint), lineWidth: 1)
        context.fill(shape(min(drawn, radius * WorldMapMotion.core)), with: .color(tint))
    }

    /// The small quiet box of the point pointed at: its line, as VoiceOver says it.
    private func popover(_ dot: WorldMapDot) -> some View {
        Text(verbatim: dot.label)
            .font(Font.av(Tokens.textStyle("caption")))
            .foregroundStyle(Color.av.textPrimary)
            .lineLimit(3)
            .padding(.horizontal, Tokens.Spacing.s)
            .padding(.vertical, Tokens.Spacing.xs)
            .frame(maxWidth: Self.popoverWidth, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .background(
                RoundedRectangle(cornerRadius: Tokens.Radius.row, style: .continuous).fill(
                    Color.av.bgPopover)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Tokens.Radius.row, style: .continuous)
                    .strokeBorder(Color.av.separator, lineWidth: 1))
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
            ],
            live: true
        )
        .frame(width: 520)
    }
}
