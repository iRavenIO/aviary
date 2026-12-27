import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The columns of the table of hosts. Each has one width, so the rows line up although the list is
/// lazy; the host takes the rest. A narrow page leaves out the first of `dropOrder` first.
enum HostColumn: CaseIterable, Hashable {
    case activity, requests, blocked, data, runs, lastSeen

    static let dropOrder: [HostColumn] = [.activity, .data, .runs]
    /// The sets of columns a row tries, the widest first. The head has the same sizes, so it takes
    /// the same set.
    static let sets: [[HostColumn]] = (0...dropOrder.count).map { count in
        allCases.filter { !dropOrder.prefix(count).contains($0) }
    }
    // The least room for the name of a host.
    static let hostWidth = 176.0

    var title: String {
        switch self {
        case .activity: "Activity"
        case .requests: "Requests"
        case .blocked: "Blocked"
        case .data: "Down, up"
        case .runs: "Runs"
        case .lastSeen: "Last seen"
        }
    }

    var width: Double {
        switch self {
        case .activity: HostTimeline.width
        case .requests: 64
        case .blocked: 64
        case .data: 128
        case .runs: 40
        // "28 Dec 23:59:59" in the log's font.
        case .lastSeen: 112
        }
    }

    var alignment: Alignment { self == .activity ? .leading : .trailing }
}

/// One line of the table: the host and then each column in its place.
private struct HostLine<Host: View, Cell: View>: View {
    @ViewBuilder let host: Host
    @ViewBuilder let cell: (HostColumn) -> Cell

    var body: some View {
        ViewThatFits(in: .horizontal) {
            ForEach(HostColumn.sets, id: \.self) { columns in
                HStack(spacing: Tokens.Spacing.l) {
                    host.frame(
                        minWidth: HostColumn.hostWidth, idealWidth: HostColumn.hostWidth,
                        maxWidth: .infinity, alignment: .leading)
                    ForEach(columns, id: \.self) { column in
                        cell(column).frame(width: column.width, alignment: column.alignment)
                    }
                }
            }
        }
    }
}

/// The names of the columns.
struct HostTableHead: View {
    var body: some View {
        HostLine {
            name("Host")
        } cell: {
            name($0.title)
        }
        .padding(.bottom, Tokens.Spacing.s)
        .accessibilityHidden(true)
    }

    private func name(_ text: String) -> some View {
        Text(text)
            .avStyle("caption")
            .foregroundStyle(Color.av.textSecondary)
            .lineLimit(1)
    }
}

/// One host of the Network page: the host, a small timeline of its
/// requests over the page's window, the count of requests and of blocked ones, the bytes, the
/// runs and the time of the newest request. The page rings the host's places while the
/// pointer is on the row, and opens the host's requests on a click.
struct HostRow: View {
    let row: NetworkHostRow

    var body: some View {
        HostLine {
            Text(verbatim: row.host)
                .avStyle("bodyStrong")
                .foregroundStyle(Color.av.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(row.host)
        } cell: { column in
            cell(column)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityHint("Opens every request to this host.")
    }

    @ViewBuilder private func cell(_ column: HostColumn) -> some View {
        switch column {
        case .activity: HostTimeline(buckets: row.buckets)
        case .requests: value(row.requests.formatted())
        case .blocked:
            if row.blocked > 0 {
                HStack(spacing: Tokens.Spacing.xs) {
                    LineIcon("nosign").foregroundStyle(Color.av.degraded)
                    value(row.blocked.formatted(), token: "textPrimary")
                }
            } else {
                value("")
            }
        case .data: value("\(SessionText.bytes(row.bytesDown)), \(SessionText.bytes(row.bytesUp))")
        case .runs: value(row.runs.formatted())
        case .lastSeen: value(row.lastText, style: "mono")
        }
    }

    private func value(_ text: String, token: String = "textSecondary", style: String = "body")
        -> some View
    {
        Text(verbatim: text)
            .avStyle(style)
            .foregroundStyle(Color.av.named(token))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.8)
    }

    var accessibilityText: String {
        var text = "\(row.host), \(row.requestsText)"
        if let blocked = row.blockedText { text += ", \(blocked)" }
        return text + ", \(row.bytesText), \(row.runsText), \(row.lastSeenText)"
    }
}

/// The small timeline of a host: one bar per part of the window, as high as its share of the
/// busiest part. A part with no request shows a faint base line.
struct HostTimeline: View {
    let buckets: [Int]

    static let width = 96.0
    static let height = 18.0
    static let barSpacing = 1.0

    /// The height of each bar, 0 to `height`; a part with a request is at least 2 pt high.
    static func heights(_ buckets: [Int], height: Double = HostTimeline.height) -> [Double] {
        let top = buckets.max() ?? 0
        guard top > 0 else { return buckets.map { _ in 0 } }
        return buckets.map { count in
            count <= 0 ? 0 : max(2, height * Double(count) / Double(top))
        }
    }

    var body: some View {
        let heights = Self.heights(buckets)
        HStack(alignment: .bottom, spacing: Self.barSpacing) {
            ForEach(Array(heights.enumerated()), id: \.offset) { _, height in
                Rectangle()
                    .fill(height > 0 ? Color.av.data(.first) : Color.av.separator)
                    .frame(maxWidth: .infinity)
                    .frame(height: height > 0 ? height : 1)
            }
        }
        .frame(width: Self.width, height: Self.height, alignment: .bottom)
        .accessibilityHidden(true)
    }
}
