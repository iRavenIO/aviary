import AviaryKit
import Foundation

/// One dot of the map: a place and what the run's connections to it add up to.
public struct MapDot: Identifiable, Equatable, Sendable {
    /// What the table filters by: a country code, or a city's id.
    public var id: String { code }
    public let code: String
    /// The place in words: "Frankfurt am Main, Hesse, Germany", or "Germany".
    public let name: String
    public let countryCode: String
    public let isCity: Bool
    public let longitude: Double
    public let latitude: Double
    public let connections: Int
    /// `bytesUp` plus `bytesDown` of the connections.
    public let bytes: Int64
    /// How many of the connections were blocked.
    public let blocked: Int
    /// The hosts seen, the busiest first; at most `NetworkMapModel.maxHosts`.
    public let hosts: [String]
    public let hostCount: Int
    /// Every host name seen, in lower case, to limit the table to the dot's rows when the rows
    /// do not hold the real address.
    public let hostNames: Set<String>
    /// From 0 to 1: how big the dot is among the dots (half from the connections, half from the
    /// bytes). The dot's area, not its width, follows it.
    public let weight: Double

    /// "United States: 12 connections, 3.4 MB, 2 blocked".
    public var summary: String {
        var text = "\(name): \(connections) \(connections == 1 ? "connection" : "connections")"
        text += ", \(SessionText.bytes(bytes))"
        if blocked > 0 { text += ", \(blocked) blocked" }
        return text
    }
}

/// How exact the places are: cities with the city file, countries without it.
public enum MapPrecision: Sendable, Equatable {
    case country
    case city
}

/// The dots and the count of what could not be placed.
public struct NetworkMapSummary: Equatable, Sendable {
    public let dots: [MapDot]
    /// Connections with no place: a private, loopback or unknown address, or no address.
    public let unlocated: Int
    public let total: Int
    public let precision: MapPrecision
    /// The map was built from the events of a selected range, joined to the daemon's destinations
    /// by host name (the destinations have no times).
    public let joinedByHost: Bool

    public init(
        dots: [MapDot], unlocated: Int, total: Int, precision: MapPrecision,
        joinedByHost: Bool = false
    ) {
        self.dots = dots
        self.unlocated = unlocated
        self.total = total
        self.precision = precision
        self.joinedByHost = joinedByHost
    }

    public static let empty = NetworkMapSummary(
        dots: [], unlocated: 0, total: 0, precision: .country)

    /// The same dots, marked as built from a range by host name.
    public var joined: NetworkMapSummary {
        NetworkMapSummary(
            dots: dots, unlocated: unlocated, total: total, precision: precision,
            joinedByHost: true)
    }

    /// Only the dots of `places` (dot codes); the counts under the map stay those of all.
    public func keeping(_ places: Set<String>) -> NetworkMapSummary {
        NetworkMapSummary(
            dots: dots.filter { places.contains($0.code) }, unlocated: unlocated, total: total,
            precision: precision, joinedByHost: joinedByHost)
    }

    /// The one line under the map, or nil when every connection was placed.
    public var unlocatedText: String? {
        guard unlocated > 0 else { return nil }
        return "\(unlocated) \(unlocated == 1 ? "connection has" : "connections have") no place "
            + "(private, loopback or unknown address) and \(unlocated == 1 ? "is" : "are") not drawn."
    }
}

/// What the map needs of a connection, whatever it was read from: events of the run, or the
/// destinations the daemon counts.
public struct MapConnection: Equatable, Sendable {
    public var address: String?
    /// The host name, when known.
    public var name: String?
    public var connections: Int
    public var bytes: Int64
    public var blocked: Int

    public init(
        address: String?, name: String? = nil, connections: Int = 1, bytes: Int64 = 0,
        blocked: Int = 0
    ) {
        self.address = address
        self.name = name
        self.connections = max(0, connections)
        self.bytes = max(0, bytes)
        self.blocked = max(0, blocked)
    }
}

/// Groups the connections of a run by place (the map of the Network tab). Pure: the map data is
/// given.
public enum NetworkMapModel {
    public static let maxHosts = 5

    /// The place of a connection event: its `address` looked up.
    public static func place(of event: Event, in geo: GeoData) -> ResolvedPlace? {
        guard case .object(let map)? = event.attrs, case .string(let address)? = map["address"]
        else { return nil }
        return geo.resolve(address: address)
    }

    /// A connection is a `net` or `blocked` event; `dns` rows are questions, not connections.
    public static func isConnection(_ event: Event) -> Bool {
        event.kind == .net || event.kind == .blocked
    }

    /// The connections of a run's events, one each.
    public static func connections(from events: [Event]) -> [MapConnection] {
        events.filter(isConnection).map { event in
            var address: String?
            if case .object(let map)? = event.attrs, case .string(let text)? = map["address"] {
                address = text
            }
            let up = Int64(EventRows.intAttr(event, TraceKeys.bytesUp) ?? 0)
            let down = Int64(EventRows.intAttr(event, TraceKeys.bytesDown) ?? 0)
            let (pair, overflow) = max(0, up).addingReportingOverflow(max(0, down))
            return MapConnection(
                address: address, name: EventRows.textAttr(event, "host"), connections: 1,
                bytes: overflow ? Int64.max : pair, blocked: EventRows.isBlocked(event) ? 1 : 0)
        }
    }

