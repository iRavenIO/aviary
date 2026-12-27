import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftTerm
import SwiftUI

/// The sizes of the shell terminals' part.
enum ShellTerminalMetrics {
    /// The height of the bar between the agent's terminal and the part, which takes the drag.
    static let dividerHeight: CGFloat = Tokens.Spacing.s
    /// The drawn line in that bar.
    static let dividerLine: CGFloat = 1
    static let symbolSize: CGFloat = Tokens.SymbolSize.regular
    /// The place a click on the close mark has.
    static let closeSide: CGFloat = Tokens.Spacing.xl
    static let renameFieldWidth: CGFloat = 140
    /// One step of the divider for assistive technologies.
    static let shareStep = 0.05
}

/// The part below the agent's terminal: a tab row with one tab per shell, a "+" and
/// a close mark on each tab, and the selected shell's terminal. Everything works by clicks.
struct RunShellPanel: View {
    let shells: RunShells
    let run: RunSummary
    /// True in render tests: each shell shows its kept text in place of a live terminal.
    let preview: Bool
    /// The note after a shell's program set the clipboard.
    @State private var clipboardNote = TerminalClipboardNote()

    private var list: [RunShells.Shell] { shells.shells(of: run.id) }
    private var selected: RunShells.Shell? {
        let id = shells.selected(in: run.id)
        return list.first { $0.id == id }
    }

    /// The docked bottom panel of the run page: its tabs on the page's ground, and the shell's
    /// terminal in the same frame as the agent's.
    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            tabRow
                .padding(.top, Tokens.Spacing.xs)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .terminalCard()
        }
    }

    private var tabRow: some View {
        HStack(spacing: Tokens.Spacing.s) {
            // Tabs that have no room go into a menu; the row never scrolls.
            ViewThatFits(in: .horizontal) {
                ForEach(Array(stride(from: list.count, to: 0, by: -1)), id: \.self) { room in
                    let shown = Self.shown(list, room: room, keeps: keptTab)
                    tabs(shown, rest: list.filter { !shown.contains($0) })
                }
            }
            IconButton(symbol: "plus", label: "Open a new shell") {
                shells.addShell(runId: run.id)
            }
            .disabled(!canOpen)
            Spacer(minLength: 0)
            // The toggle moves up with the panel: it sits at the panel's top edge, right end.
            ShellBottomToggle(shells: shells, run: run)
        }
    }

    /// The tab that always has a place: the one being renamed, else the chosen one.
    private var keptTab: Int? { shells.renaming(in: run.id) ?? selected?.id }

    /// The first tabs that have `room`, and always the one with the id `keeps`.
    static func shown(_ list: [RunShells.Shell], room: Int, keeps: Int?) -> [RunShells.Shell] {
        let first = Array(list.prefix(room))
        guard let kept = list.first(where: { $0.id == keeps }), !first.contains(kept) else {
            return first
        }
        return first.dropLast() + [kept]
    }

    private var canOpen: Bool { run.state == .running && shells.hasClient }

    private func tabs(_ shown: [RunShells.Shell], rest: [RunShells.Shell]) -> some View {
        HStack(spacing: Tokens.Spacing.s) {
            ForEach(shown) { shell in
                ShellTab(
                    shells: shells, runId: run.id, shell: shell,
                    isSelected: shell.id == selected?.id,
                    isRenaming: shells.renaming(in: run.id) == shell.id)
            }
            if !rest.isEmpty {
                Menu {
                    ForEach(rest) { shell in
                        Button(shell.spokenName) { shells.select(shell.id, runId: run.id) }
                    }
                } label: {
                    HStack(spacing: Tokens.Spacing.xs) {
                        Text("\(rest.count) more")
                        Image(systemName: "chevron.down").accessibilityHidden(true)
                    }
                }
                .menuStyle(.button)
                .buttonStyle(.secondaryPill)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Other shells")
                .accessibilityLabel("Other shells, \(rest.count)")
            }
        }
    }

    @ViewBuilder private var content: some View {
        if let shell = selected {
            switch shell.state {
            case .failed(let text):
                note(
                    Tokens.Icons.State.failed.symbol, Color.av.degraded, text,
                    button: "Try a new shell"
                )
                .terminalGround(roundTop: true, roundBottom: true)
            case .opening, .open, .ended:
                VStack(alignment: .leading, spacing: 0) {
                    screen(shell)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .terminalGround(roundTop: true, roundBottom: shell.state != .ended)
                    if shell.state == .ended {
                        Rectangle().fill(Color.av.separator)
                            .frame(height: ShellTerminalMetrics.dividerLine)
                        HStack(spacing: Tokens.Spacing.s) {
                            Image(systemName: "stop.circle").accessibilityHidden(true)
                            Text(RunShells.endedLine)
                        }
                        .avStyle("body")
                        .foregroundStyle(Color.av.textPrimary)
                        .padding(.horizontal, Tokens.Spacing.m)
                        .padding(.vertical, Tokens.Spacing.s)
                    }
                }
            }
        } else {
            TabEmptyState(
                symbol: Tokens.Icons.Thing.terminal.symbol, title: "No shell is open",
                line: "A shell runs commands of your own beside the agent.",
                actionTitle: canOpen ? "Open a shell" : nil
            ) { shells.addShell(runId: run.id) }
            .terminalGround(roundTop: true, roundBottom: true)
        }
    }

    /// What stands in the place of a terminal: why there is none, and the button for one.
    private func note(_ symbol: String, _ tone: SwiftUI.Color, _ text: String, button: String)
        -> some View
    {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                Image(systemName: symbol).foregroundStyle(tone).accessibilityHidden(true)
                Text(verbatim: text)
                    .foregroundStyle(Color.av.textPrimary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .avStyle("body")
            Button(button) { shells.addShell(runId: run.id) }
                .buttonStyle(.secondaryPill)
                .disabled(!canOpen)
        }
        .padding(Tokens.Spacing.m)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private func screen(_ shell: RunShells.Shell) -> some View {
        if preview {
            Text(shells.screenText(of: shell.id))
                .font(.system(size: TerminalLook.fontSize, design: .monospaced))
                .foregroundStyle(Color.av.textPrimary)
                .padding(Tokens.Spacing.m)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                ShellTerminalScreen(shells: shells, shellId: shell.id, note: clipboardNote)
                    .id(shell.id)
                if let note = clipboardNote.text {
                    Text(note)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                }
            }
            // The same inset as the agent's terminal in the card.
            .padding(.horizontal, Tokens.Spacing.s)
            .padding(.vertical, Tokens.Spacing.xs)
        }
    }
}

