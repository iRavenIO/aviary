import AppKit
import AviaryAppCore
import AviaryDesignSystem
import SwiftUI

/// The menu bar popover (spec 5.17, ruling S14): 400 pt wide on `bgPopover`. Header
/// "Aviary, n active", up to five active runs, then Open, Refresh, Settings and Quit.
///
/// Left out of spec 5.17 because the preview has no data for them: the "macOS 1/2" tag, recent
/// runs, the activity line, posture icons, "Review n changes", the image build footer.
struct MenuBarPopover: View {
    let model: AppModel
    var navigation: AppNavigation = AppNavigation()
    /// Closes the popover after an action.
    var dismiss: () -> Void = {}

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Color.av.separator)
            rows
            Divider().overlay(Color.av.separator)
            VStack(spacing: 0) {
                ForEach(actions) { action in
                    MenuBarActionRow(action: action)
                }
            }
            .padding(Tokens.Spacing.xs)
        }
        .frame(width: 400)
        .background(Color.av.bgPopover)
    }

    // Spec is silent: height of the rows area when no run is active.
    private static let emptyRowsHeight = 56.0
    private static let maxRows = 5

    private var header: some View {
        HStack(spacing: Tokens.Spacing.s) {
            Text("Aviary, \(model.activeRunCount) active")
                .font(Font.av(Tokens.textStyle("bodyStrong")))
                .foregroundStyle(Color.av.textPrimary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Tokens.Spacing.m)
        .padding(.vertical, Tokens.Spacing.m)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var rows: some View {
        let active = Array(model.activeRuns.prefix(Self.maxRows))
        if active.isEmpty {
            Text(emptyText)
                .font(Font.av(Tokens.textStyle("body")))
                .foregroundStyle(Color.av.textSecondary)
                .frame(maxWidth: .infinity, minHeight: Self.emptyRowsHeight)
        } else {
            VStack(spacing: 0) {
                ForEach(active, id: \.id) { run in
                    HStack(spacing: Tokens.Spacing.s) {
                        Circle().fill(Color.av.stateRunning).frame(width: 8, height: 8)
                        Text(
                            RunTitle.title(
                                agent: DashboardPage.agentName(run.agentId),
                                project: run.projectId)
                        )
                        .font(Font.av(Tokens.textStyle("body")))
                        .foregroundStyle(Color.av.textPrimary)
                        Spacer(minLength: 0)
                        Text(model.duration(of: run) ?? DashboardPage.stateWord(run.state))
                            .font(Font.av(Tokens.textStyle("caption")))
                            .foregroundStyle(Color.av.textSecondary)
                    }
                    .padding(.horizontal, Tokens.Spacing.m)
                    .frame(height: Tokens.RowHeight.sidebarActiveRun)
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(.vertical, Tokens.Spacing.xs)
        }
    }

    private var emptyText: String {
        if case .unreachable = model.service { return "The background service is not reachable." }
        return "No active runs"
    }

    fileprivate struct Action: Identifiable {
        let id: String
        let title: String
        let symbol: String
        let shortcut: KeyEquivalent
        let run: @MainActor () -> Void
    }

    // Titles and symbols from spec 5.17 and the table of spec 4.7 (Open, Refresh, Settings, Quit).
    private var actions: [Action] {
        [
            Action(id: "open", title: "Open Aviary", symbol: Self.symbol("Open"), shortcut: "o") {
                showWindow()
            },
            Action(
                id: "refresh", title: "Refresh", symbol: Self.symbol("Refresh"), shortcut: "r"
            ) {
                dismiss()
                Task { await model.refresh() }
            },
            Action(
                id: "settings", title: "Settings\u{2026}", symbol: Self.symbol("Settings"),
                shortcut: ","
            ) {
                navigation.page = .settings
                showWindow()
            },
            Action(id: "quit", title: "Quit Aviary", symbol: Self.symbol("Quit"), shortcut: "q") {
                NSApp.terminate(nil)
            },
        ]
    }

    private func showWindow() {
        dismiss()
        MainWindowOpener.shared.show()
    }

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

/// Which clicks on the menu bar item show the popover (ruling E73).
enum StatusClick {
    /// True for a right click, a two-finger click and a Control-click.
    static func opensPopover(type: NSEvent.EventType, modifiers: NSEvent.ModifierFlags) -> Bool {
        type == .rightMouseUp || (type == .leftMouseUp && modifiers.contains(.control))
    }
}
