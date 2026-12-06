import AviaryKit
import Foundation
import GRDB

// The address of a network event, filled at query time (amendment C67). An HTTP exchange event
// carries `connectionId` but no `address`; the address of its connection is in the
// `connections` table. A page reads the addresses it needs in one extra query, keyed by the
// event's own run and the connection id, so a connection of another run never fills it. The
// stored events do not change.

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
            guard let id = Self.missingAddressConnection(event) else { continue }
            let key = ConnectionKey(run: event.runId.rawValue, id: id)
            if keys.insert(key).inserted { wanted.append(key) }
        }
        if wanted.isEmpty { return events }

        // The pairs go in as one bound JSON text, so the statement text never depends on the
        // data and the count of bound values stays one however long the page is.
        let pairs = String(decoding: try JSONEncoder().encode(wanted), as: UTF8.self)
        let rows = try Row.fetchAll(
            self,
            sql: """
                SELECT c.runId AS runId, c.id AS id, c.address AS address
                FROM json_each(?) AS p
                JOIN connections c
                    ON c.runId = json_extract(p.value, '$.run')
                    AND c.id = json_extract(p.value, '$.id')
                WHERE c.address IS NOT NULL AND c.address != ''
                """,
            arguments: [pairs])
        var found: [ConnectionKey: String] = [:]
        for row in rows {
            let run: String = row["runId"]
            let id: Int64 = row["id"]
            let address: String = row["address"]
            found[ConnectionKey(run: run, id: id)] = address
        }
        if found.isEmpty { return events }
        return events.map { event in
            guard let id = Self.missingAddressConnection(event),
                let address = found[ConnectionKey(run: event.runId.rawValue, id: id)],
                case .object(var attrs)? = event.attrs
            else { return event }
            attrs[Self.addressKey] = .string(address)
            var filled = event
            filled.attrs = .object(attrs)
            return filled
        }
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
    }
}