extension RunShells.Shell {
    /// What stands beside the name when the shell is not simply open.
    fileprivate var stateSign: (symbol: String, word: String)? {
        switch state {
        case .opening: ("circle.dotted", "opening")
        case .open: nil
        case .ended: ("stop.circle", "shell ended")
        case .failed: (Tokens.Icons.State.failed.symbol, "could not open")
        }
    }

    fileprivate var spokenName: String { stateSign.map { "\(name), \($0.word)" } ?? name }
}

/// One tab: its name, which a click selects and a double click renames, and a close mark.
private struct ShellTab: View {
    let shells: RunShells
    let runId: String
    let shell: RunShells.Shell
    let isSelected: Bool
    let isRenaming: Bool
    @FocusState private var focused: Bool
    @Environment(\.avStaticLayout) private var staticLayout
    @State private var hovered = false

    private var chipFill: SwiftUI.Color {
        if isSelected { return Color.av.chosen }
        return hovered ? Color.av.quietHover : Color.clear
    }

    private var ink: SwiftUI.Color { isSelected ? Color.av.textPrimary : Color.av.textSecondary }

    var body: some View {
        HStack(spacing: Tokens.Spacing.xs) {
            if isRenaming {
                renameField
            } else {
                Button {
                    shells.select(shell.id, runId: runId)
                } label: {
                    HStack(spacing: Tokens.Spacing.xs) {
                        if let sign = shell.stateSign {
                            Image(systemName: sign.symbol)
                                .font(.av(symbol: ShellTerminalMetrics.symbolSize))
                        }
                        Text(verbatim: shell.name)
                            .avStyle(isSelected ? "bodyStrong" : "body")
                            .lineLimit(1)
                    }
                    .foregroundStyle(ink)
                    .frame(minHeight: Tokens.Control.height)
                    .contentShape(Rectangle())
                }
                .buttonStyle(BareButtonStyle())
                .simultaneousGesture(
                    TapGesture(count: 2).onEnded { shells.beginRename(shell.id, runId: runId) }
                )
                .help("Show \(shell.spokenName). Double click to rename it.")
                .accessibilityLabel(shell.spokenName)
                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction(named: "Rename") {
                    shells.beginRename(shell.id, runId: runId)
                }
            }
            Button {
                shells.close(shell.id, runId: runId)
            } label: {
                Image(systemName: "xmark")
                    .font(.av(symbol: ShellTerminalMetrics.symbolSize))
                    .foregroundStyle(ink)
                    .frame(
                        width: ShellTerminalMetrics.closeSide,
                        height: ShellTerminalMetrics.closeSide
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(BareButtonStyle())
            .help("Close \(shell.name) and end its shell")
            .accessibilityLabel("Close \(shell.name)")
        }
        .padding(.leading, Tokens.Spacing.m)
        .padding(.trailing, Tokens.Spacing.xs)
        .frame(minHeight: Tokens.Control.height)
        .background(chipFill, in: Capsule())
        .onHover { hovered = $0 }
        .contextMenu {
            Button("Rename") { shells.beginRename(shell.id, runId: runId) }
            Button("Close") { shells.close(shell.id, runId: runId) }
        }
    }

    @ViewBuilder private var renameField: some View {
        if staticLayout {
            // A text field draws nothing in a picture: the render shows the typed name.
            // The field has the focus while it is open, so the picture shows the focus ring.
            Text(shells.renameDraft(in: runId))
                .avStyle("body")
                .foregroundStyle(Color.av.textPrimary)
                .padding(.horizontal, Tokens.Spacing.s)
                .frame(width: ShellTerminalMetrics.renameFieldWidth, alignment: .leading)
                .fieldFrame(focused: true)
        } else {
            TextField(
                "Name",
                text: Binding(
                    get: { shells.renameDraft(in: runId) },
                    set: { shells.setRenameDraft($0, runId: runId) })
            )
            .textFieldStyle(.plain)
            .avStyle("body")
            .padding(.horizontal, Tokens.Spacing.s)
            .frame(width: ShellTerminalMetrics.renameFieldWidth)
            .fieldFrame(focused: focused)
            .focused($focused)
            .onSubmit { shells.commitRename(runId: runId) }
            .onExitCommand { shells.cancelRename(runId: runId) }
            .onAppear { focused = true }
            // Leaving the field without Return keeps the old name.
            .onChange(of: focused) { was, now in
                if was && !now { shells.cancelRename(runId: runId) }
            }
            .help("Type a name of 1 to 40 characters. Return keeps it, Escape leaves it.")
            .accessibilityLabel("New name for \(shell.name)")
        }
    }
}

/// A button inside a tab, with no ground of its own: only its focus ring.
private struct BareButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Drawing(label: configuration.label)
    }

