/// A table of text in columns. Columns are two spaces apart and padded to the widest cell by
/// display width; the last column, when aligned left, is not padded. Every cell, the titles
/// included, is cleaned by `SafeText` (a line break or a tab becomes a space), so text from a
/// run can neither move the cursor nor start a line of its own.
///
/// When the style has a width and the table is wider, the widest columns that may shrink lose
/// columns one at a time, never below their title (or 3 columns), and cut cells end in an
/// ellipsis. With no width (a pipe) nothing is cut. Styled, the titles take the heading style
/// and a column may carry a role for its cells; plain, the same columns with no styling.
struct TextTable: Sendable {
    enum Alignment: Sendable {
        case left, right
    }

    struct Column: Sendable {
        var title: String
        var alignment: Alignment = .left
        /// Whether the column may be cut to fit the width.
        var shrinks: Bool = true
        /// The style of the column's cells at a styled terminal.
        var role: TerminalStyle.Role?

        init(
            _ title: String, alignment: Alignment = .left, shrinks: Bool = true,
            role: TerminalStyle.Role? = nil
        ) {
            self.title = title
            self.alignment = alignment
            self.shrinks = shrinks
            self.role = role
        }
    }

    var columns: [Column]
    var rows: [[String]]
    /// Whether the title row is printed.
    var showsTitles: Bool = true

    init(columns: [Column], rows: [[String]], showsTitles: Bool = true) {
        self.columns = columns
        self.rows = rows
        self.showsTitles = showsTitles
    }

    /// A table whose first row holds the titles, all columns aligned left.
    init(titledRows: [[String]]) {
        let titles = titledRows.first ?? []
        self.init(columns: titles.map { Column($0) }, rows: Array(titledRows.dropFirst()))
    }

    static let gap = "  "

    /// One cell made safe for a terminal.
    static func clean(_ text: String) -> String {
        SafeText.clean(text, keepNewlines: false).replacingOccurrences(of: "\t", with: " ")
    }

    /// The table as lines, with no line break at the end.
    func render(style: TerminalStyle) -> String {
        lines(style: style).joined(separator: "\n")
    }

    func lines(style: TerminalStyle) -> [String] {
        guard !columns.isEmpty else { return [] }
        let count = columns.count
        let titles = columns.map { Self.clean($0.title) }
        let body = rows.map { row in
            (0..<count).map { index in index < row.count ? Self.clean(row[index]) : "" }
        }
        let widths = fit(titles: titles, body: body, width: style.width)
        var out: [String] = []
        if showsTitles {
            out.append(line(titles, widths: widths, style: style, titleRow: true))
        }
        for row in body {
            out.append(line(row, widths: widths, style: style, titleRow: false))
        }
        return out
    }

    /// The width of each column after fitting to `width`.
    func fit(titles: [String], body: [[String]], width: Int?) -> [Int] {
        var widths = titles.indices.map { index in
            let cells = body.map { TextWidth.of($0[index]) }
            return Swift.max(showsTitles ? TextWidth.of(titles[index]) : 0, cells.max() ?? 0)
        }
        guard let width else { return widths }
        let floors = titles.indices.map { index in
            columns[index].shrinks
                ? Swift.min(widths[index], Swift.max(TextWidth.of(titles[index]), 3))
                : widths[index]
        }
        let budget = width - Self.gap.count * (widths.count - 1)
        var total = widths.reduce(0, +)
        while total > budget {
            // The widest column that may still shrink loses one column; ties go to the last.
            var pick: Int?
            for index in widths.indices where widths[index] > floors[index] {
                if let current = pick, widths[index] < widths[current] { continue }
                pick = index
            }
            guard let index = pick else { break }
            widths[index] -= 1
            total -= 1
        }
        return widths
    }

    private func line(_ cells: [String], widths: [Int], style: TerminalStyle, titleRow: Bool)
        -> String
    {
        var parts: [String] = []
        for (index, cell) in cells.enumerated() {
            let column = columns[index]
            let text = TextWidth.truncate(cell, to: widths[index])
            let fill = String(
                repeating: " ", count: Swift.max(0, widths[index] - TextWidth.of(text)))
            let role =
                titleRow
                ? TerminalStyle.Role.heading
                : column.role ?? CellRole.of(title: column.title, cell: text)
            let shown = role.map { style.paint(text, $0) } ?? text
            let last = index == cells.count - 1
            switch column.alignment {
            case .right: parts.append(fill + shown)
            case .left: parts.append(last ? shown : shown + fill)
            }
        }
        return parts.joined(separator: Self.gap)
    }
}
