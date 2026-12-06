import AviaryKit
import Foundation
import GRDB

// The address of a network event, filled at query time (amendment C67). An HTTP exchange event
// carries `connectionId` but no `address`; the address of its connection is in the
// `connections` table. A page reads the addresses it needs in one extra query, keyed by the
// event's own run and the connection id, so a connection of another run never fills it. The
// stored events do not change.
//
// The connection an exchange names is av-proxy's: its address is the one the guest dialled, the
// gateway's DNS pool (198.18.0.0/15), not the server. The server's address is on av-injector's
// connection of the same run with the same name (the one `networkDestinations` reads for the
// run's map). So when the event's own connection has no public address, the public address of
// the newest connection of the same run and host name fills it.

extension GRDB.Database {
    /// The attrs key of the connection id and of the address in a network event.
    static let connectionIdKey = "connectionId"
    static let addressKey = "address"

    /// `events` with `address` added from `connections` where an event has a `connectionId` and
    /// no address. One query for the whole list, none when no event needs an address. An event
    /// whose connection has no row or no address stays as it was (a request blocked before a
    /// dial has no place).
    func fillingAddresses(_ events: [Event]) throws -> [Event] {
        var wanted: [ConnectionKey] = []
        var keys = Set<ConnectionKey>()
        for event in events {
            guard let key = Self.missingAddressKey(event) else { continue }
            if keys.insert(key).inserted { wanted.append(key) }
        }
        if wanted.isEmpty { return events }

        // The keys go in as one bound JSON text, so the statement text never depends on the
        // data and the count of bound values stays one however long the page is. Each key gets
        // its own connection's address (`own` = 1) and the addresses of the run's connections
        // with the event's host name, each with its newest start.
        let pairs = String(decoding: try JSONEncoder().encode(wanted), as: UTF8.self)
        let rows = try Row.fetchAll(
            self,
            sql: """
                SELECT json_extract(p.value, '$.run') AS runId,
                    json_extract(p.value, '$.id') AS id,
                    json_extract(p.value, '$.host') AS host,
                    c.address AS address,
                    MAX(c.id = json_extract(p.value, '$.id')) AS own,
                    MAX(c.startTs) AS lastStart
                FROM json_each(?) AS p
                JOIN connections c
                    ON c.runId = json_extract(p.value, '$.run')
                    AND (c.id = json_extract(p.value, '$.id')
                        OR (c.name = json_extract(p.value, '$.host') AND c.protocol != 'dns'))
                WHERE c.address IS NOT NULL AND c.address != ''
                GROUP BY p.key, c.address
                ORDER BY own DESC, lastStart DESC
                LIMIT ?
                """,
            arguments: [pairs, wanted.count * Self.maxAddressesPerKey])
        var own: [ConnectionKey: String] = [:]
        var byName: [ConnectionKey: (start: Int64, address: String)] = [:]
        for row in rows {
            let address: String = row["address"]
            let key = ConnectionKey(run: row["runId"], id: row["id"], host: row["host"])
            if (row["own"] as Int64?) == 1 { own[key] = address }
            guard PublicAddress.isPublic(address) else { continue }
            let start: Int64 = row["lastStart"] ?? 0
            // The newest connection wins; the smaller address breaks a tie.
            if let found = byName[key],
                found.start > start || (found.start == start && found.address <= address)
            {
                continue
            }
            byName[key] = (start, address)
        }
        var found: [ConnectionKey: String] = [:]
        for key in wanted {
            if let address = own[key], PublicAddress.isPublic(address) {
                found[key] = address
            } else if let named = byName[key] {
                found[key] = named.address
            } else if let address = own[key] {
                found[key] = address
            }
        }
        if found.isEmpty { return events }
        return events.map { event in
            guard let key = Self.missingAddressKey(event), let address = found[key],
                case .object(var attrs)? = event.attrs
            else { return event }
            attrs[Self.addressKey] = .string(address)
            var filled = event
            filled.attrs = .object(attrs)
            return filled
        }
    }

    /// The most address rows read per key: its own connection and the distinct addresses of the
    /// run's connections with its host name.
    static let maxAddressesPerKey = 64

    /// The run, connection id and host name of an event that has a connection id and no
    /// address, else nil.
    private static func missingAddressKey(_ event: Event) -> ConnectionKey? {
        guard let id = missingAddressConnection(event) else { return nil }
        var host = ""
        if case .object(let attrs)? = event.attrs, case .string(let text)? = attrs["host"] {
            host = text
        }
        return ConnectionKey(run: event.runId.rawValue, id: id, host: host)
    }

    /// The connection id of an event that has one and has no address, else nil.
    private static func missingAddressConnection(_ event: Event) -> Int64? {
        guard case .object(let attrs)? = event.attrs,
            case .int(let id)? = attrs[connectionIdKey], id >= 0
        else { return nil }
        if case .string(let address)? = attrs[addressKey], !address.isEmpty { return nil }
        return id
    }

    private struct ConnectionKey: Hashable, Encodable {
        let run: String
        let id: Int64
        let host: String
    }
}