    private struct Drawing<Label: View>: View {
        let label: Label
        @Environment(\.isFocused) private var focused

        var body: some View {
            label
                // Inside the tab, so the ring does not lie over the tab beside it.
                .cardFocusRing(focused, radius: Tokens.Radius.capsule, inside: true)
                .focusEffectDisabled()
        }
    }
}

/// The bar between the agent's terminal and the part. A drag moves it between a fifth and four
/// fifths of the height.
struct ShellPartDivider: View {
    let shells: RunShells
    let runId: String
    /// The height the two terminals share.
    let available: CGFloat
    @State private var startShare: Double?
    @FocusState private var focused: Bool

    private func move(_ step: Double) {
        shells.setShare(shells.share(of: runId) + step, runId: runId)
    }

    var body: some View {
        Rectangle()
            .fill(focused ? Color.av.focusRing : Color.av.separator)
            .frame(height: focused ? RowFocus.width : ShellTerminalMetrics.dividerLine)
            .frame(maxWidth: .infinity)
            .frame(height: ShellTerminalMetrics.dividerHeight)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        guard available > 0 else { return }
                        let start = startShare ?? shells.share(of: runId)
                        startShare = start
                        shells.setShare(
                            start - Double(value.translation.height / available), runId: runId)
                    }
                    .onEnded { _ in startShare = nil }
            )
            // With the keyboard: the up and down arrows.
            .focusable(interactions: .activate)
            .focused($focused)
            .focusEffectDisabled()
            .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                move((press.key == .upArrow ? 1 : -1) * ShellTerminalMetrics.shareStep)
                return .handled
            }
            .help("Drag to change the height of the shell terminals")
            .accessibilityElement()
            .accessibilityLabel("Height of the shell terminals")
            .accessibilityValue("\(Int((shells.share(of: runId) * 100).rounded())) percent")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: move(ShellTerminalMetrics.shareStep)
                case .decrement: move(-ShellTerminalMetrics.shareStep)
                @unknown default: break
                }
            }
    }
}

