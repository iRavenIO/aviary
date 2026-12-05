import AviaryKit
import Foundation

/// What the lists over all agents (`aviary activity`, `aviary network`, `aviary review --list`)
/// need from outside: the daemon, the clock and the time zone. Tests inject a fake daemon, a
/// fixed clock and UTC, so no test depends on the wall clock.
struct ListServices: Sendable {
    var launcher: DaemonLauncher
    var now: @Sendable () -> Date
    var timeZone: TimeZone

    static func live(context: CLIContext) -> ListServices {
        ListServices(
            launcher: .live(
                environment: context.environment, homeDirectory: context.homeDirectory,
                currentDirectory: context.currentDirectory),
            now: { Date() }, timeZone: .current)
    }
}

/// The checks, the daemon connection and the printing the lists share.
enum ListSupport {
    /// The longest `--since`: ten years. Longer is refused, so the lower bound never overflows.
    static let maxSinceDays: Int64 = 3650

    /// The `--since` value as microseconds, or a line that says why it is refused. The form is
    /// a whole number followed by `m` (minutes), `h` (hours) or `d` (days), as `1h`, `24h`,
    /// `7d`. The refusal never echoes the value, which may hold anything.
    static func sinceMicros(_ text: String) -> Result<Int64, ListRefusal> {
        let refused = ListRefusal(
            "--since takes a whole number and a unit, m, h or d, for example 1h, 24h or 7d.")
        guard let unit = text.last, text.count >= 2, text.count <= 12 else {
            return .failure(refused)
        }
        let digits = text.dropLast()
        guard digits.allSatisfy({ $0.isASCII && $0.isNumber }), let count = Int64(digits) else {
            return .failure(refused)
        }
        let perUnit: Int64
        switch unit {
        case "m": perUnit = 60
        case "h": perUnit = 3600
        case "d": perUnit = 86_400
        default: return .failure(refused)
        }
        guard count > 0 else { return .failure(ListRefusal("--since must be more than 0.")) }
        let (seconds, overflow) = count.multipliedReportingOverflow(by: perUnit)
        guard !overflow, seconds <= maxSinceDays * 86_400 else {
            return .failure(ListRefusal("--since may be at most \(maxSinceDays)d."))
        }
        return .success(seconds * 1_000_000)
    }

    /// The `--limit` value, from 1 to `max`, or a line that says why it is refused.
    static func limit(_ text: String?, default value: Int, max: Int) -> Result<Int, ListRefusal> {
        guard let text else { return .success(value) }
        guard text.count <= 12, let number = Int(text), (1...max).contains(number) else {
            return .failure(ListRefusal("--limit must be a whole number from 1 to \(max)."))
        }
        return .success(number)
    }

    /// The lower bound of the time range: `now` less `since`, never below 0.
    static func from(now: Date, sinceMicros: Int64?) -> EpochMicroseconds? {
        guard let sinceMicros else { return nil }
        let nowMicros = Int64((now.timeIntervalSince1970 * 1_000_000).rounded(.down))
        return Swift.max(0, nowMicros - sinceMicros)
    }

    /// Prints the refusal and gives the usage status.
    static func refuse(_ refusal: ListRefusal, context: CLIContext) -> Int32 {
        context.printError("aviary: " + refusal.line)
        return ExitStatus.usage
    }

    /// A connection to the daemon, or the status after the failure was printed.
    static func connect(
        _ launcher: DaemonLauncher, context: CLIContext
    ) async -> Result<DaemonConnection, ListFailure> {
        switch await launcher.connect() {
        case .success(let made): return .success(made)
        case .failure(let failure):
            context.printError(
                RunText.prefix + "the Aviary daemon is not available: "
                    + SafeText.clean(failure.reason, keepNewlines: false))
            return .failure(ListFailure(status: RunExit.unavailable))
        }
    }

    /// Prints a failed call and gives its status.
    static func report(_ error: any Error, what: String, context: CLIContext) -> Int32 {
        if let error = error as? AviaryError {
            context.printError(RunText.prefix + SafeText.block(error.description, indent: "  "))
            return RunExit.status(for: error)
        }
        context.printError(RunText.prefix + what)
        return ExitStatus.failure
    }

    /// One table cell: text from the daemon made safe (no escape sequence, control character or
    /// bidirectional override; a line break or tab becomes a space) and cut to `limit`
    /// characters.
    static func cell(_ text: String, limit: Int = 60) -> String {
        let clean = SafeText.clean(text, keepNewlines: false).replacingOccurrences(
            of: "\t", with: " ")
        guard clean.count > limit else { return clean }
        return String(clean.prefix(Swift.max(0, limit - 3))) + "..."
    }

    /// Columns padded to the widest cell; the last column is not padded.
    static func table(_ rows: [[String]]) -> String {
        guard let width = rows.first?.count else { return "" }
        let widths = (0..<width).map { column in rows.map { $0[column].count }.max() ?? 0 }
        return rows.map { row in
            row.enumerated().map { index, text in
                index == width - 1
                    ? text : text.padding(toLength: widths[index], withPad: " ", startingAt: 0)
            }.joined(separator: "  ")
        }.joined(separator: "\n")
    }

    /// "2026-12-05 14:05:09" in `timeZone`.
    static func timeText(_ micros: EpochMicroseconds, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: Date(timeIntervalSince1970: Double(micros) / 1_000_000))
    }

    /// `value` as JSON text for the terminal: sorted keys, and every character a terminal could
    /// act on written as a `\u` escape. The encoder already escapes U+0000 to U+001F; this also
    /// escapes DEL, the C1 controls, the bidirectional marks and the line separators. Outside
    /// strings JSON is plain ASCII, so the escapes only land inside strings and keep the value.
    static func json(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]
        let text = String(decoding: try encoder.encode(value), as: UTF8.self)
        var out = ""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x7F...0x9F, 0x061C, 0x200E, 0x200F, 0x2028, 0x2029, 0x202A...0x202E,
                0x2066...0x2069:
                out += String(format: "\\u%04x", scalar.value)
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}

/// A refused flag value, with the one line that says why.
struct ListRefusal: Error, Equatable {
    let line: String
    init(_ line: String) { self.line = line }
}

/// A failure already printed, with the status to end with.
struct ListFailure: Error {
    let status: Int32
}
