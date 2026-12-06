import SwiftUI

/// What one Network row shows. Every field is plain text (M5 plan ruling E11); an absent field is
/// empty.
public struct NetworkRowContent: Identifiable, Equatable, Sendable {
    public let id: Int
    public let time: String
    public let proto: String
    public let visibility: String
    public let method: String
    public let host: String
    public let path: String
    public let status: String
    public let sent: String
    public let received: String
    public let duration: String
    public let rule: String
    public let reason: String
    public let isBlocked: Bool
    public let isMetadataOnly: Bool
    public let isError: Bool

    public init(
        id: Int, time: String, proto: String = "", visibility: String = "", method: String = "",
        host: String = "", path: String = "", status: String = "", sent: String = "",
        received: String = "", duration: String = "", rule: String = "", reason: String = "",
        isBlocked: Bool = false, isMetadataOnly: Bool = false, isError: Bool = false
    ) {
        self.id = id
        self.time = time
        self.proto = proto
        self.visibility = visibility
        self.method = method
        self.host = host
        self.path = path
        self.status = status
        self.sent = sent
        self.received = received
        self.duration = duration
        self.rule = rule
        self.reason = reason
        self.isBlocked = isBlocked
        self.isMetadataOnly = isMetadataOnly
        self.isError = isError
    }

    /// A blocked row has no path to show, so its reason takes the place (spec 5.8).
    public var pathCell: String {
        path.isEmpty && (isBlocked || isError) && !reason.isEmpty ? reason : path
    }

    /// The status cell: a blocked row without a status says so.
    public var statusCell: String {
        if !status.isEmpty { return status }
        return isBlocked ? "Blocked" : isError ? "Error" : ""
    }

    /// The fields of the selected row, below the table. Empty fields are left out.
    public var fields: [KeyValueRow] {
        let all: [(String, String, Bool)] = [
            ("Time", time, true), ("Protocol", proto, false), ("Visibility", visibility, false),
            ("Method", method, false), ("Host", host, true), ("Path", path, true),
            ("Status", status, false), ("Sent", sent, false), ("Received", received, false),
            ("Duration", duration, false), ("Rule", rule, false), ("Reason", reason, false),
        ]
        return all.filter { !$0.1.isEmpty }.map {
            KeyValueRow(key: $0.0, value: $0.1, monospaced: $0.2)
        }
    }
}

/// The Network table (spec 5.8): Time, Protocol, Visibility, Method, Host, Path, Status, Sent,
/// Received, Duration and Rule. There is no Process column (no sensor in this version), no Allow
/// button and no bodies. Rows are lazy, so thousands stay smooth. The table is wider than the
/// run pane, so it scrolls sideways. Rows come newest first and the Time column is the time
/// rail (ruling L13). Hovering a row highlights it and reports its id through `onHover`, nil
/// when the pointer leaves (C64, point 13); a click still selects.
public struct NetworkTable: View {
    struct Column: Identifiable {
        let id: String
        let width: Double
        let alignment: Alignment
        /// 0 for a fixed column; otherwise this column's share of the free width.
        var flex: Double = 0
        let text: (NetworkRowContent) -> String
    }

    static let columns: [Column] = [
        Column(id: "Time", width: 66, alignment: .leading) { $0.time },
        Column(id: "Protocol", width: 52, alignment: .leading) { $0.proto },
        Column(id: "Visibility", width: 96, alignment: .leading) { $0.visibility },
        Column(id: "Method", width: 52, alignment: .leading) { $0.method },
        Column(id: "Host", width: 90, alignment: .leading, flex: 0.4) { $0.host },
        Column(id: "Path", width: 90, alignment: .leading, flex: 0.6) { $0.pathCell },
        Column(id: "Status", width: 52, alignment: .leading) { $0.statusCell },
        Column(id: "Sent", width: 62, alignment: .trailing) { $0.sent },
        Column(id: "Received", width: 66, alignment: .trailing) { $0.received },
        Column(id: "Duration", width: 62, alignment: .trailing) { $0.duration },
        Column(id: "Rule", width: 84, alignment: .leading) { $0.rule },
    ]

    /// The names of the columns, in order.
    public static var columnNames: [String] { columns.map(\.id) }