/// A shell's SwiftTerm view. It shows the output kept so far, then the new output, and sends
/// the keys and the screen size. No file drop and no file paste here: those go to
/// the agent's terminal. It shares the agent's view class, so Option-drag selects and the wheel
/// scrolls the same way. The shell's OSC 52 sets pass the same guard and the
/// same kind of gate as the agent's terminal: one write per click that went to the program.
struct ShellTerminalScreen: NSViewRepresentable {
    let shells: RunShells
    let shellId: Int
    let note: TerminalClipboardNote

    func makeCoordinator() -> Coordinator { Coordinator(shells: shells, shellId: shellId) }

    func makeNSView(context: Context) -> FileTerminalView {
        let view = FileTerminalView(frame: .zero)
        view.terminalDelegate = context.coordinator
        view.font = NSFont.monospacedSystemFont(ofSize: TerminalLook.fontSize, weight: .regular)
        TerminalLook.apply(to: view)
        let gate = TerminalClipboardGate(pasteboard: NSPasteboard.general)
        gate.onWrite = { [weak note] count in note?.show(characters: count) }
        view.clipboardGate = gate
        let coordinator = context.coordinator
        Task { @MainActor [weak view] in
            guard let view else { return }
            coordinator.connect(view)
        }
        return view
    }

    func updateNSView(_ view: FileTerminalView, context: Context) {}

    static func dismantleNSView(_ view: FileTerminalView, coordinator: Coordinator) {
        view.terminalDelegate = nil
        view.clipboardGate = nil
        view.stopEvents()
        coordinator.disconnect()
    }

    /// The view's delegate. As for the agent's terminal, everything the guest could ask of the
    /// Mac is refused, and a title never names the tab.
    @MainActor final class Coordinator: NSObject, @preconcurrency TerminalViewDelegate {
        private let shells: RunShells
        private let shellId: Int
        private var token: UUID?
        private var dismantled = false

        init(shells: RunShells, shellId: Int) {
            self.shells = shells
            self.shellId = shellId
        }

        func connect(_ view: FileTerminalView) {
            guard !dismantled, token == nil else { return }
            token = shells.connectScreen(
                shellId,
                onOutput: { [weak view] data in view?.feed(byteArray: [UInt8](data)[...]) },
                onClipboard: { [weak view] text in view?.clipboardGate?.offer(text) })
        }

        func disconnect() {
            dismantled = true
            if let token { shells.disconnectScreen(shellId, token: token) }
            token = nil
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            shells.resize(shellId, cols: newCols, rows: newRows)
        }

        // The guest may not name the tab or the window.
        func setTerminalTitle(source: TerminalView, title: String) {}

        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            shells.send(Array(data), to: shellId)
        }

        func scrolled(source: TerminalView, position: Double) {}

        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}

        func bell(source: TerminalView) {}

        func clipboardCopy(source: TerminalView, content: Data) {}

        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}

        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}
