import AviaryKit
import Foundation

// The Ports and Firewall groups of the run's Settings tab (rulings M1 to M4, M6 to M9 of the
// wave 13 plan of M5, protocol 17).

/// How a list row is edited.
public enum RunSettingListKind: Equatable, Sendable {
    /// Host names or patterns such as `*.example.com`, typed: blocked domains, bypass hosts.
    case hosts
    /// Addresses and ranges, typed: blocked addresses.
    case addresses
    /// Countries, chosen from the country table's names, never typed.
    case countries
    /// `macPort:guestPort` pairs from two number fields.
    case ports
    /// MCP server names, typed, with "All servers" and "No MCP server" (amendment C46).
    case mcpServers
}

/// The three states of `run.agent.mcp.allow` (amendment C46, choice S2 of the stage 2 plan).
/// They stay distinct: no value means no change, an empty list means no server.
public enum McpAllowState: Equatable, Sendable {
    /// Not set: the agent loads every server of the project.
    case notSet
    /// An empty list: no MCP server at all.
    case noServer
    /// Only these servers of the project's `.mcp.json`.
    case servers([String])

    public init(_ values: [String]?) {
        switch values {
        case nil: self = .notSet
        case let list? where list.isEmpty: self = .noServer
        case let list?: self = .servers(list)
        }
    }

    /// The run's state from its row. The daemon sends `values: []` for a list key that is not
    /// set, with no `value`; an empty list that is set has the value "".
    public init(run row: RunSettingRow) {
        if row.value == nil, row.values?.isEmpty ?? true {
            self = .notSet
        } else {
            self.init(row.values ?? [])
        }
    }

    /// The state in words, for a value line.
    public var text: String {
        switch self {
        case .notSet: RunSettingsText.mcpAll
        case .noServer: RunSettingsText.mcpNone
        case .servers(let names):
            names.map { RunSettingsText.middleCut($0) }.joined(separator: ", ")
        }
    }
}

/// One country the picker offers: an ISO 3166 two-letter code and its name.
public struct RunSettingCountry: Identifiable, Equatable, Sendable {
    public var id: String { code }
    public let code: String
    public let name: String

    public init(code: String, name: String) {
        self.code = code
        self.name = name
    }

    /// "Name (CODE)", or the code alone when the name is the code.
    public var title: String { name == code ? code : "\(name) (\(code))" }
}

/// The countries the picker offers, from the country table's names.
public enum RunSettingCountries {
    /// The countries of a table of names by code, sorted by name. Codes that are not two
    /// ASCII capital letters are left out.
    public static func list(names: [String: String]) -> [RunSettingCountry] {
        names.compactMap { code, name in
            guard isCode(code) else { return nil }
            let safe = EventRows.safe(name, limit: 80)
            return RunSettingCountry(code: code, name: safe.isEmpty ? code : safe)
        }
        .sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.code < $1.code : order == .orderedAscending
        }
    }

    /// The countries of the app's map data (the names the map already uses).
    public static func list(map: GeoMap) -> [RunSettingCountry] {
        list(names: map.places.mapValues(\.name))
    }

    /// The countries whose name or code holds the query, ignoring case and accents. An empty
    /// query keeps all.
    public static func filter(_ countries: [RunSettingCountry], query: String)
        -> [RunSettingCountry]
    {
        let needle = query.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return countries }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return countries.filter {
            $0.name.range(of: needle, options: options) != nil
                || $0.code.range(of: needle, options: options) != nil
        }
    }

    /// True for two ASCII capital letters.
    public static func isCode(_ text: String) -> Bool {
        text.unicodeScalars.count == 2
            && text.unicodeScalars.allSatisfy { ("A"..."Z").contains($0) }
    }
}

/// One entry of a list row as the tab draws it.
public struct RunSettingEntry: Identifiable, Equatable, Sendable {
    public var id: String { value }
    /// The entry as saved, such as `8080:3000` or `KP`.
    public let value: String
    /// The entry as shown: `8080 → 3000`, `North Korea (KP)`, or the text cut in the middle.
    public let title: String
    /// True when the entry is in the project's list, so Remove can take it out.
    public let removable: Bool
    /// The live state of a forwarded port, or a note such as "From the next start".
    public let note: String?
    /// True when the note tells of a fault (a port in use or one that failed).
    public let isProblem: Bool

    public init(
        value: String, title: String, removable: Bool, note: String? = nil,
        isProblem: Bool = false
    ) {
        self.value = value
        self.title = title
        self.removable = removable
        self.note = note
        self.isProblem = isProblem
    }
}

/// A port entry of `run.ports`: `guestPort` or `macPort:guestPort` (ruling M1).
public struct RunSettingPort: Equatable, Sendable {
    public let macPort: Int
    public let guestPort: Int

    public init(macPort: Int, guestPort: Int) {
        self.macPort = macPort
        self.guestPort = guestPort
    }

    /// The entry read back, or nil when it is not one or two port numbers.
    public init?(entry: String) {
        let parts = entry.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { return nil }
        let numbers = parts.compactMap { part -> Int? in
            guard !part.isEmpty, part.count <= 5, part.allSatisfy({ ("0"..."9").contains($0) })
            else { return nil }
            return Int(part)
        }
        guard numbers.count == parts.count, let mac = numbers.first, let guest = numbers.last
        else { return nil }
        self.init(macPort: mac, guestPort: guest)
    }

