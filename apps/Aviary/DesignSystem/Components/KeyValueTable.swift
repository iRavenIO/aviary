import SwiftUI

public struct KeyValueRow: Identifiable, Sendable, Hashable {
    public let id: String
    public let key: String
    public let value: String
    /// Mono text for paths, IDs and other literal values (4.4).
    public let monospaced: Bool

    public init(key: String, value: String, monospaced: Bool = false) {
        self.id = key
        self.key = key
        self.value = value
        self.monospaced = monospaced
    }
}

/// Two columns: keys in textSecondary, values in textPrimary (4.6). Rows are 28 pt high and
/// divided by separators.
public struct KeyValueTable: View {
    let rows: [KeyValueRow]

    public init(rows: [KeyValueRow]) { self.rows = rows }

    public var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                if index > 0 { Divider().overlay(Color.av.separator) }
                HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.l) {
                    Text(row.key)
                        .font(Font.av(Tokens.textStyle("body")))
                        .foregroundStyle(Color.av.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(row.value)
                        .font(Font.av(Tokens.textStyle(row.monospaced ? "mono" : "body")))
                        .foregroundStyle(Color.av.textPrimary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: Tokens.RowHeight.tableRow)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(ComponentText.rowSpoken(key: row.key, value: row.value))
            }
        }
    }
}

#Preview("KeyValueTable · Dark") {
    PreviewPanel(scheme: .dark) { KeyValueTableGallery() }
}

#Preview("KeyValueTable · Light") {
    PreviewPanel(scheme: .light) { KeyValueTableGallery() }
}

private struct KeyValueTableGallery: View {
    var body: some View {
        KeyValueTable(rows: [
            KeyValueRow(key: "Agent", value: "claude"),
            KeyValueRow(key: "Project", value: "my-project"),
            KeyValueRow(key: "Folder", value: "~/Sites/my-project", monospaced: true),
        ])
        .frame(maxWidth: 420)
    }
}
