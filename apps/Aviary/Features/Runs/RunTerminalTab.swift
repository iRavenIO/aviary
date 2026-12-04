import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftTerm
import SwiftUI

/// The Terminal tab (rulings E75, E79): the run's terminal in a SwiftTerm view, with Play, Stop
/// and Pause. The guest's output is untrusted: `TerminalLink` removes its control strings, and the
/// delegate below refuses the clipboard, links, titles and the working directory again.
struct RunTerminalTab: View {
    let run: RunSummary
    /// For tests: a fixed text in place of the live terminal, which an image renderer cannot draw.
    let preview: String?
    @State private var model: RunTerminalModel
    /// A new value builds a new terminal view, so a second attach starts on an empty screen.
    @State private var generation = 0
    @State private var confirmingStop = false
    /// Resumes the ended run (ruling E81); nil when the page cannot. The page opens the new run
    /// and shows a refusal.
    let onResume: (() -> Void)?
    /// Files dropped or pasted into the run (ruling I3); nil with no daemon.
    let fileDrop: RunFileDrop?
    /// The shell terminals below the agent's (ruling J3); nil with no daemon.
    let shells: RunShells?

    init(
        run: RunSummary, client: (any TerminalClient)?, preview: String? = nil,
        onResume: (() -> Void)? = nil, fileDrop: RunFileDrop? = nil, shells: RunShells? = nil
    ) {
        self.run = run
        self.preview = preview
        self.onResume = onResume
        self.fileDrop = fileDrop
        self.shells = shells
        self._model = State(initialValue: RunTerminalModel(runId: run.id, client: client))
    }

    private var attached: Bool { model.phase == .attached || model.phase == .connecting }

