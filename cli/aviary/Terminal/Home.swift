import AviaryKit
import Foundation

/// What the home of `aviary` with no words shows: the runs, the images and the sign-in state
/// per agent. Everything here came from the daemon and is cleaned when drawn.
struct HomeData: Equatable, Sendable {
    /// Newest first.
    var runs: [RunSummary]
    var images: [ImageSummary]
    var signIn: [HomeSignIn]

    init(runs: [RunSummary] = [], images: [ImageSummary] = [], signIn: [HomeSignIn] = []) {
        self.runs = Self.newestFirst(runs)
        self.images = images
        self.signIn = signIn
    }

    /// The runs by start time, newest first; a run with no start time last, ties by id.
    static func newestFirst(_ runs: [RunSummary]) -> [RunSummary] {
        runs.sorted { left, right in
            let a = left.startedAt ?? Int64.min
            let b = right.startedAt ?? Int64.min
            return a != b ? a > b : left.id < right.id
        }
    }
}

/// The sign-in state of one agent. No secret is read: only whether a way holds one.
struct HomeSignIn: Equatable, Sendable {
    var agent: String
    /// Nil when the daemon could not say.
    var signedIn: Bool?

    var words: String {
        switch signedIn {
        case true?: return "signed in"
        case false?: return "not signed in"
        case nil: return "unknown"
        }
    }
}

/// What a key of the home asks for.
enum HomeAction: Equatable, Sendable {
    case attach(String)
    case stop(String)
    case review(String)
    case newRun
    case reload
    case leave
}

/// The keys of the home as a pure state machine. Arrows, j and k, Enter, q, Esc, Ctrl-C and
/// Ctrl-D are parsed by `ChoiceMenuState`; the home adds s, r, n and R.
struct HomeState: Equatable, Sendable {
    private(set) var runIds: [String]
    private var menu: ChoiceMenuState

    init(runIds: [String], selected: Int = 0) {
        self.runIds = runIds
        menu = ChoiceMenuState(count: runIds.count, selected: selected)
    }

    var selected: Int { menu.selected }
    var selectedId: String? { runIds.isEmpty ? nil : runIds[menu.selected] }
    var inEscape: Bool { menu.inEscape }

    /// New rows after a reload. The selected run stays selected when it is still there, else
    /// the same row number, cut to the list.
    mutating func reload(runIds: [String]) {
        let keep = selectedId.flatMap { runIds.firstIndex(of: $0) } ?? menu.selected
        self = HomeState(runIds: runIds, selected: keep)
    }

    mutating func feed(_ byte: UInt8) -> HomeAction? {
        if !menu.inEscape {
            switch byte {
            case UInt8(ascii: "s"): return selectedId.map(HomeAction.stop)
            case UInt8(ascii: "r"): return selectedId.map(HomeAction.review)
            case UInt8(ascii: "n"): return .newRun
            case UInt8(ascii: "R"): return .reload
            case UInt8(ascii: "0")...UInt8(ascii: "9"): return nil  // no pick by number here
            case 0x0D, 0x0A: return selectedId.map(HomeAction.attach)
            default: break
            }
        }
        switch menu.feed([byte]) {
        case .picked(let index)?: return .attach(runIds[index])
        case .left?: return .leave
        case nil: return nil
        }
    }

    /// The reader calls this when ESC was followed by nothing within the timeout.
    mutating func escapeTimedOut() -> HomeAction? {
        menu.escapeTimedOut() == .left ? .leave : nil
    }
}

/// The drawing of the home as lines: pure, so a test sees exactly what is drawn. Every line is
/// cut to the width before it is styled, and there are never more lines than the height.
enum HomeView {
    static let keysLine =
        "Up/Down move, Enter attach, s stop, r review, n new run, R reload, q leave"
    /// The most images shown; the home is a short overview.
    static let maxImages = 3
    /// The most agents shown.
    static let maxAgents = 3

