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
            // The actions as pills, two to a line; "Open Aviary" is the main one.
            Grid(
                horizontalSpacing: Tokens.Spacing.s, verticalSpacing: Tokens.Spacing.s
            ) {
                ForEach(Array(stride(from: 0, to: actions.count, by: 2)), id: \.self) { start in
                    GridRow {
                        ForEach(actions[start..<min(start + 2, actions.count)]) { action in
                            MenuBarActionRow(action: action, primary: action.id == "open")
                        }
                    }
                }
            }
            .padding(Tokens.Spacing.m)
        }
        .frame(width: 400)
        .background(Color.av.bgPopover)
    }

    // Spec is silent: height of the rows area when no run is active.
    // Spec is silent: the side of the raven in the header.
    private static let ravenSide = 22.0
    private static let emptyRowsHeight = 56.0
    private static let maxRows = 5

    private var header: some View {
        HStack(spacing: Tokens.Spacing.s) {
            RavenMark().frame(width: Self.ravenSide, height: Self.ravenSide)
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
            VStack(spacing: Tokens.Spacing.xs) {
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
                    // A row card; it takes no click, so it does not light up. The card keeps
                    // the row height of an active run.
                    .rowCardFrame(interactive: false)
                    .background(
                        Color.av.bgRaised,
                        in: RoundedRectangle(cornerRadius: Tokens.Radius.row, style: .continuous)
                    )
                    .frame(height: Tokens.RowHeight.sidebarActiveRun)
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(.horizontal, Tokens.Spacing.s)
            .padding(.vertical, Tokens.Spacing.s)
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
    let primary: Bool

    var body: some View {
        let button = Button {
            action.run()
        } label: {
            HStack(spacing: Tokens.Spacing.s) {
                Image(systemName: action.symbol)
                    .frame(width: 18)
                Text(action.title)
                Spacer(minLength: 0)
                // The pill gives the colour, so the shortcut keeps 4.5 to 1 on either kind.
                Text("\u{2318}" + action.shortcut.character.uppercased())
                    .font(Font.av(Tokens.textStyle("caption")))
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .keyboardShortcut(action.shortcut, modifiers: .command)
        if primary {
            button.buttonStyle(.primaryPill)
        } else {
            button.buttonStyle(.secondaryPill)
        }
    }
}

/// Which clicks on the menu bar item show the popover (ruling E73).
enum StatusClick {
    /// True for a right click, a two-finger click and a Control-click.
    static func opensPopover(type: NSEvent.EventType, modifiers: NSEvent.ModifierFlags) -> Bool {
        type == .rightMouseUp || (type == .leftMouseUp && modifiers.contains(.control))
    }
}