    private static var gaps: Double {
        Double(columns.count - 1) * Tokens.Spacing.s + 2 * Tokens.Spacing.s
    }

    /// The width of each column for a table `available` points wide. Host and Path share
    /// the free width, and never get less than their minimum; the other columns are fixed. The
    /// table scrolls sideways only when `available` is below `minimumWidth`.
    static func widths(available: Double) -> [Double] {
        let fixed = columns.filter { $0.flex == 0 }.reduce(0) { $0 + $1.width }
        let minimum = columns.filter { $0.flex > 0 }.reduce(0) { $0 + $1.width }
        let free = max(available - fixed - gaps, minimum)
        let weights = columns.reduce(0) { $0 + $1.flex }
        return columns.map { $0.flex == 0 ? $0.width : max($0.width, free * $0.flex / weights) }
    }

    /// The narrowest the table gets before it scrolls sideways.
    static var minimumWidth: Double { widths(available: 0).reduce(0, +) + gaps }

    /// Newest first, in the order the model gives.
    let rows: [NetworkRowContent]
    @Binding var selection: Int?
    let newCount: Int
    let onFollowing: (Bool) -> Void
    let onHover: (Int?) -> Void
    @State private var available = 0.0
    /// The row under the pointer, or nil.
    @State private var hovered: Int?
    /// The rows that open a turn's block, with the turn's number (owner's request,
    /// 6 December 2026).
    let turnDividers: [Int: Int]
    /// True when older turns are left; the end of the list then asks for the turn before.
    let hasMore: Bool
    let onReachEnd: () -> Void

    /// - Parameter hovered: the row drawn as hovered at first; a render passes it, since a
    ///   render has no pointer.
    public init(
        rows: [NetworkRowContent], selection: Binding<Int?>, newCount: Int = 0,
        hovered: Int? = nil, onFollowing: @escaping (Bool) -> Void = { _ in },
        onHover: @escaping (Int?) -> Void = { _ in },
        turnDividers: [Int: Int] = [:], hasMore: Bool = false,
        onReachEnd: @escaping () -> Void = {}
    ) {
        self.turnDividers = turnDividers
        self.hasMore = hasMore
        self.onReachEnd = onReachEnd
        self.rows = rows
        self._selection = selection
        self.newCount = newCount
        self.onFollowing = onFollowing
        self.onHover = onHover
        self._hovered = State(initialValue: hovered)
    }

    /// The fill of a row: the selection, else the hover, else none.
    static func fill(selected: Bool, hovered: Bool) -> Color {
        if selected { return Color.av.accentMuted }
        return hovered ? Color.av.rowHover : Color.clear
    }

    private func hover(_ id: Int, _ inside: Bool) {
        if inside {
            hovered = id
            onHover(id)
        } else if hovered == id {
            hovered = nil
            onHover(nil)
        }
    }

    /// The rows whose rail shows no time: the row above has the same second.
    private var repeated: Set<Int> {
        TimeRail.repeatedTimes(rows.map { (id: $0.id, time: $0.time) })
    }

    private var selected: NetworkRowContent? {
        selection.flatMap { id in rows.first { $0.id == id } }
    }

