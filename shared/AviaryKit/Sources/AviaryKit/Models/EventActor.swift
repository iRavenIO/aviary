import Foundation

/// Who caused an event: the member `actor` of a record (record contract). It proves only what the voucher said. The verifier never judges by it.
public struct EventActor: Sendable, Equatable, Codable {
    public enum Kind: String, Sendable, Codable, CaseIterable {
        /// A signed-in user asked for it.
        case person
        /// A program asked for it with a key of its own; `id` is the key's public name.
        case key
        /// The program in the run asked for it.
        case program
        /// Aviary did it by a rule of its own: a time limit, a restart, a lost keeper.
        case system
    }

    /// Who says so.
    public enum Voucher: String, Sendable, Codable, CaseIterable {
        case mac, cluster, odin
    }

    public let kind: Kind
    /// Present for `person` and `key` only.
    public let id: String?
    public let vouchedBy: Voucher
    /// The Odin installation; present with `odin` only.
    public let voucherId: String?

    /// The most bytes of an id.
    public static let maxIdBytes = 512

    /// Nil when the parts break the contract. An id is never cut: an act whose author cannot be
    /// written must not happen, so the caller refuses it.
    public init?(kind: Kind, id: String? = nil, vouchedBy: Voucher, voucherId: String? = nil) {
        guard (kind == .person || kind == .key) == (id != nil),
            (vouchedBy == .odin) == (voucherId != nil),
            id.map(Self.isId) ?? true, voucherId.map(Self.isId) ?? true
        else { return nil }
        self.kind = kind
        self.id = id
        self.vouchedBy = vouchedBy
        self.voucherId = voucherId
    }

    private init(mac kind: Kind, id: String? = nil) {
        self.kind = kind
        self.id = id
        self.vouchedBy = .mac
        self.voucherId = nil
    }

    /// The user of this Mac, by number. The name is not written: an export leaves the Mac.
    public static func macPerson(uid: UInt32) -> EventActor {
        EventActor(mac: .person, id: "uid:\(uid)")
    }
    /// The person at this Mac. The daemon runs as that user and takes calls from no other one.
    public static var macUser: EventActor { macPerson(uid: getuid()) }
    public static let macProgram = EventActor(mac: .program)
    public static let macSystem = EventActor(mac: .system)

    /// 1 to 512 bytes, no character below U+0020 and no U+007F.
    static func isId(_ text: String) -> Bool {
        (1...maxIdBytes).contains(text.utf8.count)
            && text.utf8.allSatisfy { $0 >= 0x20 && $0 != 0x7F }
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let made = EventActor(
            kind: try c.decode(Kind.self, forKey: .kind),
            id: try c.decodeIfPresent(String.self, forKey: .id),
            vouchedBy: try c.decode(Voucher.self, forKey: .vouchedBy),
            voucherId: try c.decodeIfPresent(String.self, forKey: .voucherId))
        guard let made else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath, debugDescription: "not an actor"))
        }
        self = made
    }

    private enum CodingKeys: String, CodingKey { case kind, id, vouchedBy, voucherId }

    /// The value of the record's member.
    var json: JSONValue {
        var members: [String: JSONValue] = [
            "kind": .string(kind.rawValue), "vouched_by": .string(vouchedBy.rawValue),
        ]
        if let id { members["id"] = .string(id) }
        if let voucherId { members["voucher_id"] = .string(voucherId) }
        return .object(members)
    }

    // MARK: Reading

    /// What a record says about its actor.
    public enum Reading: Sendable, Equatable {
        case notRecorded
        /// A form, a kind or a voucher this version does not know.
        case unknown
        case known(EventActor)

        /// For a person to read. An id is shown with its control, format and direction
        /// characters as escapes, since they can make one name look like another.
        public var text: String {
            switch self {
            case .notRecorded: "not recorded"
            case .unknown: "not known to this version"
            case .known(let actor): actor.text
            }
        }
    }

    /// Reads the member `actor` of a record. Only a record of the host carries one; in any other
    /// it is passed over.
    public static func reading(of record: [String: JSONValue]) -> Reading {
        guard record["trust"] == .string(Trust.host.rawValue), let value = record["actor"] else {
            return .notRecorded
        }
        guard case .object(let members) = value,
            members.keys.allSatisfy(["kind", "id", "vouched_by", "voucher_id"].contains),
            case .string(let kindText)? = members["kind"], let kind = Kind(rawValue: kindText),
            case .string(let voucherText)? = members["vouched_by"],
            let voucher = Voucher(rawValue: voucherText)
        else { return .unknown }
        var texts: [String: String] = [:]
        for name in ["id", "voucher_id"] {
            guard let member = members[name] else { continue }
            guard case .string(let text) = member else { return .unknown }
            texts[name] = text
        }
        return EventActor(
            kind: kind, id: texts["id"], vouchedBy: voucher, voucherId: texts["voucher_id"]
        ).map(Reading.known) ?? .unknown
    }

    /// The actor of stored canonical bytes, or nil when they name none that this version knows.
    /// A canonical record begins with its actor, since `actor` sorts before every other member,
    /// so a record without one costs one comparison.
    public static func stored(in canonical: Data) -> EventActor? {
        guard canonical.starts(with: Data("{\"actor\":".utf8)),
            case .object(let record)? = try? CanonicalJSON.parseStrict(canonical),
            case .known(let actor) = reading(of: record)
        else { return nil }
        return actor
    }

    var text: String {
        let who =
            switch kind {
            case .person: Self.shown(id ?? "")
            case .key: "the key " + Self.shown(id ?? "")
            case .program: "the program in the run"
            case .system: "Aviary"
            }
        return switch vouchedBy {
        case .mac: who + ", says this Mac"
        case .cluster: who + ", says the cluster"
        case .odin: who + ", says Odin " + Self.shown(voucherId ?? "")
        }
    }

    /// `text` with every character of the Unicode categories Cc, Cf, Zl and Zp as an escape, for
    /// example `\u{202E}`. For display only; a comparison uses the stored bytes.
    public static func shown(_ text: String) -> String {
        text.unicodeScalars.map(ShownText.escaped).joined()
    }
}
