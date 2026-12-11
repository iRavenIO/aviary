import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftTerm
import SwiftUI

/// The sizes of the shell terminals' part (ruling J3).
enum ShellTerminalMetrics {
    /// The height of the bar between the agent's terminal and the part, which takes the drag.
    static let dividerHeight: CGFloat = 12
    /// The drawn line in that bar.
    static let dividerLine: CGFloat = 1
    static let closeSymbolSize: CGFloat = 9
    static let renameFieldWidth: CGFloat = 140
    /// One step of the divider for assistive technologies.
    static let shareStep = 0.05
}

/// The part below the agent's terminal (ruling J3): a tab row with one tab per shell, a "+" and
/// a close mark on each tab, and the selected shell's terminal. Everything works by clicks.
struct RunShellPanel: View {
    let shells: RunShells
    let run: RunSummary
    /// True in render tests: each shell shows its kept text in place of a live terminal.
    let preview: Bool
    /// The note after a shell's program set the clipboard (ruling L9).
    @State private var clipboardNote = TerminalClipboardNote()

    private var list: [RunShells.Shell] { shells.shells(of: run.id) }
    private var selected: RunShells.Shell? {
        let id = shells.selected(in: run.id)
        return list.first { $0.id == id }
    }

    /// The docked bottom panel of the run page: its own raised background, like the side panels.
    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            tabRow
                .padding(.horizontal, Tokens.Spacing.s)
                .padding(.top, Tokens.Spacing.xs)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .background(Color.av.bgRaised.opacity(TerminalLook.backgroundOpacity))
    }

    private var tabRow: some View {
        HStack(spacing: Tokens.Spacing.s) {
            AvScroll(.horizontal, showsIndicators: false) {
                HStack(spacing: Tokens.Spacing.xs) {
                    ForEach(list) { shell in
                        ShellTab(
                            shells: shells, runId: run.id, shell: shell,
                            isSelected: shell.id == selected?.id,
                            isRenaming: shells.renaming(in: run.id) == shell.id)
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Button {
                shells.addShell(runId: run.id)
            } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(.chip(selected: false))
            .disabled(run.state != .running || !shells.hasClient)
            .help("Open a new shell")
            .accessibilityLabel("Open a new shell")
            Spacer(minLength: 0)
            // The toggle moves up with the panel: it sits at the panel's top edge, right end.
            ShellBottomToggle(shells: shells, run: run)
        }
    }

    @ViewBuilder private var content: some View {
        if let shell = selected {
            switch shell.state {
            case .failed(let text):
                Text(text)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                    .textSelection(.enabled)
                    .padding(Tokens.Spacing.m)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            case .opening, .open, .ended:
                VStack(alignment: .leading, spacing: 0) {
                    screen(shell)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if shell.state == .ended {
                        Text(RunShells.endedLine)
                            .avStyle("caption")
                            .foregroundStyle(Color.av.textSecondary)
                            .padding(Tokens.Spacing.s)
                    }
                }
            }
        } else {
            Text("No shell is open. Click + to open one.")
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .padding(Tokens.Spacing.m)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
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
    @State private var closeHovered = false

    private var chipFill: SwiftUI.Color {
        if isSelected { return Color.av.accentSelected }
        return hovered ? Color.av.rowHover : Color.clear
    }

    private var stateText: String? {
        switch shell.state {
        case .opening: "opening"
        case .open: nil
        case .ended: "shell ended"
        case .failed: "could not open"
        }
    }

    /// The selected tab reads in the primary colour, as in `PillTabBar`; a shell that is gone
    /// is dimmer in the others.
    private var nameColor: SwiftUI.Color {
        if isSelected { return Color.av.textPrimary }
        switch shell.state {
        case .opening, .open: return Color.av.textSecondary
        case .ended, .failed: return Color.av.textTertiary
        }
    }

    var body: some View {
        HStack(spacing: Tokens.Spacing.xs) {
            if isRenaming {
                renameField
            } else {
                Button {
                    shells.select(shell.id, runId: runId)
                } label: {
                    Text(shell.name)
                        .avStyle("body")
                        .foregroundStyle(nameColor)
                        .lineLimit(1)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .simultaneousGesture(
                    TapGesture(count: 2).onEnded { shells.beginRename(shell.id, runId: runId) }
                )
                .help("Show \(shell.name). Double click to rename it.")
                .accessibilityLabel(
                    stateText.map { "\(shell.name), \($0)" } ?? shell.name
                )
                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction(named: "Rename") {
                    shells.beginRename(shell.id, runId: runId)
                }
            }
            Button {
                shells.close(shell.id, runId: runId)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: ShellTerminalMetrics.closeSymbolSize, weight: .semibold))
                    .foregroundStyle(isSelected ? Color.av.textPrimary : Color.av.textSecondary)
                    .padding(Tokens.Spacing.xs)
                    .background(closeHovered ? Color.av.rowHover : Color.clear, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .onHover { closeHovered = $0 }
            .help("Close \(shell.name) and end its shell")
            .accessibilityLabel("Close \(shell.name)")
        }
        .padding(.leading, Tokens.Spacing.m)
        .padding(.trailing, Tokens.Spacing.xs)
        .padding(.vertical, Tokens.Spacing.xs)
        // A chip (design refresh plan, section 3.4): the selected fill, a quiet light under
        // the pointer, otherwise only a hairline.
        .background(chipFill, in: Capsule())
        .overlay(
            Capsule().strokeBorder(
                isSelected ? Color.clear : Color.av.separator, lineWidth: PageLayout.cardBorder)
        )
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
                .padding(.vertical, Tokens.Spacing.xs / 2)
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
            .padding(.vertical, Tokens.Spacing.xs / 2)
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

/// The bar between the agent's terminal and the part. A drag moves it between a fifth and four
/// fifths of the height.
struct ShellPartDivider: View {
    let shells: RunShells
    let runId: String
    /// The height the two terminals share.
    let available: CGFloat
    @State private var startShare: Double?

    var body: some View {
        Rectangle()
            .fill(Color.av.separator)
            .frame(height: ShellTerminalMetrics.dividerLine)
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
            .help("Drag to change the height of the shell terminals")
            .accessibilityElement()
            .accessibilityLabel("Height of the shell terminals")
            .accessibilityValue("\(Int((shells.share(of: runId) * 100).rounded())) percent")
            .accessibilityAdjustableAction { direction in
                let share = shells.share(of: runId)
                switch direction {
                case .increment:
                    shells.setShare(share + ShellTerminalMetrics.shareStep, runId: runId)
                case .decrement:
                    shells.setShare(share - ShellTerminalMetrics.shareStep, runId: runId)
                @unknown default: break
                }
            }
    }
}

/// A shell's SwiftTerm view. It shows the output kept so far, then the new output, and sends
/// the keys and the screen size. No file drop and no file paste here (ruling J3): those go to
/// the agent's terminal. It shares the agent's view class, so Option-drag selects and the wheel
/// scrolls the same way (rulings L9, L10). The shell's OSC 52 sets pass the same guard and the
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
        context.coordinator.applyLook(to: view, scheme: context.environment.colorScheme)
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

    func updateNSView(_ view: FileTerminalView, context: Context) {
        context.coordinator.applyLook(to: view, scheme: context.environment.colorScheme)
    }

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
        private var appliedScheme: ColorScheme?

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

        func applyLook(to view: TerminalView, scheme: ColorScheme) {
            guard appliedScheme != scheme else { return }
            appliedScheme = scheme
            TerminalLook.apply(to: view, scheme: scheme)
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            shells.resize(shellId, cols: newCols, rows: newRows)
        }

        // The guest may not name the tab or the window (ruling J3).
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
