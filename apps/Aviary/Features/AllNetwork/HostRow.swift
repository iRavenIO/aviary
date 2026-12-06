import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// One host of the Network page (amendment C67, point 11): the host, a small timeline of its
/// requests over the page's window, the count of requests and of blocked ones, the bytes, the
/// runs and the time of the newest request. The page rings the host's places while the
/// pointer is on the row, and opens the host's requests on a click.
struct HostRow: View {
    let row: NetworkHostRow

    /// The widest the host column grows before its name is cut in the middle.
    static let hostWidth = 260.0

    var body: some View {
        HStack(spacing: Tokens.Spacing.m) {
            Text(verbatim: row.host)
                .avStyle("body")
                .foregroundStyle(Color.av.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: Self.hostWidth, alignment: .leading)
            HostTimeline(buckets: row.buckets)
            Spacer(minLength: Tokens.Spacing.s)
            caption(row.requestsText, colour: Color.av.textSecondary)
            if let blocked = row.blockedText {
                caption(blocked, colour: Color.av.relaxed)
            }
            caption(row.bytesText, colour: Color.av.textSecondary)
            caption(row.runsText, colour: Color.av.textTertiary)
            Text(verbatim: row.lastSeenText)
                .avStyle("mono")
                .foregroundStyle(Color.av.textSecondary)
                .monospacedDigit()
                .lineLimit(1)
        }
        .rowCardFrame()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityHint("Opens every request to this host.")
    }

    private func caption(_ text: String, colour: Color) -> some View {
        Text(verbatim: text)
            .avStyle("caption")
            .foregroundStyle(colour)
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize()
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
                RoundedRectangle(cornerRadius: 1)
                    .fill(height > 0 ? Color.av.accentChart : Color.av.edgeFaint)
                    .frame(maxWidth: .infinity)
                    .frame(height: height > 0 ? height : 1)
            }
        }
        .frame(width: Self.width, height: Self.height, alignment: .bottom)
        .accessibilityHidden(true)
    }
}
