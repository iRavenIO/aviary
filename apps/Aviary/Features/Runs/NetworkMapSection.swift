import AviaryAppCore
import AviaryDesignSystem
import SwiftUI

/// The map data of the app, read once from the design system's bundle. Nil when a resource is
/// missing or is not what it should be; the tab then draws no map.
enum GeoDataLoader {
    /// The city file, when the app bundle has it (`make geo-data`): memory-mapped, not read.
    /// A file that is cut short or is not a city file is not used, and the map falls back to
    /// countries.
    static func cityFile(in bundle: Bundle = .main) -> CityTable? {
        guard let url = bundle.url(forResource: "geocity", withExtension: "bin"),
            let data = try? Data(contentsOf: url, options: .alwaysMapped)
        else { return nil }
        return CityTable(data: data)
    }

    static let shared: GeoData? = {
        guard let ip = GeoResources.ipTable(), let map = GeoResources.mapData(),
            let table = GeoTable(data: ip), let geo = GeoMap(data: map)
        else { return nil }
        return GeoData(table: table, map: geo, cities: cityFile())
    }()

    /// The land outline as points of (longitude, latitude), made once.
    static let land: [[CGPoint]] =
        shared?.map.rings.map { ring in
            ring.map { CGPoint(x: $0.longitude, y: $0.latitude) }
        } ?? []
}

/// The words under the map.
enum NetworkMapText {
    static func places(_ precision: MapPrecision) -> String {
        let by = precision == .city ? "by city (approximate)" : "by country"
        return "Places are \(by), from the address the run connected to. A service behind a CDN "
            + "may be served from somewhere else."
    }
    static let credit = "IP geolocation by DB-IP (db-ip.com), CC BY 4.0."
    static let joined =
        "With a time range selected, the map uses the connections of that time and joins them to "
        + "the places by host name."
    static let empty = "No connection with a public address yet."

    /// "United States: 12 connections, 3.4 MB, 2 blocked. Hosts: a.test, b.test and 3 more".
    static func detail(_ dot: MapDot) -> String {
        var text = dot.summary
        if !dot.hosts.isEmpty {
            text += ". Hosts: " + dot.hosts.joined(separator: ", ")
            if dot.hostCount > dot.hosts.count {
                text += " and \(dot.hostCount - dot.hosts.count) more"
            }
        }
        return text
    }
}

/// The map at the top of the Network tab: one dot per country, a line about the selected one, one
/// line of what to do and the credit. How true the places are and how many connections have none
/// stands under the info button. A click on a dot limits
/// the table to that country; "Show all" clears it. The section is one card, with Preen's map
/// inside; the map moves only while the run is live. While live, a place sends a
/// ring when a request to it newer than any seen before appears in the rows. The model decides
/// which dots are drawn (`shownMap`): those of every listed row, or only the hovered row's.
struct NetworkMapSection: View {
    let model: any NetworkMapSource
    var live = false
    @State private var viewport = MapViewport()
    @State private var aboutShown = false
    @State private var size = CGSize(width: 600, height: WorldMapView.height)
    /// Per place, the start (microseconds) of its newest request at the last look; nil before
    /// the first look.
    @State private var seen: [String: Double]?
    /// Per place, when its current ring started.
    @State private var rings: [String: Date] = [:]

    /// What changes when a request is added to the rows: newest first, so a new request is at
    /// the top or at least changes the count.
    private struct RowsMark: Equatable {
        let count: Int
        let first: Int?
    }

    /// Per place of the map, the start of its newest request in the rows: a row belongs to a
    /// place by its resolved place, or by its host name when the map was built from the
    /// daemon's destinations.
    static func newestRequests(rows: [NetworkRowText], dots: [MapDot]) -> [String: Double] {
        var byHost: [String: String] = [:]
        var codes = Set<String>()
        for dot in dots {
            codes.insert(dot.code)
            for host in dot.hostNames where byHost[host] == nil { byHost[host] = dot.code }
        }
        var out: [String: Double] = [:]
        for row in rows {
            let code =
                row.place.flatMap { codes.contains($0) ? $0 : nil }
                ?? byHost[row.host.lowercased()]
            guard let code else { continue }
            out[code] = max(out[code] ?? -.infinity, Double(row.startMicros))
        }
        return out
    }

    private func lookAtRows() {
        let newest = Self.newestRequests(rows: model.mapRows, dots: model.map.dots)
        rings = WorldMapMotion.ringStarts(seen: seen, newest: newest, rings: rings, now: Date())
        seen = newest
    }

