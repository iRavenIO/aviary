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

/// Facts of a card: the name at the left in textSecondary, the value at the right edge in
/// textPrimary. A long value goes on in the next line.
public struct KeyValueTable: View {
    let rows: [KeyValueRow]

    // A fact is as high as a control.
    static let rowHeight = Tokens.Control.height

    public init(rows: [KeyValueRow]) { self.rows = rows }

    public var body: some View {
        VStack(spacing: 0) {
            ForEach(rows) { row in
                HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.l) {
                    Text(row.key)
                        .avTextStyle("body")
                        .foregroundStyle(Color.av.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Text(row.value)
                        .avTextStyle(row.monospaced ? "mono" : "body")
                        .foregroundStyle(Color.av.textPrimary)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .frame(minHeight: Self.rowHeight)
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
