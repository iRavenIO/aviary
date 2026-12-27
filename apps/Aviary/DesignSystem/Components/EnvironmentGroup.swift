import SwiftUI

/// One row of the Environment group.
public struct EnvironmentRow: Identifiable, Sendable {
    public let key: String
    public let value: String
    public let detail: String?
    public let help: String?
    /// False for "Not known", which stands quietly in the place of a value.
    public let isKnown: Bool
    /// True until the value can be known.
    public let isLoading: Bool
    public var id: String { key }

    public init(
        key: String, value: String, detail: String? = nil, help: String? = nil,
        isKnown: Bool = true,
        isLoading: Bool = false
    ) {
        self.isLoading = isLoading
        self.isKnown = isKnown
        self.key = key
        self.value = value
        self.detail = detail
        self.help = help
    }
}

/// The name of a group of the session panel. The groups stand on the ground, in one column.
public struct PanelGroupTitle: View {
    let title: String

    public init(_ title: String) { self.title = title }

    public var body: some View {
        Text(verbatim: title)
            .avTextStyle("cardTitle")
            .foregroundStyle(Color.av.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }
}

/// The Environment group at the top of the session panel:
/// where the run works. Its name, then a `PanelValueRow` for each fact, with a smaller line under
/// it where there is one.
public struct EnvironmentGroup: View {
    let title: String
    let rows: [EnvironmentRow]

    public init(title: String, rows: [EnvironmentRow]) {
        self.title = title
        self.rows = rows
    }

    /// The full value of a row: the line under it when that is a path that ends in the value.
    nonisolated static func full(_ row: EnvironmentRow) -> String? {
        row.detail.flatMap { $0.hasSuffix("/" + row.value) ? $0 : nil }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            PanelGroupTitle(title)
            ForEach(rows) { row in
                PanelValueRow(
                    key: row.key, value: row.value, detail: row.detail, full: Self.full(row),
                    note: row.help, lines: 2, isKnown: row.isKnown,
                    isLoading: row.isLoading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