    /// The entry as saved: the guest port alone when both are the same.
    public var entry: String { macPort == guestPort ? "\(guestPort)" : "\(macPort):\(guestPort)" }

    /// "8080 → 3000".
    public var title: String { "\(macPort) \u{2192} \(guestPort)" }
}

extension RunSettingsText {
    public static let nextStart = "A change holds from the next start or Resume."
    public static let portsNote =
        "Nothing of a forwarded connection is recorded or inspected. Every process on this Mac "
        + "can reach a forwarded port."
    public static let firewallNote =
        "A domain rule does not stop a request to the address itself; an address rule does. "
        + "The country of an address is that of the edge that answered, from a table that is "
        + "updated monthly."
    public static let bypassNote =
        "A bypass host is not inspected and gets no credential. Port 443 only. Blocked domains "
        + "and the firewall win over the bypass list."
    public static let add = "Add"
    public static let remove = "Remove"
    public static let addCountry = "Add country\u{2026}"
    public static let searchCountries = "Search countries"
    public static let noCountryMatch = "No country matches."
    public static let noCountryTable = "The list of countries is not available."
    public static let macPort = "Mac port"
    public static let guestPort = "Guest port"
    public static let sameAsGuest = "Same as guest"
    public static let hostPrompt = "example.com or *.example.com"
    public static let addressPrompt = "203.0.113.7 or 203.0.113.0/24"
    public static let emptyList = "The list is empty."
    public static let noCountries = "No country is blocked."
    public static let fromNextStart = "From the next start"
    public static let noStateYet = "No state yet"

    /// The live state of a forwarded port, in words.
    public static func portState(_ state: PortForwardState) -> String {
        let reason = EventRows.safe(state.reason, limit: PortForwardState.maxReasonBytes)
        switch state.state {
        case .listening: return "Listening"
        case .inUse: return reason.isEmpty ? "In use" : "In use: \(reason)"
        case .failed: return reason.isEmpty ? "Failed" : "Failed: \(reason)"
        case .closed: return "Closed"
        }
    }

    public static func duplicateEntry(_ text: String) -> String {
        "This entry is already in the list: \(middleCut(text))."
    }

    public static func tooMany(_ limit: Int) -> String {
        "At most \(limit) entries can be saved in this list for a project."
    }

    public static func notAHost(_ text: String) -> String {
        "This is not a host name such as example.com or *.example.com: \(middleCut(text))."
    }

    public static func notAnAddress(_ text: String) -> String {
        "This is not an address or a range such as 203.0.113.0/24: \(middleCut(text))."
    }

    public static let notAPort = "A port is a whole number from 1 to 65535."
    public static let lowMacPort =
        "A Mac port below \(PortForwardState.lowestMacPort) cannot be forwarded. Give a Mac port "
        + "from \(PortForwardState.lowestMacPort) to 65535."

    public static func duplicateMacPort(_ port: Int) -> String {
        "Mac port \(port) is already in the list."
    }

    public static func notACountry(_ code: String) -> String {
        "This is not a country of the list: \(middleCut(code))."
    }

    // Amendment C46: the MCP allowlist.
    public static let mcpAll = "All servers of the project"
    public static let mcpNone = "No MCP server"
    public static let mcpAllowAll = "Allow all servers"
    public static let mcpAllowNone = "Allow no server"
    public static let mcpPrompt = "Server name, such as github"
    public static let mcpNote =
        "The servers come from the project's .mcp.json on this Mac. Not set: the agent loads all "
        + "of them. An empty list: no server."
    public static let tooManyMcp =
        "At most \(ProjectSettingLimits.maxMcpServers) MCP servers can be allowed for a project."

    public static func notAnMcpName(_ text: String) -> String {
        "This is not an MCP server name. A name has 1 to \(ProjectSettingLimits.maxMcpNameBytes) "
            + "letters, digits, - or _: \(middleCut(text))."
    }
}

/// The reason of a network record, in words (ruling M5 and M7). A reason the app does not know
/// is shown as it came, as plain text.
public enum NetworkReasonText {
    public static let address = "firewall-address"
    public static let country = "firewall-country"
    public static let bypass = "bypass"

    /// The words for `raw`, with the name of a blocked country when `name` knows its code.
    public static func words(_ raw: String, name: (String) -> String? = { _ in nil }) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed == address { return "Blocked by address rule" }
        if trimmed == bypass { return "Bypassed, not inspected" }
        if trimmed == country { return "Blocked by country rule" }
        if trimmed.hasPrefix(country + ":") {
            let code = trimmed.dropFirst(country.count + 1).trimmingCharacters(in: .whitespaces)
            guard RunSettingCountries.isCode(code) else { return "Blocked by country rule" }
            if let known = name(code).map({ EventRows.safe($0, limit: 80) }), !known.isEmpty {
                return "Blocked by country rule: \(known) (\(code))"
            }
            return "Blocked by country rule: \(code)"
        }
        return raw
    }
}