    var body: some View {
        let summary = model.map
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            let clusters = MapClustering.clusters(
                dots: model.shownMap.dots, viewport: viewport, size: size)
            WorldMapView(
                land: GeoDataLoader.land,
                dots: clusters.map { cluster in
                    WorldMapDot(
                        id: cluster.id, longitude: cluster.longitude, latitude: cluster.latitude,
                        weight: cluster.weight, hasBlocked: cluster.blocked > 0,
                        label: cluster.summary,
                        lastRequestAt: live
                            ? cluster.dots.compactMap { rings[$0.code] }.max() : nil)
                },
                selection: model.placeFilter,
                project: { [viewport] lon, lat, size in
                    viewport.project(longitude: lon, latitude: lat, in: size)
                },
                live: live,
                onSelect: { id in
                    // A merged dot zooms in on its places; a single dot limits the table.
                    if let cluster = clusters.first(where: { $0.id == id }), !cluster.isSingle {
                        viewport = MapClustering.fit(cluster, viewport: viewport, size: size)
                    } else {
                        model.placeFilter = model.placeFilter == id ? nil : id
                    }
                },
                onZoom: { viewport = viewport.zoomed(by: $0, in: size) },
                onPan: { viewport = viewport.panned(dx: $0.width, dy: $0.height, in: size) }
            )
            .onGeometryChange(for: CGSize.self) {
                $0.size
            } action: {
                size = $0
            }
            .onAppear { lookAtRows() }
            .onChange(of: RowsMark(count: model.mapRows.count, first: model.mapRows.first?.id)) {
                lookAtRows()
            }
            .overlay(alignment: .bottomTrailing) { zoomButtons }
            if let chosen = summary.dots.first(where: { $0.code == model.placeFilter }) {
                HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                    Text(verbatim: NetworkMapText.detail(chosen))
                        .avStyle("body")
                        .foregroundStyle(Color.av.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    Spacer(minLength: 0)
                    Button("Show all") { model.placeFilter = nil }
                        .buttonStyle(.secondaryPill)
                        .fixedSize()
                }
            }
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                HStack(spacing: Tokens.Spacing.xs) {
                    TabNote(hint(summary))
                    Button {
                        aboutShown.toggle()
                    } label: {
                        Image(systemName: Tokens.Icons.State.info.symbol)
                            .font(.av(symbol: Tokens.SymbolSize.regular))
                            .foregroundStyle(Color.av.textSecondary)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(about(summary))
                    .accessibilityLabel("About this map")
                    .popover(isPresented: $aboutShown) {
                        Text(verbatim: about(summary))
                            .avStyle("body")
                            .foregroundStyle(Color.av.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(width: 320, alignment: .leading)
                            .padding(Tokens.Spacing.l)
                    }
                }
                TabNote(NetworkMapText.credit)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .pageCard()
    }

    /// Over the corner of the map, which is sea there.
    private var zoomButtons: some View {
        HStack(spacing: Tokens.Spacing.xs) {
            IconButton(symbol: "minus", label: "Zoom the map out") {
                viewport = viewport.zoomed(by: 0.5, in: size)
            }
            IconButton(symbol: "plus", label: "Zoom the map in") {
                viewport = viewport.zoomed(by: 2, in: size)
            }
            if !viewport.isWorld {
                Button("World") { viewport = MapViewport() }
                    .buttonStyle(.secondaryPill)
                    .fixedSize()
                    .accessibilityHint("Shows the whole map again")
            }
        }
        // The grounds of buttons are clear in part; the land does not show through them.
        .background(Color.av.bgCard, in: Capsule())
    }

    private func hint(_ summary: NetworkMapSummary) -> String {
        if summary.dots.isEmpty { return NetworkMapText.empty }
        return summary.precision == .city
            ? "Click a dot to see that city's connections."
            : "Click a dot to see that country's connections."
    }

    /// How to move the map, how true it is and where its data comes from.
    private func about(_ summary: NetworkMapSummary) -> String {
        var lines = ["Drag to move. Option and scroll to zoom."]
        if let text = summary.unlocatedText { lines.append(text) }
        if summary.joinedByHost { lines.append(NetworkMapText.joined) }
        lines.append(NetworkMapText.places(summary.precision))
        lines.append(NetworkMapText.credit)
        return lines.joined(separator: " ")
    }
}
