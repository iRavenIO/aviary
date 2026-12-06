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

/// The map at the top of the Network tab: one dot per country, a line about the selected one, the
/// count of connections that could not be placed, and the two captions. A click on a dot limits
/// the table to that country; "Show all" clears it. The section is one card, with Preen's map
/// (ruling G11) inside; the map moves only while the run is live. While live, a place sends a
/// ring when a request to it newer than any seen before appears in the rows.
struct NetworkMapSection: View {
    let model: any NetworkMapSource
    var live = false
    /// The table row under the pointer (C64, point 13): its place is ringed, and the map does
    /// not move. Nil when no row is hovered.
    var hoveredRow: Int?
    /// The places of a hovered host or request (C67, point 11): the first drawn dot that holds
    /// one of them is ringed. Empty when nothing is hovered.
    var hoveredPlaces: Set<String> = []
    @State private var viewport = MapViewport()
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

    /// The place of row `id`, by the same rule as `newestRequests`; nil when the row is not
    /// listed or has no place on the map.
    static func place(ofRow id: Int, rows: [NetworkRowText], dots: [MapDot]) -> String? {
        guard let row = rows.first(where: { $0.id == id }) else { return nil }
        if let place = row.place, dots.contains(where: { $0.code == place }) { return place }
        let host = row.host.lowercased()
        return dots.first { $0.hostNames.contains(host) }?.code
    }

    private func lookAtRows() {
        let newest = Self.newestRequests(rows: model.mapRows, dots: model.map.dots)
        rings = WorldMapMotion.ringStarts(seen: seen, newest: newest, rings: rings, now: Date())
        seen = newest
    }

    /// The id of the drawn dot that holds the hovered row's place: the place itself, or the
    /// merged dot it sits in.
    private func hoveredPlace(_ clusters: [MapCluster]) -> String? {
        if let hoveredRow,
            let code = Self.place(ofRow: hoveredRow, rows: model.mapRows, dots: model.map.dots)
        {
            return clusters.first { $0.dots.contains { $0.code == code } }?.id
        }
        guard !hoveredPlaces.isEmpty else { return nil }
        return clusters.first { $0.dots.contains { hoveredPlaces.contains($0.code) } }?.id
    }

    var body: some View {
        let summary = model.map
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            let clusters = MapClustering.clusters(
                dots: summary.dots, viewport: viewport, size: size)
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
                // A hovered row rings its place in place of the chosen one, and only while
                // the pointer stays on the row.
                selection: hoveredPlace(clusters) ?? model.placeFilter,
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
            HStack(spacing: Tokens.Spacing.s) {
                Button {
                    viewport = viewport.zoomed(by: 2, in: size)
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.chip)
                .accessibilityLabel("Zoom the map in")
                Button {
                    viewport = viewport.zoomed(by: 0.5, in: size)
                } label: {
                    Image(systemName: "minus")
                }
                .buttonStyle(.chip)
                .accessibilityLabel("Zoom the map out")
                Button("World") { viewport = MapViewport() }
                    .buttonStyle(.chip)
                    .disabled(viewport.isWorld)
                Text("Zoom changes only the view. Drag to move; Option and scroll to zoom.")
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textTertiary)
                Spacer(minLength: 0)
            }
            if let chosen = summary.dots.first(where: { $0.code == model.placeFilter }) {
                HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                    Text(verbatim: NetworkMapText.detail(chosen))
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                        .textSelection(.enabled)
                    Button("Show all") { model.placeFilter = nil }
                        .buttonStyle(.secondaryPill)
                }
            } else if summary.dots.isEmpty {
                Text(NetworkMapText.empty)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textTertiary)
            } else {
                Text(
                    summary.precision == .city
                        ? "Click a dot to see that city's connections."
                        : "Click a dot to see that country's connections."
                )
                .avStyle("caption")
                .foregroundStyle(Color.av.textTertiary)
            }
            if let text = summary.unlocatedText {
                Text(verbatim: text)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if summary.joinedByHost {
                Text(
                    "With a time range selected, the map uses the connections of that time and "
                        + "joins them to the places by host name."
                )
                .avStyle("caption")
                .foregroundStyle(Color.av.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            }
            Text(NetworkMapText.places(summary.precision))
                .avStyle("caption")
                .foregroundStyle(Color.av.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            Text(NetworkMapText.credit)
                .avStyle("caption")
                .foregroundStyle(Color.av.textTertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .pageCard()
    }
}
