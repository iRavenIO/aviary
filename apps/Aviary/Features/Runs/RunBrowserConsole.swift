import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The console drawer of the Browser tab. It takes the place of the terminal drawer, which
/// shows only on the Terminal tab. Every row comes from the page and is shown as plain text.
struct RunBrowserConsoleDrawer: View {
    @Bindable var model: RunBrowserModel
    /// The page's height; the open drawer takes a share of it.
    let available: CGFloat
    @Environment(\.browserWords) private var words

    // The share of the page's height the open console takes.
    static let share = 0.3

    var body: some View {
        VStack(spacing: 0) {
            if model.consoleShown {
                Divider().overlay(Color.av.separator)
            }
            header
            if model.consoleShown {
                list
                    .frame(height: available * Self.share)
                    .background(Color.av.well)
            }
        }
    }

    private var header: some View {
        HStack(spacing: Tokens.Spacing.s) {
            if model.consoleShown {
                Text(verbatim: words(RunBrowserText.consoleTitle))
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: "\(model.shownConsole.count)")
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .accessibilityLabel("\(model.shownConsole.count) messages")
                SettingsMenu("Console level", picker: levels) {
                    Text(verbatim: words(model.consoleFilter.title)).avStyle("body")
                }
                .help("Show one level of the console")
            }
            Spacer(minLength: 0)
            IconButton(
                symbol: "rectangle.bottomthird.inset.filled",
                label: model.consoleShown ? "Hide the console" : "Show the console",
                kind: .quiet, selected: model.consoleShown
            ) { model.consoleShown.toggle() }
        }
        .padding(.horizontal, Tokens.Spacing.s)
        .padding(.vertical, model.consoleShown ? Tokens.Spacing.xs : 0)
        .frame(minHeight: ShellPanelMetrics.barHeight)
    }

    private var levels: SettingsPicker {
        SettingsPicker(
            options: RunBrowserConsoleFilter.allCases.map { (id: $0.rawValue, title: $0.title) },
            selection: model.consoleFilter.rawValue
        ) { model.consoleFilter = RunBrowserConsoleFilter(rawValue: $0) ?? .all }
    }

    // The line when the level filter hides every row.
    static let noneAtLevel = "No messages at this level."

    @ViewBuilder private var list: some View {
        let rows = model.shownConsole
        if rows.isEmpty {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                Text(
                    verbatim: words(
                        model.console.isEmpty ? RunBrowserText.consoleEmpty : Self.noneAtLevel)
                )
                .avStyle("body")
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                if !model.console.isEmpty {
                    Button(words("Show all levels")) { model.consoleFilter = .all }
                        .buttonStyle(.secondaryPill)
                }
            }
            .padding(Tokens.Spacing.m)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                        ForEach(rows, id: \.seq) { row in
                            ConsoleRowView(row: row).id(row.seq)
                        }
                    }
                    .padding(Tokens.Spacing.s)
                }
                .onChange(of: rows.last?.seq) { _, last in
                    if let last { proxy.scrollTo(last, anchor: .bottom) }
                }
                .onAppear {
                    if let last = rows.last?.seq { proxy.scrollTo(last, anchor: .bottom) }
                }
            }
        }
    }
}

/// How a console level looks: the word, the symbol and the colours. Colour is never the only
/// signal: the level word shows too.
enum ConsoleLook {
    static func word(_ level: String) -> String {
        switch level {
        case "warning", "warn": "warn"
        case "error": "error"
        case "info": "info"
        case "debug": "debug"
        default: "log"
        }
    }

    static func isError(_ level: String) -> Bool { level == "error" }
    static func isWarning(_ level: String) -> Bool { level == "warning" || level == "warn" }

    /// Text colours that pass WCAG AA on the drawer's background in both schemes.
    static func textColor(_ level: String) -> Color {
        isError(level) ? Color.av.errorWord : Color.av.textPrimary
    }

    static func marker(_ level: String) -> Color {
        if isError(level) { return Color.av.errorWord }
        if isWarning(level) { return Color.av.relaxed }
        return Color.av.textTertiary
    }

    static func symbol(_ level: String) -> String {
        if isError(level) { return Tokens.Icons.State.failed.symbol }
        if isWarning(level) { return Tokens.Icons.State.warning.symbol }
        return level == "info" ? "info.circle" : "text.alignleft"
    }
}

private struct ConsoleRowView: View {
    let row: BrowserConsoleRow

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
            Image(systemName: ConsoleLook.symbol(row.level))
                .font(Font.av(symbol: Tokens.SymbolSize.small))
                .foregroundStyle(ConsoleLook.marker(row.level))
                .frame(width: Tokens.SymbolSize.large)
                .accessibilityHidden(true)
            Text(verbatim: ConsoleLook.word(row.level))
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize()
                .frame(minWidth: 40, alignment: .leading)
            Text(verbatim: row.text)
                .avStyle("mono")
                .foregroundStyle(ConsoleLook.textColor(row.level))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if !row.url.isEmpty {
                let place = row.line > 0 ? "\(row.url):\(row.line)" : row.url
                Text(verbatim: place)
                    .avStyle("mono")
                    .help(place)
                    .foregroundStyle(Color.av.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .frame(maxWidth: 180, alignment: .trailing)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
