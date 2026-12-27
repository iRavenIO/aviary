import AppKit
import AviaryAppCore
import AviaryDesignSystem
import SwiftUI

/// The requests of a run as a table that always fits its page: a narrow one leaves columns out
/// instead of scrolling sideways, and a click shows every field of a request. Rows are lazy and
/// newest first. The row under the pointer is the model's, so the map shows only its
/// place; each row reads it for itself, so a move of the pointer does not build the list again.
struct RunRequestTable: View {
    let model: RunNetworkModel
    let width: Double
    let onOpen: (Int) -> Void

    var body: some View {
        let host = RequestColumns.hostWidth(model.shownRows.map(\.host))
        let columns = RequestColumns.fitting(
            width, withPath: model.shownRows.contains { !$0.isMetadataOnly }, host: host,
            path: RequestColumns.pathWidth(
                model.shownRows.map { EventRowMapper.content($0).pathCell }))
        let widths = RequestColumns.widths(columns, in: width, host: host)
        let repeated = TimeRail.repeatedTimes(model.shownRows.map { (id: $0.id, time: $0.time) })
        VStack(alignment: .leading, spacing: 0) {
            header(columns, widths)
            Rectangle().fill(Color.av.separator).frame(height: 1)
            FollowingList(
                newestId: model.shownRows.first?.id, newCount: model.newEventCount,
                noun: "requests", onFollowing: { model.setFollowing($0) },
                content: {
                    ForEach(model.shownRows) { row in
                        if let turn = model.turnDividers[row.id] { TurnDivider(turn: turn) }
                        RequestRow(
                            row: EventRowMapper.content(row), model: model, columns: columns,
                            widths: widths, showsTime: !repeated.contains(row.id), onOpen: onOpen)
                    }
                    if model.hasMoreTurns {
                        // Made only when the person scrolls to the end of the lazy list.
                        OlderTurnLine().onAppear { model.showOlderTurn() }
                    } else if model.droppedCount > 0 {
                        // The oldest rows are at the bottom, so the note stands there.
                        TabNote(EventTabText.dropped(model.droppedCount, noun: "requests"))
                            .padding(Tokens.Spacing.s)
                    }
                })
        }
    }

    private func header(_ columns: [RequestColumn], _ widths: [Double]) -> some View {
        HStack(spacing: Tokens.Spacing.s) {
            ForEach(Array(columns.enumerated()), id: \.element) { index, column in
                Text(verbatim: column.rawValue)
                    .avStyle("section")
                    .foregroundStyle(Color.av.textSecondary)
                    .lineLimit(1)
                    .frame(width: widths[index], alignment: column.alignment)
            }
        }
        .padding(.horizontal, Tokens.Spacing.s)
        .frame(height: Tokens.RowHeight.tableRow)
        // Each row says its fields by name.
        .accessibilityHidden(true)
    }
}

/// The columns, in the order they stand.
enum RequestColumn: String, CaseIterable, Sendable {
    case time = "Time"
    case proto = "Protocol"
    case visibility = "Visibility"
    case method = "Method"
    case host = "Host"
    case path = "Path"
    case status = "Status"
    case sent = "Sent"
    case received = "Received"
    case duration = "Duration"
    case rule = "Rule"

    /// The room its words need; for the host and the path the least they get.
    var width: Double {
        switch self {
        case .time: TimeRail.width
        case .proto: 78
        case .visibility: 128
        case .method: 72
        case .host: 128
        case .path: 80
        case .status: 96
        case .sent: 72
        case .received: 84
        case .duration: 84
        case .rule: 96
        }
    }

    /// Whether the column takes what is free.
    var isFlexible: Bool { self == .host || self == .path }

    var alignment: Alignment {
        switch self {
        case .sent, .received, .duration: .trailing
        default: .leading
        }
    }

    var isMono: Bool { self == .time || self == .host || self == .path }

    func text(_ row: NetworkRowContent) -> String {
        switch self {
        case .time: row.time
        case .proto: row.proto
        case .visibility: row.visibility
        case .method: row.method
        case .host: row.host
        case .path: row.pathCell
        case .status: row.statusCell
        case .sent: row.sent
        case .received: row.received
        case .duration: row.duration
        case .rule: row.rule
        }
    }
}

/// Which columns a table of a width shows.
enum RequestColumns {
    /// What a request is about: these are always there.
    static let always: [RequestColumn] = [.time, .host, .path, .status]
    /// The others come in this order as the table gets wider.
    static let later: [RequestColumn] = [
        .received, .rule, .duration, .method, .sent, .visibility, .proto,
    ]

    /// The least width of a table with these columns.
    static func least(_ columns: [RequestColumn]) -> Double {
        columns.reduce(0) { $0 + $1.width } + Double(columns.count + 1) * Tokens.Spacing.s
    }

    // A host longer than this makes no other column wait for it.
    static let widestHost = 280.0
    // A path longer than this makes no other column wait for it.
    static let widestPath = 320.0
    /// What the path keeps when the hosts need its room: the words "not read".
    static let leastPath = 56.0
    /// One letter of the code font: every one is as wide.
    private static let letter: Double = {
        let font = NSFont.monospacedSystemFont(
            ofSize: Tokens.textStyle("mono").size, weight: .regular)
        return ("M" as NSString).size(withAttributes: [.font: font]).width
    }()

