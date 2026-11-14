import AppKit
import AviaryDesignSystem
import SwiftUI

/// The menu bar popover of spec 5.17, static in M0: no daemon, no file access. It is 400 pt
/// wide on `bgPopover`. Header "Aviary", the shared separator, "0 active"; an empty rows area;
/// four actions with shortcuts. Quit closes the app only.
///
/// Left out of spec 5.17 because they need runs, builds or screens the first version does not
/// have: the "macOS 1/2" tag (no macOS image), run rows with status square, activity line,
/// posture icons and duration, "Review 12 changes", the running image build footer line, and
/// opening the main window on a run.
struct MenuBarPopover: View {
    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Color.av.separator)
            // Rows area: active runs first, then up to three recent ones. Empty in M0.
            Color.clear.frame(height: Self.rowsAreaHeight)
            Divider().overlay(Color.av.separator)
            VStack(spacing: 0) {
                ForEach(Self.actions) { action in
                    MenuBarActionRow(action: action)
                }
            }
            .padding(Tokens.Spacing.xs)
        }
        .frame(width: 400)
        .background(Color.av.bgPopover)
    }

    // Spec is silent: height of the empty rows area.
    private static let rowsAreaHeight = 56.0

    private var header: some View {
        HStack(spacing: Tokens.Spacing.s) {
            Text(RunTitle.title(agent: "Aviary", project: "0 active"))
                .font(Font.av(Tokens.textStyle("bodyStrong")))
                .foregroundStyle(Color.av.textPrimary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Tokens.Spacing.m)
        .padding(.vertical, Tokens.Spacing.m)
        .accessibilityElement(children: .combine)
    }

    fileprivate struct Action: Identifiable {
        let id: String
        let title: String
        let symbol: String
        let shortcut: KeyEquivalent
        let run: @MainActor () -> Void
    }

    // Titles and symbols from spec 5.17 and the table of spec 4.7 (Open, Refresh, Settings, Quit).
    fileprivate static let actions: [Action] = [
        Action(id: "open", title: "Open Aviary", symbol: symbol("Open"), shortcut: "o") {
            NSApp.activate(ignoringOtherApps: true)
        },
        // Nothing to refresh in M0: there is no daemon to ask.
        Action(id: "refresh", title: "Refresh", symbol: symbol("Refresh"), shortcut: "r") {},
        Action(id: "settings", title: "Settings\u{2026}", symbol: symbol("Settings"), shortcut: ",")
        {
            NSApp.activate(ignoringOtherApps: true)
        },
        Action(id: "quit", title: "Quit Aviary", symbol: symbol("Quit"), shortcut: "q") {
            NSApp.terminate(nil)
        },
    ]

    private static func symbol(_ item: String) -> String {
        Tokens.Icons.menuBarActions.first { $0.item == item }?.symbol ?? "questionmark"
    }
}

private struct MenuBarActionRow: View {
    let action: MenuBarPopover.Action
    @State private var hovered = false

    var body: some View {
        Button {
            action.run()
        } label: {
            HStack(spacing: Tokens.Spacing.s) {
                Image(systemName: action.symbol)
                    .frame(width: 18)
                    .foregroundStyle(Color.av.textSecondary)
                Text(action.title)
                    .font(Font.av(Tokens.textStyle("body")))
                    .foregroundStyle(Color.av.textPrimary)
                Spacer(minLength: 0)
                Text("\u{2318}" + action.shortcut.character.uppercased())
                    .font(Font.av(Tokens.textStyle("caption")))
                    .foregroundStyle(Color.av.textTertiary)
            }
            .padding(.horizontal, Tokens.Spacing.s)
            .frame(height: Tokens.RowHeight.sidebarItem)
            .background(
                hovered ? Color.av.accentMuted : Color.clear,
                in: RoundedRectangle(cornerRadius: Tokens.Radius.pill)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(action.shortcut, modifiers: .command)
        .onHover { hovered = $0 }
    }
}
