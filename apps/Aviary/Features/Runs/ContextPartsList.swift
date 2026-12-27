import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Parts of one request: a row per part with its tokens, bytes and share, and the MCP
/// servers under their row, the largest part first. The Context tab and a subagent's card draw it the same way.
struct ContextPartsList: View {
    let parts: ContextParts
    /// What Sift left out, shown under the tool results row; nil shows nothing.
    var sift: String? = nil

    static let bytesWidth = 72.0
    /// The column of a share, for "under 1%".
    static let shareWidth = 60.0
    static let tokensWidth = 140.0

    /// The largest first; parts of one size keep their order.
    static func strongestFirst(_ rows: [ContextPartRow]) -> [ContextPartRow] {
        rows.enumerated().sorted { ($0.element.share, $1.offset) > ($1.element.share, $0.offset) }
            .map(\.element)
    }

    var body: some View {
        let places = ContextPartPlaces(parts.rows.map { ($0.label, $0.share) })
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            ForEach(Self.strongestFirst(parts.rows)) { row in
                partRow(row, places[row.label])
                if row.kind == .toolResults, let sift { ContextSiftNote(line: sift) }
                ForEach(row.servers) { server in serverRow(server) }
            }
        }
    }

    /// The numbers of a part. The tokens are told as an estimate, because the agent reports only
    /// the sum of a request.
    private func partRow(_ row: ContextPartRow, _ part: DataPart?) -> some View {
        var figures = [
            ContextFigure(text: SessionText.bytes(row.bytes), width: Self.bytesWidth),
            ContextFigure(text: SessionText.percent(row.share), width: Self.shareWidth),
        ]
        if let tokens = row.aboutTokens {
            figures.insert(
                ContextFigure(
                    text: "about " + SessionText.tokens(tokens), width: Self.tokensWidth,
                    strong: true), at: 0)
        }
        return ContextPartLine(part: part, name: row.label, figures: figures)
    }

    private func serverRow(_ server: ContextServerRow) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
            Text(verbatim: server.name)
                .font(Font.av(Tokens.textStyle("mono")))
                .foregroundStyle(Color.av.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(verbatim: "\(server.tools) tool" + (server.tools == 1 ? "" : "s"))
                .fixedSize()
            Spacer(minLength: Tokens.Spacing.s)
            Text(verbatim: SessionText.bytes(server.bytes))
                .fixedSize()
                .frame(minWidth: Self.bytesWidth, alignment: .trailing)
            Text(verbatim: SessionText.percent(server.share))
                .fixedSize()
                .frame(minWidth: Self.shareWidth, alignment: .trailing)
        }
        .avStyle("body")
        .monospacedDigit()
        .foregroundStyle(Color.av.textSecondary)
        // Under the name of its part, after the dot.
        .padding(.leading, Tokens.Spacing.l)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("MCP server \(server.name)")
        .accessibilityValue(ContextTabText.server(server))
    }
}