    /// What the longest of these hosts needs to stand there whole.
    static func hostWidth(_ hosts: [String]) -> Double {
        max(RequestColumn.host.width, textWidth(hosts))
    }

    /// The same for the paths.
    static func pathWidth(_ paths: [String]) -> Double {
        max(RequestColumn.path.width, textWidth(paths))
    }

    private static func textWidth(_ texts: [String]) -> Double {
        let longest = texts.reduce(0) { max($0, $1.count) }
        return (Double(longest) * letter).rounded(.up) + 1
    }

    /// The columns that fit once the hosts and the paths stand there whole.
    /// - Parameter withPath: false when no request of the table was read, so none has a path.
    static func fitting(
        _ width: Double, withPath: Bool = true, host: Double = RequestColumn.host.width,
        path: Double = RequestColumn.path.width
    ) -> [RequestColumn] {
        var more = min(host, widestHost) - RequestColumn.host.width
        if withPath { more += min(path, widestPath) - RequestColumn.path.width }
        var shown = withPath ? always : always.filter { $0 != .path }
        for column in later {
            guard least(shown + [column]) + more <= width else { break }
            shown.append(column)
        }
        return RequestColumn.allCases.filter(shown.contains)
    }

    /// The width of each column: the host gets what it needs first and the path the rest, so the
    /// path is cut before the host. Without a path the host takes all of it.
    static func widths(
        _ columns: [RequestColumn], in width: Double, host: Double = RequestColumn.host.width
    ) -> [Double] {
        let free = max(0, width - least(columns))
        let forHost =
            columns.contains(.path)
            ? min(
                free + RequestColumn.path.width - leastPath,
                max(0, host - RequestColumn.host.width)) : free
        return columns.map {
            switch $0 {
            case .host: $0.width + forHost
            case .path: $0.width + free - forHost
            default: $0.width
            }
        }
    }
}

private struct RequestRow: View {
    let row: NetworkRowContent
    let model: RunNetworkModel
    let columns: [RequestColumn]
    let widths: [Double]
    let showsTime: Bool
    let onOpen: (Int) -> Void

    var body: some View {
        Button {
            onOpen(row.id)
        } label: {
            line
        }
        .buttonStyle(TabRowButtonStyle(hovered: model.hoveredRow == row.id))
        .onHover { inside in
            if inside {
                model.hoveredRow = row.id
            } else if model.hoveredRow == row.id {
                model.hoveredRow = nil
            }
        }
        .accessibilityLabel(Self.spoken(row))
        .accessibilityHint("Opens the details of this request")
    }

    private var line: some View {
        HStack(spacing: Tokens.Spacing.s) {
            ForEach(Array(columns.enumerated()), id: \.element) { index, column in
                if column == .time {
                    TimeRail(time: showsTime ? row.time : nil)
                        .help(row.time)
                } else {
                    cell(column, width: widths[index])
                }
            }
        }
        .padding(.horizontal, Tokens.Spacing.s)
        .frame(height: Tokens.RowHeight.timeline)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.av.separator).frame(height: 1)
                .padding(.leading, TimeRail.width + 2 * Tokens.Spacing.s)
        }
    }

    private static let notRead = "Metadata only: the request was not read"

    private func cell(_ column: RequestColumn, width: Double) -> some View {
        let text = column.text(row)
        // A request that was not read has no path; the row says so and is not left empty.
        let unread = column == .path && text.isEmpty && row.isMetadataOnly
        return HStack(spacing: Tokens.Spacing.xs) {
            if column == .status, row.isBlocked || row.isError {
                Image(
                    systemName: (row.isBlocked
                        ? Tokens.Icons.State.refused : Tokens.Icons.State.failed).symbol
                )
                .font(.av(symbol: Tokens.SymbolSize.regular))
                .foregroundStyle(Color.av.errorWord)
            }
            Text(verbatim: unread ? "not read" : text)
                .font(Self.font(column, unread: unread))
                .foregroundStyle(unread ? Color.av.textSecondary : color(column))
                .lineLimit(1)
                .truncationMode(column.isFlexible ? .middle : .tail)
        }
        .frame(width: width, alignment: column.alignment)
        .help(text.isEmpty && row.isMetadataOnly ? Self.notRead : text)
    }

    /// Numbers have figures of one width, so a column of them can be compared.
    private static func font(_ column: RequestColumn, unread: Bool) -> Font {
        if column.isMono, !unread { return Font.av(Tokens.textStyle("mono")) }
        let body = Font.av(Tokens.textStyle("body"))
        return column.alignment == .trailing || column == .status ? body.monospacedDigit() : body
    }

    /// A row that failed or was blocked says it with an icon and a word in Status; only these two
    /// take the colour of an error.
    private func color(_ column: RequestColumn) -> Color {
        let bad = (row.isError || row.isBlocked) && column == .status
        return bad ? Color.av.errorWord : Color.av.textPrimary
    }

    /// Everything the row can show, also the columns a narrow table leaves out.
    static func spoken(_ row: NetworkRowContent) -> String {
        var parts = [row.time, row.method, row.host + row.pathCell, row.statusCell]
        if row.isBlocked && !row.status.isEmpty { parts.append("Blocked") }
        if row.isMetadataOnly { parts.append("not read") }
        if !row.received.isEmpty { parts.append("received \(row.received)") }
        if !row.rule.isEmpty { parts.append("rule \(row.rule)") }
        return parts.filter { !$0.isEmpty }.joined(separator: ", ")
    }
}
