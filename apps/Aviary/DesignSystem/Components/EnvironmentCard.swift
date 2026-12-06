import SwiftUI

/// One row of the Environment card.
public struct EnvironmentCardRow: Identifiable, Sendable {
    public let key: String
    public let value: String
    public let detail: String?
    public let help: String?
    public var id: String { key }

    public init(key: String, value: String, detail: String? = nil, help: String? = nil) {
        self.key = key
        self.value = value
        self.detail = detail
        self.help = help
    }
}

/// The Environment card at the top of the session panel (owner's request, 6 December 2026):
/// where the run works. Each row is a key with its value at the right and a smaller line under
/// it; a long value is cut in the middle and shown in full in its help.
public struct EnvironmentCard: View {
    let title: String
    let rows: [EnvironmentCardRow]

    public init(title: String, rows: [EnvironmentCardRow]) {
        self.title = title
        self.rows = rows
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Text(title)
                .font(Font.av(Tokens.textStyle("section")))
                .foregroundStyle(Color.av.textTertiary)
                .textCase(.uppercase)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                ForEach(rows) { row in
                    VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                            Text(row.key)
                                .avTextStyle("body")
                                .foregroundStyle(Color.av.textSecondary)
                                .fixedSize()
                            Spacer(minLength: Tokens.Spacing.s)
                            Text(verbatim: row.value)
                                .avTextStyle("bodyStrong")
                                .foregroundStyle(Color.av.textPrimary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        if let detail = row.detail {
                            Text(verbatim: detail)
                                .avTextStyle("caption")
                                .foregroundStyle(Color.av.textTertiary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                    }
                    .help(row.help ?? row.value)
                    .accessibilityElement(children: .combine)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .pageCard()
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}