    /// The connections of the daemon's destinations: the addresses that were really dialled.
    public static func connections(from destinations: [NetworkDestination]) -> [MapConnection] {
        destinations.map {
            MapConnection(
                address: $0.address, name: $0.name, connections: $0.connections,
                bytes: Int64($0.bytes), blocked: $0.blocked)
        }
    }

    /// The connections of the Network page's host rows (amendment C67): a host's requests and
    /// bytes are shared out over its public addresses, the first address taking what does not
    /// divide. A host with no address adds its allowed requests as unplaced; its blocked ones
    /// are the page's own line (they were refused before any connection).
    public static func connections(fromHosts rows: [NetworkHostSummary]) -> [MapConnection] {
        var out: [MapConnection] = []
        for row in rows {
            let requests = max(0, row.requests)
            let blocked = min(max(0, row.blocked), requests)
            let (sum, overflow) = max(0, row.bytesUp).addingReportingOverflow(max(0, row.bytesDown))
            let bytes = overflow ? Int64.max : sum
            guard !row.addresses.isEmpty else {
                if requests - blocked > 0 {
                    out.append(
                        MapConnection(
                            address: nil, name: row.host, connections: requests - blocked))
                }
                continue
            }
            let count = row.addresses.count
            for (index, address) in row.addresses.enumerated() {
                let first = index == 0
                out.append(
                    MapConnection(
                        address: address, name: row.host,
                        connections: requests / count + (first ? requests % count : 0),
                        bytes: bytes / Int64(count) + (first ? bytes % Int64(count) : 0),
                        blocked: blocked / count + (first ? blocked % count : 0)))
            }
        }
        return out
    }

    /// The events of a range, each given the address of the destination with the same host name
    /// (an event with a name no destination has is unplaced).
    public static func connections(
        from events: [Event], joinedTo destinations: [NetworkDestination]
    ) -> [MapConnection] {
        var byName: [String: String] = [:]
        for destination in destinations {
            if let name = destination.name?.lowercased(), byName[name] == nil {
                byName[name] = destination.address
            }
        }
        return connections(from: events).map { connection in
            var joined = connection
            joined.address = connection.name.flatMap {
                byName[EventRows.safe($0, limit: EventRows.hostLimit).lowercased()]
                    ?? byName[$0.lowercased()]
            }
            return joined
        }
    }

    public static func summarize(events: [Event], geo: GeoData) -> NetworkMapSummary {
        summarize(connections: connections(from: events), geo: geo)
    }

    public static func summarize(connections: [MapConnection], geo: GeoData) -> NetworkMapSummary {
        struct Sum {
            var place: ResolvedPlace
            var connections = 0
            var bytes: Int64 = 0
            var blocked = 0
            var hosts: [String: Int] = [:]
        }
        var sums: [String: Sum] = [:]
        var unlocated = 0
        var total = 0
        for connection in connections {
            total += connection.connections
            guard let address = connection.address, let place = geo.resolve(address: address)
            else {
                unlocated += connection.connections
                continue
            }
            var sum = sums[place.id] ?? Sum(place: place)
            sum.connections += connection.connections
            let (added, overflow) = sum.bytes.addingReportingOverflow(connection.bytes)
            sum.bytes = overflow ? Int64.max : added
            sum.blocked += connection.blocked
            if let host = connection.name, !host.isEmpty {
                sum.hosts[EventRows.safe(host, limit: EventRows.hostLimit), default: 0] +=
                    connection.connections
            }
            sums[place.id] = sum
        }
        let maxConnections = Double(max(1, sums.values.map(\.connections).max() ?? 1))
        let maxBytes = Double(sums.values.map(\.bytes).max() ?? 0)
        let dots = sums.map { id, sum -> MapDot in
            let byConnections = Double(sum.connections) / maxConnections
            let byBytes = maxBytes > 0 ? Double(sum.bytes) / maxBytes : byConnections
            let hosts = sum.hosts.sorted { ($0.value, $1.key) > ($1.value, $0.key) }
            return MapDot(
                code: id, name: EventRows.safe(sum.place.title, limit: 200),
                countryCode: sum.place.countryCode, isCity: sum.place.isCity,
                longitude: sum.place.longitude, latitude: sum.place.latitude,
                connections: sum.connections, bytes: sum.bytes, blocked: sum.blocked,
                hosts: hosts.prefix(maxHosts).map(\.key), hostCount: hosts.count,
                hostNames: Set(sum.hosts.keys.map { $0.lowercased() }),
                weight: min(1, max(0, 0.5 * byConnections + 0.5 * byBytes)))
        }
        // Biggest first, so a small dot is drawn over a big one and stays clickable.
        return NetworkMapSummary(
            dots: dots.sorted { ($0.weight, $1.code) > ($1.weight, $0.code) }, unlocated: unlocated,
            total: total, precision: geo.hasCities ? .city : .country)
    }
}

/// What the map section draws from: the run's Network tab, or the Network page over all runs.
@MainActor public protocol NetworkMapSource: AnyObject {
    /// The dots of every connection the source counts; the texts under the map read it.
    var map: NetworkMapSummary { get }
    /// The dots the map draws: those of every row in the list (after all filters but the
    /// place), or only those of the row under the pointer. No dot is ringed for a hover.
    var shownMap: NetworkMapSummary { get }
    /// The place picked on the map: a country code or a city's id; nil for all.
    var placeFilter: String? { get set }
    /// The request rows whose newest start per place sends a ring while the map is live.
    var mapRows: [NetworkRowText] { get }
}
