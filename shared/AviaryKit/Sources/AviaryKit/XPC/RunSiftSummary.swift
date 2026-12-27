import Foundation

/// What Sift left out in one run: an optional part of the `getRun`
/// reply. Every number was reported by the agent's side of the run's VM, so it is for display
/// only. A reply without the part (an older daemon, or an agent with no Sift) has none.
public struct RunSiftSummary: Codable, Sendable, Equatable {
    public struct Rule: Codable, Sendable, Equatable {
        public var rule: String
        public var bytesSaved: Int

        public init(rule: String, bytesSaved: Int) {
            self.rule = rule
            self.bytesSaved = bytesSaved
        }
    }

    /// `run.context.sift` of the run's frozen configuration; nil when the agent has no Sift.
    public var level: String?
    public var calls: Int
    public var bytesIn: Int
    public var bytesOut: Int
    public var linesLeftOut: Int
    /// At most `maxRules` rules that left out most bytes, the largest first.
    public var topRules: [Rule]

    public static let maxRules = 3

    public init(
        level: String? = nil, calls: Int = 0, bytesIn: Int = 0, bytesOut: Int = 0,
        linesLeftOut: Int = 0, topRules: [Rule] = []
    ) {
        self.level = level
        self.calls = calls
        self.bytesIn = bytesIn
        self.bytesOut = bytesOut
        self.linesLeftOut = linesLeftOut
        self.topRules = topRules
    }

    public var bytesLeftOut: Int { max(0, bytesIn - bytesOut) }

    /// The lines `aviary context` and the Context tab show, at most two, joined by a newline.
    /// Nil when there is nothing to say: the level is off (or unknown) and no call was
    /// reported.
    public var text: String? {
        let on = level == "cap" || level == "smart"
        guard on || calls > 0 else { return nil }
        let name = level.map { "Output sifting (\($0))" } ?? "Output sifting"
        guard calls > 0 else {
            return name + ": nothing sifted yet (reported from inside the VM)"
        }
        var text =
            name + " left out " + Self.size(bytesLeftOut) + " of " + Self.size(bytesIn) + " in "
            + "\(calls) call\(calls == 1 ? "" : "s"), as reported from inside the VM."
        let rules = topRules.filter { $0.bytesSaved > 0 }.prefix(Self.maxRules)
        if !rules.isEmpty {
            text +=
                "\nSaved most: "
                + rules.map { "\(Self.clean($0.rule)) \(Self.size($0.bytesSaved))" }
                .joined(separator: ", ")
        }
        return text
    }

    /// Decimal units, one digit after the point, the same for every locale.
    static func size(_ bytes: Int) -> String {
        if bytes < 1_000 { return "\(bytes) B" }
        let units = ["KB", "MB", "GB", "TB", "PB"]
        var value = Double(bytes) / 1_000
        var unit = 0
        while value >= 999.95, unit < units.count - 1 {
            value /= 1_000
            unit += 1
        }
        return String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), value)
            + " " + units[unit]
    }

    /// A rule name with no control or format character.
    private static func clean(_ text: String) -> String {
        String(
            String.UnicodeScalarView(
                text.unicodeScalars.filter {
                    $0.properties.generalCategory != .control
                        && $0.properties.generalCategory != .format
                }))
    }
}
