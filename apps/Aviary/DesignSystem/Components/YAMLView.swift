import SwiftUI

/// An error marker on one line: the message and, when there is one, the fix (4.6).
public struct YAMLMarker: Sendable, Hashable {
    public let message: String
    public let fix: String?

    public init(message: String, fix: String? = nil) {
        self.message = message
        self.fix = fix
    }
}

/// One displayed line, numbered from 1.
public struct YAMLLine: Identifiable, Sendable, Hashable {
    public var id: Int { number }
    public let number: Int
    public let text: String
    public let marker: YAMLMarker?
}

public enum YAMLLines {
    /// Splits `text` into numbered lines (`\n`, `\r\n` and `\r` end a line; a final line
    /// break does not add an empty line) and attaches `markers`, keyed by line number.
    public static func make(text: String, markers: [Int: YAMLMarker] = [:]) -> [YAMLLine] {
        // A Character of "\r\n" is one Character, so all three endings split once.
        var parts = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        if parts.last?.isEmpty == true { parts.removeLast() }
        return parts.enumerated().map {
            YAMLLine(
                number: $0.offset + 1, text: String($0.element), marker: markers[$0.offset + 1])
        }
    }

    /// Digits the line-number column must hold.
    public static func gutterDigits(lineCount: Int) -> Int { String(max(lineCount, 1)).count }

    /// What VoiceOver reads for a line.
    public static func spoken(_ line: YAMLLine) -> String {
        var text = "Line \(line.number)"
        if let marker = line.marker {
            text += ", error: \(marker.message)"
            if let fix = marker.fix { text += ". \(fix)" }
        }
        return text + ": " + (line.text.isEmpty ? "empty" : line.text)
    }
}

/// Mono text with line numbers and an inline error marker with message and fix per line.
/// Read-only in M0: no editing, no completion, no Save (those arrive in M6).
public struct YAMLView: View {
    let lines: [YAMLLine]

    // Spec is silent: width of one digit of the 12 pt mono face, and the gutter's padding.
    private let digitWidth = 7.3
    private let markerSymbol = "exclamationmark.triangle.fill"

    public init(text: String, markers: [Int: YAMLMarker] = [:]) {
        self.lines = YAMLLines.make(text: text, markers: markers)
    }

    public var body: some View {
        let gutter = Double(YAMLLines.gutterDigits(lineCount: lines.count)) * digitWidth
        ScrollView([.vertical, .horizontal]) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(lines) { line in
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.m) {
                            Text(String(line.number))
                                .foregroundStyle(
                                    line.marker == nil
                                        ? Color.av.textTertiary : Color.av.degraded
                                )
                                .frame(width: gutter, alignment: .trailing)
                            Text(line.text.isEmpty ? " " : line.text)
                                .foregroundStyle(Color.av.textPrimary)
                                .textSelection(.enabled)
                                .fixedSize()
                        }
                        if let marker = line.marker {
                            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                                Image(systemName: markerSymbol)
                                Text(markerText(marker))
                            }
                            .font(Font.av(Tokens.textStyle("caption")))
                            .foregroundStyle(Color.av.degraded)
                            .padding(.leading, gutter + Tokens.Spacing.m)
                            .padding(.bottom, ComponentMetrics.tightPadding)
                        }
                    }
                    .font(Font.av(Tokens.textStyle("mono")))
                    .padding(.horizontal, Tokens.Spacing.m)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        line.marker == nil
                            ? Color.clear
                            : Color.av.degraded.opacity(ComponentMetrics.tintOpacity)
                    )
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(YAMLLines.spoken(line))
                }
            }
            .padding(.vertical, Tokens.Spacing.s)
        }
        .background(Color.av.bgCard, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
    }

    private func markerText(_ marker: YAMLMarker) -> String {
        guard let fix = marker.fix else { return marker.message }
        return "\(marker.message) \(fix)"
    }
}

#Preview("YAMLView · Dark") {
    PreviewPanel(scheme: .dark) { YAMLViewGallery() }
}

#Preview("YAMLView · Light") {
    PreviewPanel(scheme: .light) { YAMLViewGallery() }
}

private struct YAMLViewGallery: View {
    var body: some View {
        YAMLView(
            text: "schema: 1\nnetwork:\n  mode: opn\n\nguest:\n  user: agent\n",
            markers: [
                3: YAMLMarker(
                    message: "Unknown value \"opn\".", fix: "Use allowlist or open.")
            ]
        )
        .frame(width: 480, height: 200)
    }
}
