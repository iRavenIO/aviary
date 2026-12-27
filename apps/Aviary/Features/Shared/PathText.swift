import AppKit
import AviaryAppCore
import AviaryDesignSystem
import SwiftUI

/// A path in one line: `~` for the home folder, cut in the middle where there is no room. The help
/// has all of it, and so has the menu with "Copy the path", also for VoiceOver.
struct PathText: View {
    let path: String
    var home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    var token = "textSecondary"

    var body: some View {
        Text(verbatim: Formatting.tildePath(path, home: home))
            .avStyle("mono")
            .foregroundStyle(Color.av.named(token))
            .lineLimit(1)
            .truncationMode(.middle)
            .help(path)
            .contextMenu { Button("Copy the path") { copy() } }
            .accessibilityLabel(path)
            .accessibilityAction(named: "Copy the path") { copy() }
    }

    private func copy() {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(path, forType: .string)
    }
}

/// One fact of a card with a view as its value, as high as a line of `KeyValueTable`.
struct FactRow<Value: View>: View {
    let key: String
    @ViewBuilder let value: Value

    var body: some View {
        HStack(spacing: Tokens.Spacing.l) {
            Text(key)
                .avStyle("body")
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize()
            Spacer(minLength: 0)
            value
        }
        .frame(minHeight: Tokens.Control.height)
        .accessibilityElement(children: .combine)
    }
}

/// Sizes of the pages of Settings.
enum SettingsLayout {
    /// One column of cards, no wider than this, so a name and its switch or
    /// button stay near each other.
    static let columnWidth = 720.0
}
