import SwiftUI

/// A value a higher level replaced, shown on hover (4.6).
public struct OverriddenValue: Sendable, Hashable {
    public let origin: ConfigOrigin
    public let value: String

    public init(origin: ConfigOrigin, value: String) {
        self.origin = origin
        self.value = value
    }
}

/// One row: the key path, the effective value as text, its origin, the values it overrode
/// (lowest level first) and the line in the file it was read from. A plain view model, so
/// the design system does not depend on the configuration module.
public struct EffectiveConfigRow: Identifiable, Sendable, Hashable {
    public var id: String { keyPath }
    public let keyPath: String
    public let value: String
    public let origin: ConfigOrigin
    public let overridden: [OverriddenValue]
    public let line: Int?

    public init(
        keyPath: String, value: String, origin: ConfigOrigin,
        overridden: [OverriddenValue] = [], line: Int? = nil
    ) {
        self.keyPath = keyPath
        self.value = value
        self.origin = origin
        self.overridden = overridden
        self.line = line
    }
}

public enum EffectiveConfigText {
    /// "DEFAULT: off", one line per overridden value; empty when nothing was overridden.
    public static func overrideLines(_ row: EffectiveConfigRow) -> [String] {
        row.overridden.map { "\($0.origin.word): \($0.value)" }
    }

    /// "network.mode: open. Value from Project. Overrides Default: allowlist."
    public static func spoken(_ row: EffectiveConfigRow) -> String {
        var text = "\(ComponentText.rowSpoken(key: row.keyPath, value: row.value)). "
        text += ComponentText.originSpoken(row.origin) + "."
        if !row.overridden.isEmpty {
            let parts = row.overridden.map { "\($0.origin.spokenName): \($0.value)" }
            text += " Overrides " + parts.joined(separator: ", ") + "."
        }
        return text
    }
}

/// Key, effective value, origin badge and, on hover, the values it overrode (4.6).
public struct EffectiveConfigTable: View {
    let rows: [EffectiveConfigRow]

    public init(rows: [EffectiveConfigRow]) { self.rows = rows }

    public var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                if index > 0 { Divider().overlay(Color.av.separator) }
                EffectiveConfigRowView(row: row)
            }
        }
    }
}

private struct EffectiveConfigRowView: View {
    let row: EffectiveConfigRow
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.l) {
            Text(row.keyPath)
                .font(Font.av(Tokens.textStyle("mono")))
                .foregroundStyle(Color.av.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(row.value)
                .font(Font.av(Tokens.textStyle("mono")))
                .foregroundStyle(Color.av.textPrimary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            OriginBadge(row.origin)
        }
        .frame(minHeight: Tokens.RowHeight.tableRow)
        .background(hovering ? Color.av.bgRaised : Color.clear)
        .onHover { hovering = $0 }
        .popover(isPresented: .constant(hovering && !row.overridden.isEmpty), arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                ForEach(EffectiveConfigText.overrideLines(row), id: \.self) { line in
                    Text(line).font(Font.av(Tokens.textStyle("mono")))
                        .foregroundStyle(Color.av.textSecondary)
                }
            }
            .padding(Tokens.Spacing.m)
            .background(Color.av.bgPopover)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(EffectiveConfigText.spoken(row))
    }
}

#Preview("EffectiveConfigTable · Dark") {
    PreviewPanel(scheme: .dark) { EffectiveConfigTableGallery() }
}

#Preview("EffectiveConfigTable · Light") {
    PreviewPanel(scheme: .light) { EffectiveConfigTableGallery() }
}

private struct EffectiveConfigTableGallery: View {
    var body: some View {
        EffectiveConfigTable(rows: [
            EffectiveConfigRow(keyPath: "agent", value: "claude", origin: .defaults),
            EffectiveConfigRow(
                keyPath: "network.mode", value: "open", origin: .project,
                overridden: [
                    OverriddenValue(origin: .defaults, value: "allowlist"),
                    OverriddenValue(origin: .global, value: "allowlist"),
                ], line: 4),
            EffectiveConfigRow(keyPath: "guest.user", value: "agent", origin: .global, line: 2),
        ])
        .frame(maxWidth: 560)
    }
}
