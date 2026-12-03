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
/// the table to that country; "Show all" clears it.
struct NetworkMapSection: View {
    let model: RunNetworkModel

    var body: some View {
        let summary = model.map
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            WorldMapView(
                land: GeoDataLoader.land,
                dots: summary.dots.map { dot in
                    WorldMapDot(
                        id: dot.code, longitude: dot.longitude, latitude: dot.latitude,
                        weight: dot.weight, hasBlocked: dot.blocked > 0, label: dot.summary)
                },
                selection: model.placeFilter,
                onSelect: { code in
                    model.placeFilter = model.placeFilter == code ? nil : code
                })
            if let chosen = summary.dots.first(where: { $0.code == model.placeFilter }) {
                HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                    Text(verbatim: NetworkMapText.detail(chosen))
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                        .textSelection(.enabled)
                    Button("Show all") { model.placeFilter = nil }
                        .controlSize(.small)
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
            Text(NetworkMapText.places(summary.precision))
                .avStyle("caption")
                .foregroundStyle(Color.av.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            Text(NetworkMapText.credit)
                .avStyle("caption")
                .foregroundStyle(Color.av.textTertiary)
        }
    }
}