    /// Play attaches to a live run and resumes an ended one (ruling E79).
    private var playEnabled: Bool {
        if TerminalToolbar.playResumes(run.state) { return onResume != nil }
        return TerminalToolbar.playEnabled(run.state, attached: attached) && model.hasDaemon
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            toolbar
            terminals
            if let note = statusText {
                Text(note)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
            }
        }
        .padding(.bottom, Tokens.Spacing.l)
        .alert("Stop this run?", isPresented: $confirmingStop) {
            Button("Stop", role: .destructive) { Task { await model.stop() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(AppModel.stopConfirmation)
        }
        .onDisappear { model.detach() }
        // A run that ended closes its shell terminals (ruling J3).
        .onChange(of: run.state) { shells?.update(runId: run.id, state: run.state) }
    }

    /// The shell terminals' part shows for a Running run whose part the person opened.
    private var shellPartShown: Bool {
        guard let shells else { return false }
        return run.state == .running && shells.isShown(run.id)
    }

    /// The agent's terminal, and below it the shell terminals' part when it is open (ruling
    /// J3). The agent's terminal keeps its place in the view tree, so opening the part never
    /// makes it again.
    private var terminals: some View {
        GeometryReader { geometry in
            let total = geometry.size.height
            let available = max(0, total - ShellTerminalMetrics.dividerHeight)
            let partHeight =
                shellPartShown
                ? available * (shells?.share(of: run.id) ?? RunShells.defaultShare)
                : 0
            VStack(spacing: 0) {
                screen
                    .frame(maxWidth: .infinity)
                    .frame(height: shellPartShown ? available - partHeight : total)
                    .background(Color.av.bgRaised.opacity(TerminalLook.backgroundOpacity))
                    .clipShape(RoundedRectangle(cornerRadius: Tokens.Radius.iconButton))
                if shellPartShown, let shells {
                    ShellPartDivider(shells: shells, runId: run.id, available: available)
                    RunShellPanel(shells: shells, run: run, preview: preview != nil)
                        .frame(height: partHeight)
                }
            }
        }
    }

    /// The toggle of the shell terminals' part (ruling J3), after Pause.
    @ViewBuilder private var shellToggle: some View {
        let shown = shells?.isShown(run.id) ?? false
        IconButton(
            symbol: shown ? "rectangle.split.1x2.fill" : "rectangle.split.1x2",
            label: "Shell terminals"
        ) {
            shells?.toggle(runId: run.id, state: run.state)
        }
        .disabled(run.state != .running || shells?.hasClient != true)
        .help("Shell terminals")
        .accessibilityValue(shown && run.state == .running ? "Shown" : "Hidden")
    }

    private var toolbar: some View {
        HStack(spacing: Tokens.Spacing.s) {
            IconButton(symbol: "play.fill", label: TerminalToolbar.playLabel(run.state)) {
                if TerminalToolbar.playResumes(run.state) {
                    onResume?()
                } else {
                    generation += 1
                }
            }
            .disabled(!playEnabled)
            .help(TerminalToolbar.playLabel(run.state))
            IconButton(symbol: "stop.fill", label: "Stop the run") { confirmingStop = true }
                .disabled(!TerminalToolbar.stopEnabled(run.state) || !model.hasDaemon)
                .help("Stop the run")
            IconButton(symbol: "pause.fill", label: TerminalToolbar.pauseHelp) {
                Task { await model.pause() }
            }
            .disabled(!TerminalToolbar.pauseEnabled(run.state) || !model.hasDaemon)
            .help(TerminalToolbar.pauseHelp)
            shellToggle
            if let label = TerminalToolbar.stateLabel(run.state) {
                Text(label)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                if let note = TerminalToolbar.stateNote(run.state) {
                    Text(note)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                }
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder private var screen: some View {
        if let preview {
            Text(preview)
                .font(.system(size: TerminalLook.fontSize, design: .monospaced))
                .foregroundStyle(Color.av.textPrimary)
                .padding(Tokens.Spacing.m)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else if model.hasDaemon {
            TerminalScreen(model: model, run: run, fileDrop: fileDrop)
                .id(TerminalToolbar.screenIdentity(generation: generation, state: run.state))
        } else {
            RunTabPlaceholder().padding(Tokens.Spacing.m)
        }
    }

    private var statusText: String? {
        if let error = model.stopError { return error }
        if let error = model.pauseError { return error }
        switch model.phase {
        case .idle, .attached: return nil
        case .connecting: return "Connecting."
        case .ended(let text): return text ?? "The terminal closed."
        case .failed(let text): return text
        }
    }
}

/// The SwiftTerm view. It attaches when it appears on a run that can be attached, feeds the
/// guarded output and sends the screen size and the keys. The tab gives it a new identity when
/// the run becomes attachable, so it is made again and attaches then.
private struct TerminalScreen: NSViewRepresentable {
    let model: RunTerminalModel
    let run: RunSummary
    let fileDrop: RunFileDrop?

    func makeCoordinator() -> Coordinator { Coordinator(model: model, fileDrop: fileDrop) }

    func makeNSView(context: Context) -> FileTerminalView {
        let view = FileTerminalView(frame: .zero)
        view.terminalDelegate = context.coordinator
        view.font = NSFont.monospacedSystemFont(ofSize: TerminalLook.fontSize, weight: .regular)
        context.coordinator.applyLook(to: view, scheme: context.environment.colorScheme)
        setPaste(on: view)
        if TerminalToolbar.attachable(run.state) {
            let coordinator = context.coordinator
            Task { @MainActor in
                model.attach { [weak view] data in
                    guard let view else { return }
                    view.feed(byteArray: [UInt8](data)[...])
                    coordinator.outputArrived(view)
                }
            }
        }
        return view
    }

    /// A change of the appearance sets the colours again.
    func updateNSView(_ view: FileTerminalView, context: Context) {
        context.coordinator.applyLook(to: view, scheme: context.environment.colorScheme)
        setPaste(on: view)
    }

    static func dismantleNSView(_ view: FileTerminalView, coordinator: Coordinator) {
        view.terminalDelegate = nil
        view.onPaste = nil
        coordinator.disconnect()
    }

    /// Paste of files or a picture goes into the run (ruling I3); text is left to the view.
    private func setPaste(on view: FileTerminalView) {
        guard let fileDrop else {
            view.onPaste = nil
            return
        }
        let running = run.state == .running
        view.onPaste = { [weak fileDrop] board in
            fileDrop?.paste(from: board, running: running) ?? false
        }
    }

    /// The view's delegate. Everything the guest could ask of the Mac is refused here.
    @MainActor final class Coordinator: NSObject, @preconcurrency TerminalViewDelegate {
        private let model: RunTerminalModel
        private let fileDrop: RunFileDrop?
        /// The token of this terminal's typer in `fileDrop`; nil before the first output.
        private var typerToken: UUID?
        private var connecting = false
        /// Set when the view goes; a typer is never connected after that (review finding 10).
        private var dismantled = false

        /// The appearance the colours were last set for; a new one sets them again.
        private var appliedScheme: ColorScheme?

        init(model: RunTerminalModel, fileDrop: RunFileDrop?) {
            self.model = model
            self.fileDrop = fileDrop
        }

        /// The first output of the attached terminal: the program is there, so the file paths
        /// may be typed. A short wait lets the program's redraw set its paste mode first.
        func outputArrived(_ view: FileTerminalView) {
            guard let fileDrop, typerToken == nil, !connecting, !dismantled else { return }
            connecting = true
            let runId = model.runId
            Task { @MainActor [weak self, weak view] in
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard let self, !self.dismantled, view != nil else { return }
                self.typerToken = fileDrop.connect(runId: runId) { [weak view] text in
                    view?.typePaste(text)
                }
            }
        }

        func disconnect() {
            dismantled = true
            if let typerToken { fileDrop?.disconnect(typerToken) }
            typerToken = nil
        }

        func applyLook(to view: TerminalView, scheme: ColorScheme) {
            guard appliedScheme != scheme else { return }
            appliedScheme = scheme
            TerminalLook.apply(to: view, scheme: scheme)
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            model.resize(cols: newCols, rows: newRows)
        }

        // The guest may not change the window title.
        func setTerminalTitle(source: TerminalView, title: String) {}

        // Nor the working directory the app knows.
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            model.send(Array(data))
        }

        func scrolled(source: TerminalView, position: Double) {}

        // The guest may not open links: the default would open them in the Mac's browser.
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}

        // No sound from the guest either.
        func bell(source: TerminalView) {}

        // OSC 52: the guest may not write the Mac's clipboard. This version has no read hook;
        // the output filter removes OSC 52 queries.
        func clipboardCopy(source: TerminalView, content: Data) {}

        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}

        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}

/// SwiftTerm's view with the paste of files and pictures (ruling I3). `onPaste` answers true when
/// it took the pasteboard; else the view pastes text exactly as SwiftTerm does.
final class FileTerminalView: TerminalView {
    var onPaste: ((NSPasteboard) -> Bool)?

    override func paste(_ sender: Any) {
        if let onPaste, onPaste(NSPasteboard.general) { return }
        super.paste(sender)
    }

    /// Types `text` as one pasted text, the way SwiftTerm sends a paste: in bracketed paste
    /// marks when the program turned that mode on.
    func typePaste(_ text: String) {
        let bracketed = terminal.bracketedPasteMode
        if bracketed { send(data: Self.pasteStart[...]) }
        send(txt: text)
        if bracketed { send(data: Self.pasteEnd[...]) }
    }

    /// The bracketed paste marks, `ESC [ 200 ~` and `ESC [ 201 ~`, as SwiftTerm sends them.
    private static let pasteStart: [UInt8] = [0x1B, 0x5B, 0x32, 0x30, 0x30, 0x7E]
    private static let pasteEnd: [UInt8] = [0x1B, 0x5B, 0x32, 0x30, 0x31, 0x7E]
}

/// The terminal's colours (finding F3): no background of its own, so the tab's background shows
/// through, and text and caret in the design system's colours for the appearance.
@MainActor enum TerminalLook {
    /// The opacity of the tab's `bgRaised` background behind the terminal (ruling H3). It was
    /// fully opaque (1.0); at 0.7 the window shows through a little, and the text keeps at
    /// least 4.5:1 against the blend on `bgWindow` in both appearances.
    static let backgroundOpacity = 0.7
    /// The size of the terminals' monospaced font, the agent's and the shells' alike.
    static let fontSize: CGFloat = 12

    struct Colors: Equatable {
        let foreground: NSColor
        let caret: NSColor
        let caretText: NSColor
    }

    /// The colours for one appearance, from the design system's table. Fixed colours, because
    /// the terminal turns them into its own colour values once.
    static func colors(for scheme: ColorScheme) -> Colors {
        Colors(
            foreground: color("textPrimary", scheme), caret: color("accentChart", scheme),
            caretText: color("bgWindow", scheme))
    }

    static func apply(to view: TerminalView, scheme: ColorScheme) {
        let colors = colors(for: scheme)
        view.nativeBackgroundColor = .clear
        view.layer?.backgroundColor = NSColor.clear.cgColor
        view.layer?.isOpaque = false
        view.nativeForegroundColor = colors.foreground
        view.caretColor = colors.caret
        view.caretTextColor = colors.caretText
    }

    private static func color(_ name: String, _ scheme: ColorScheme) -> NSColor {
        guard let token = Tokens.allColors.first(where: { $0.name == name }) else {
            return scheme == .dark ? .white : .black
        }
        let hex = scheme == .dark ? token.darkColor : token.lightColor
        return NSColor(
            srgbRed: CGFloat(hex.red) / 255, green: CGFloat(hex.green) / 255,
            blue: CGFloat(hex.blue) / 255, alpha: 1)
    }
}