    public var body: some View {
        let widths = Self.widths(available: available)
        let total = widths.reduce(0, +) + Self.gaps
        let repeated = repeated
        return VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            AvScroll(.horizontal) {
                VStack(alignment: .leading, spacing: 0) {
                    header(widths)
                    Divider().overlay(Color.av.separator)
                    FollowingList(
                        newestId: rows.first?.id, newCount: newCount, noun: "requests",
                        onFollowing: onFollowing
                    ) {
                        ForEach(rows) { row in
                            if let turn = turnDividers[row.id] { TurnDivider(turn: turn) }
                            Button {
                                selection = selection == row.id ? nil : row.id
                            } label: {
                                line(row, widths, showsTime: !repeated.contains(row.id))
                            }
                            .buttonStyle(.plain)
                            .onHover { hover(row.id, $0) }
                            .accessibilityLabel(spoken(row))
                            .accessibilityAddTraits(
                                selection == row.id ? [.isButton, .isSelected] : .isButton)
                        }
                        if hasMore {
                            // Made only when the person scrolls to the end of the lazy list.
                            OlderTurnLine().onAppear(perform: onReachEnd)
                        }
                    }
                }
                .frame(width: total)
            }
            if let selected {
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    Text("Selected request")
                        .avTextStyle("section")
                        .foregroundStyle(Color.av.textTertiary)
                    AvScroll { KeyValueTable(rows: selected.fields) }
                        .frame(maxHeight: 200)
                }
                .padding(Tokens.Spacing.s)
                .background(
                    Color.av.bgCard, in: RoundedRectangle(cornerRadius: Tokens.Radius.pill))
            }
        }
        .onGeometryChange(for: Double.self, of: { $0.size.width }, action: { available = $0 })
    }

    private func header(_ widths: [Double]) -> some View {
        HStack(spacing: Tokens.Spacing.s) {
            ForEach(Array(Self.columns.enumerated()), id: \.element.id) { index, column in
                Text(column.id)
                    .font(Font.av(Tokens.textStyle("caption")))
                    .foregroundStyle(Color.av.textTertiary)
                    .frame(width: widths[index], alignment: column.alignment)
            }
        }
        .padding(.horizontal, Tokens.Spacing.s)
        .frame(height: Tokens.RowHeight.tableRow)
        .accessibilityHidden(true)
    }

    private func line(_ row: NetworkRowContent, _ widths: [Double], showsTime: Bool) -> some View {
        HStack(spacing: Tokens.Spacing.s) {
            ForEach(Array(Self.columns.enumerated()), id: \.element.id) { index, column in
                let text = column.text(row)
                if column.id == "Time" {
                    TimeRail(time: showsTime ? text : nil)
                        .frame(width: widths[index], alignment: column.alignment)
                        .help(text)
                } else {
                    cell(text, row, column, width: widths[index])
                }
            }
        }
        .padding(.horizontal, Tokens.Spacing.s)
        .frame(height: Tokens.RowHeight.tableRow)
        .background(
            Self.fill(selected: selection == row.id, hovered: hovered == row.id),
            in: RoundedRectangle(cornerRadius: Tokens.Radius.badge)
        )
        .contentShape(Rectangle())
    }

    private func cell(_ text: String, _ row: NetworkRowContent, _ column: Column, width: Double)
        -> some View
    {
        Text(verbatim: text)
            .font(Font.av(Tokens.textStyle(Self.isMono(column.id) ? "mono" : "body")))
            .foregroundStyle(color(column.id, row))
            .lineLimit(1)
            .truncationMode(column.flex > 0 ? .middle : .tail)
            .frame(width: width, alignment: column.alignment)
            .help(
                text.isEmpty && row.isMetadataOnly
                    && (column.id == "Method" || column.id == "Path")
                    ? "Metadata only: the request was not read" : text)
    }

    static func isMono(_ column: String) -> Bool {
        ["Time", "Host", "Path"].contains(column)
    }

    private func color(_ column: String, _ row: NetworkRowContent) -> Color {
        if row.isError && (column == "Status" || column == "Path") { return Color.av.errorWord }
        return column == "Time" ? Color.av.textSecondary : Color.av.textPrimary
    }

    private func spoken(_ row: NetworkRowContent) -> String {
        let parts = [row.time, row.method, row.host + row.pathCell, row.statusCell]
        return parts.filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

#Preview("NetworkTable · Dark") {
    PreviewPanel(scheme: .dark) { NetworkTableGallery() }
}

#Preview("NetworkTable · Light") {
    PreviewPanel(scheme: .light) { NetworkTableGallery() }
}

private struct NetworkTableGallery: View {
    @State private var selection: Int? = 2

    var body: some View {
        // Row 1 is drawn hovered, row 2 selected.
        NetworkTable(
            rows: [
                NetworkRowContent(
                    id: 1, time: "10:15:30", proto: "https", visibility: "Inspected",
                    method: "GET", host: "registry.npmjs.org", path: "/express", status: "200",
                    sent: "512 B", received: "1.2 MiB", duration: "1.2 s", rule: "allow-all"),
                NetworkRowContent(
                    id: 2, time: "10:15:31", proto: "https", host: "evil.test",
                    reason: "not on the allowlist", isBlocked: true, isError: true),
            ], selection: $selection, hovered: 1
        )
        .frame(width: 520, height: 300)
    }
}