    static func lines(
        _ data: HomeData, selected: Int, note: String? = nil, styled: Bool, width: Int,
        height: Int
    ) -> [String] {
        let width = max(width, 1)
        let height = max(height, 1)
        let style = TerminalStyle(styled: styled, width: width)
        func cut(_ text: String) -> String { TextWidth.truncate(text, to: width) }

        let imageRows = imageLines(data.images, width: width)
        let signRows = signInLines(data.signIn, width: width)
        let noteRows = note.map { [cut("  " + SafeText.clean($0, keepNewlines: false))] } ?? []
        let fixed = 5  // the title, three section titles and the keys line
        let room = max(1, height - fixed - imageRows.count - signRows.count - noteRows.count)

        var out: [String] = [style.accent(cut("Aviary")), style.heading(cut("Runs"))]
        out += runLines(data.runs, selected: selected, room: room, style: style)
        out.append(style.heading(cut("Images")))
        out += imageRows
        out.append(style.heading(cut("Sign-in")))
        out += signRows
        // The note and the keys line stay at the bottom; the rest is cut to fit above them.
        let bottom = noteRows + [style.muted(cut(keysLine))]
        let above = max(0, height - bottom.count)
        if out.count > above { out = Array(out.prefix(above)) }
        out += Array(repeating: "", count: above - out.count)
        return Array((out + bottom).suffix(height))
    }

    /// The rows of the runs: a window of `room` rows that holds the selected run.
    static func runLines(
        _ runs: [RunSummary], selected: Int, room: Int, style: TerminalStyle
    ) -> [String] {
        let width = style.width ?? 80
        guard !runs.isEmpty else { return [TextWidth.truncate("  No runs.", to: width)] }
        let start = max(0, min(selected - room + 1, runs.count - room))
        let shown = Array(runs.enumerated()).dropFirst(start).prefix(room)
        let table = TextTable(
            columns: [
                TextTable.Column("RUN"), TextTable.Column("STATE", shrinks: false),
                TextTable.Column("FOLDER"),
            ],
            rows: shown.map { _, run in [run.title ?? run.id, run.state.rawValue, run.cwd] },
            showsTitles: false)
        let body = table.lines(style: TerminalStyle(styled: false, width: max(width - 2, 1)))
        return zip(shown, body).map { item, line in
            let mine = item.offset == selected
            let text = TextWidth.truncate((mine ? "> " : "  ") + line, to: width)
            return mine ? style.key(text) : text
        }
    }

    static func imageLines(_ images: [ImageSummary], width: Int) -> [String] {
        guard !images.isEmpty else { return [TextWidth.truncate("  No images.", to: width)] }
        let rows = images.prefix(maxImages).map { image -> [String] in
            let name =
                image.kind == .base
                ? image.agentId + " (base)" : (image.projectId ?? "-") + " / " + image.agentId
            return [name, ImageText.label(image.status)]
        }
        return indented(rows, width: width)
    }

    static func signInLines(_ agents: [HomeSignIn], width: Int) -> [String] {
        guard !agents.isEmpty else { return [TextWidth.truncate("  No agents.", to: width)] }
        return indented(agents.prefix(maxAgents).map { [$0.agent, $0.words] }, width: width)
    }

    /// A two-column table, cleaned by `TextTable`, two spaces in.
    private static func indented(_ rows: [[String]], width: Int) -> [String] {
        let table = TextTable(
            columns: [TextTable.Column("NAME"), TextTable.Column("STATE", shrinks: false)],
            rows: rows, showsTitles: false)
        return table.lines(style: TerminalStyle(styled: false, width: max(width - 2, 1))).map {
            TextWidth.truncate("  " + $0, to: width)
        }
    }

    /// The text that draws `lines` over the whole screen.
    static func frame(_ lines: [String]) -> String {
        TerminalControl.clearScreen + lines.joined(separator: "\r\n")
    }
}
