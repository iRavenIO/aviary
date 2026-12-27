import Darwin
import Foundation

/// The one place that decides whether output is styled (colour, motion, cursor movement) or
/// plain (bare text, one line per change). Every input is injected, so a test needs no real
/// terminal.
struct TerminalStyle: Equatable, Sendable {
    /// Whether ANSI sequences may be written.
    let styled: Bool
    /// The width of the terminal in columns, or nil when the output is not a terminal (a pipe
    /// or a file has no width, so nothing is cut to fit).
    let width: Int?

    init(styled: Bool, width: Int?) {
        self.styled = styled
        self.width = width.map { Swift.max($0, 1) }
    }

    /// Plain output with no width: what a pipe gets.
    static let plain = TerminalStyle(styled: false, width: nil)

    /// Plain when the output is not a terminal, when `NO_COLOR` is set to anything non-empty,
    /// when `TERM` is unset, empty or `dumb`, when `plainFlag` is set, or when `AVIARY_PLAIN` is
    /// set to anything but empty or `0`. The width is kept only for a terminal.
    static func decide(
        environment: [String: String], isTerminal: Bool, width: Int?, plainFlag: Bool = false
    ) -> TerminalStyle {
        let terminalWidth = isTerminal ? width : nil
        return TerminalStyle(
            styled: isTerminal && !plainFlag && !plainRequested(environment),
            width: terminalWidth)
    }

    /// Whether the environment alone asks for plain output.
    static func plainRequested(_ environment: [String: String]) -> Bool {
        if let value = environment["NO_COLOR"], !value.isEmpty { return true }
        if let value = environment["AVIARY_PLAIN"], !value.isEmpty, value != "0" { return true }
        let term = environment["TERM"] ?? ""
        return term.isEmpty || term == "dumb"
    }

    /// The style for a real descriptor (standard error by default): whether it is a terminal,
    /// and its width from the terminal, else from `COLUMNS`, else 80.
    static func live(
        environment: [String: String], descriptor: Int32 = STDERR_FILENO, plainFlag: Bool = false
    ) -> TerminalStyle {
        let isTerminal = isatty(descriptor) == 1
        var size = winsize()
        var width: Int?
        if isTerminal, ioctl(descriptor, TIOCGWINSZ, &size) == 0, size.ws_col > 0 {
            width = Int(size.ws_col)
        } else if let columns = environment["COLUMNS"].flatMap({ Int($0) }), columns > 0 {
            width = columns
        } else {
            width = 80
        }
        return decide(
            environment: environment, isTerminal: isTerminal, width: width, plainFlag: plainFlag)
    }

    /// The style of this process, the one place the CLI builds it: styled only when standard
    /// output and standard error are both terminals (the result lines go to the first, the
    /// loading lines to the second) and the environment does not ask for plain output.
    static func process(environment: [String: String], plainFlag: Bool = false) -> TerminalStyle {
        let out = live(environment: environment, descriptor: STDOUT_FILENO, plainFlag: plainFlag)
        guard isatty(STDERR_FILENO) == 1 else { return TerminalStyle(styled: false, width: nil) }
        return out
    }

    /// This style with motion and colour off and the width kept: what `--plain` gives.
    var plainForm: TerminalStyle { TerminalStyle(styled: false, width: width) }

    // MARK: Named styles

    /// A named style. Colour is never the only carrier of meaning: `success`, `warning` and
    /// `failure` lines also carry a symbol or a word, see `status`. `accent` marks what Aviary
    /// itself says; `key` is the chosen row of a menu.
    enum Role: CaseIterable, Sendable {
        case title, heading, muted, success, warning, failure, accent, key

        /// The SGR parameters of the role. Only the 16 named colours, so the person's own
        /// terminal theme decides how each one looks on a light and on a dark ground.
        var code: String {
            switch self {
            case .title: return "1"
            case .heading: return "1;36"
            case .muted: return "2"
            case .success: return "32"
            case .warning: return "33"
            case .failure: return "31"
            case .accent: return "93"
            case .key: return "7"
            }
        }
    }

    static let reset = "\u{1B}[0m"

    /// `text` in `role`: wrapped in the role's ANSI sequence when styled, bare when plain. The
    /// text is written as given; untrusted text must pass `SafeText` first.
    func paint(_ text: String, _ role: Role) -> String {
        guard styled, !text.isEmpty else { return text }
        return "\u{1B}[\(role.code)m" + text + Self.reset
    }

    func title(_ text: String) -> String { paint(text, .title) }
    func heading(_ text: String) -> String { paint(text, .heading) }
    func muted(_ text: String) -> String { paint(text, .muted) }
    func accent(_ text: String) -> String { paint(text, .accent) }
    func key(_ text: String) -> String { paint(text, .key) }

    /// How an action ended.
    enum Outcome: Equatable, Sendable {
        case success, warning, failure

        var role: Role {
            switch self {
            case .success: return .success
            case .warning: return .warning
            case .failure: return .failure
            }
        }

        /// The coloured start of the line at a styled terminal.
        var label: String {
            switch self {
            case .success: return "✓"
            case .warning: return "Warning:"
            case .failure: return "Error:"
            }
        }

        /// The word in plain output.
        var word: String {
            switch self {
            case .success: return "ok"
            case .warning: return "warning"
            case .failure: return "failed"
            }
        }
    }

    /// One result line: styled `✓ text` or `Error: text` with a coloured start, plain
    /// `ok: text` or `failed: text`.
    func status(_ outcome: Outcome, _ text: String) -> String {
        styled ? paint(outcome.label, outcome.role) + " " + text : outcome.word + ": " + text
    }

    func success(_ text: String) -> String { status(.success, text) }
    func warning(_ text: String) -> String { status(.warning, text) }
    func failure(_ text: String) -> String { status(.failure, text) }
}

/// The sequences that move the cursor or change the screen. A caller writes them only at a
/// styled terminal or in raw mode; none of them carries a colour. Two places keep sequences of
/// their own: the signal handler of `SecretInput`, which may only write fixed bytes, and
/// `TerminalSession`, which puts back what an agent changed.
enum TerminalControl {
    /// To the start of the line, and the line erased.
    static let clearLine = "\r\u{1B}[2K"
    /// Everything from the cursor to the end of the screen erased.
    static let clearBelow = "\u{1B}[J"
    /// The whole screen erased, the cursor at its top.
    static let clearScreen = "\u{1B}[H\u{1B}[2J"
    static let hideCursor = "\u{1B}[?25l"
    static let showCursor = "\u{1B}[?25h"
    static let enterAlternateScreen = "\u{1B}[?1049h"
    static let leaveAlternateScreen = "\u{1B}[?1049l"

    static func up(_ lines: Int) -> String { "\u{1B}[\(lines)A" }

    /// `text` without the colours of `TerminalStyle`, to measure it.
    static func withoutColour(_ text: String) -> String {
        text.replacingOccurrences(
            of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
    }
}
