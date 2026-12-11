import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftTerm
import SwiftUI

/// The Terminal tab (rulings E75, E79): the run's terminal in a SwiftTerm view, with Play, Stop
/// and Pause. The guest's output is untrusted: `TerminalLink` removes its control strings, and the
/// delegate below refuses links, titles and the working directory again. The clipboard is set
/// only through the view's `TerminalClipboardGate` (ruling L9).
struct RunTerminalTab: View {
    let run: RunSummary
    /// For tests: a fixed text in place of the live terminal, which an image renderer cannot draw.
    let preview: String?
    @State private var model: RunTerminalModel
    /// A new value builds a new terminal view, so a second attach starts on an empty screen.
    @State private var generation = 0
    @State private var confirmingStop = false
    @State private var confirmingDelete = false
    /// The note after the agent set the clipboard; it takes the hint's place for a while.
    @State private var clipboardNote = TerminalClipboardNote()
    /// Resumes the ended run (ruling E81); nil when the page cannot. The page opens the new run
    /// and shows a refusal.
    let onResume: (() -> Void)?
    /// Deletes the ended run (ruling E80); nil when the page cannot.
    let onDelete: (() -> Void)?
    /// Files dropped or pasted into the run (ruling I3); nil with no daemon.
    let fileDrop: RunFileDrop?
    /// The shell terminals below the agent's (ruling J3); nil with no daemon.
    let shells: RunShells?

    init(
        run: RunSummary, client: (any TerminalClient)?, preview: String? = nil,
        onResume: (() -> Void)? = nil, onDelete: (() -> Void)? = nil,
        fileDrop: RunFileDrop? = nil, shells: RunShells? = nil
    ) {
        self.run = run
        self.preview = preview
        self.onResume = onResume
        self.onDelete = onDelete
        self.fileDrop = fileDrop
        self.shells = shells
        self._model = State(initialValue: RunTerminalModel(runId: run.id, client: client))
    }

    private var attached: Bool { model.phase == .attached || model.phase == .connecting }

    /// Play attaches to a live run and resumes an ended one (ruling E79).
    private var playEnabled: Bool {
        if TerminalToolbar.playResumes(run.state) {
            // A resume the daemon said it would refuse is not offered; its reason is the help.
            return onResume != nil && !TerminalToolbar.resumeRefused(run)
        }
        return TerminalToolbar.playEnabled(run.state, attached: attached) && model.hasDaemon
    }

    /// Ruling G11: the terminal fills its tab in one framed card. The controls are the card's
    /// top bar, the hint and the state line its bottom bar, and the shell terminals (ruling
    /// K3) its lower part under a divider. One background, the terminal's own, under all of it.
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            toolbar
                .padding(.horizontal, Tokens.Spacing.m)
                .padding(.vertical, Tokens.Spacing.s)
            cardDivider
            terminals
            if showsHint || statusText != nil {
                cardDivider
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    if showsHint {
                        Text(clipboardNote.text ?? FileTerminalView.selectionHint)
                            .avStyle("caption")
                            .foregroundStyle(Color.av.textSecondary)
                    }
                    if let note = statusText {
                        Text(note)
                            .avStyle("caption")
                            .foregroundStyle(Color.av.textSecondary)
                    }
                }
                .padding(.horizontal, Tokens.Spacing.m)
                .padding(.vertical, Tokens.Spacing.s)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Color.av.bgRaised.opacity(TerminalLook.backgroundOpacity), in: shape)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Color.av.edgeGradient, lineWidth: PageLayout.cardBorder))
        .padding(.bottom, Tokens.Spacing.l)
        .alert("Stop this run?", isPresented: $confirmingStop) {
            Button("Stop", role: .destructive) { Task { await model.stop() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(AppModel.stopConfirmation)
        }
        .alert(
            AppModel.deleteTitle(RunListColumn.name(run)), isPresented: $confirmingDelete
        ) {
            Button("Delete", role: .destructive) { onDelete?() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(AppModel.deleteConfirmation)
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
                // The card draws the background; the screen adds none of its own.
                screen
                    .frame(maxWidth: .infinity)
                    .frame(height: shellPartShown ? available - partHeight : total)
                if shellPartShown, let shells {
                    ShellPartDivider(shells: shells, runId: run.id, available: available)
                    RunShellPanel(shells: shells, run: run, preview: preview != nil)
                        .frame(height: partHeight)
                }
            }
        }
    }

    /// Whether the bottom bar shows the selection hint (or the clipboard note in its place).
    private var showsHint: Bool { model.hasDaemon && preview == nil }

    /// The hairline between the card's bars and the terminal.
    private var cardDivider: some View {
        Rectangle().fill(Color.av.separator).frame(height: ShellTerminalMetrics.dividerLine)
    }

    /// The card's top bar: the run's actions as icon pills (Stop destructive, the others
    /// secondary), then the state words. The model has no in-flight state for them, so no
    /// pill shows busy.
    private var toolbar: some View {
        HStack(spacing: Tokens.Spacing.s) {
            Button {
                if TerminalToolbar.playResumes(run.state) {
                    onResume?()
                } else {
                    generation += 1
                }
            } label: {
                Image(systemName: "play.fill")
            }
            .buttonStyle(.secondaryPill)
            .disabled(!playEnabled)
            .help(TerminalToolbar.playHelp(run))
            .accessibilityLabel(TerminalToolbar.playLabel(run.state))
            .accessibilityHint(
                TerminalToolbar.resumeRefused(run) ? TerminalToolbar.playHelp(run) : "")
            Button {
                confirmingStop = true
            } label: {
                Image(systemName: "stop.fill")
            }
            .buttonStyle(.destructivePill)
            .disabled(!TerminalToolbar.stopEnabled(run.state) || !model.hasDaemon)
            .help("Stop the run")
            .accessibilityLabel("Stop the run")
            Button {
                Task { await model.pause() }
            } label: {
                Image(systemName: "pause.fill")
            }
            .buttonStyle(.secondaryPill)
            .disabled(!TerminalToolbar.pauseEnabled(run.state) || !model.hasDaemon)
            .help(TerminalToolbar.pauseHelp)
            .accessibilityLabel(TerminalToolbar.pauseHelp)
            if onDelete != nil {
                Button {
                    confirmingDelete = true
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.destructivePill)
                .disabled(Formatting.isActive(run.state) || !model.hasDaemon)
                .help(TerminalToolbar.deleteHelp(run.state))
                .accessibilityLabel("Delete the run")
            }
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
            // A disabled button may show no tooltip, so the reason is also written here.
            if TerminalToolbar.resumeRefused(run) {
                Text(TerminalToolbar.playHelp(run))
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .lineLimit(2)
                    .accessibilityHidden(true)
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
            TerminalScreen(model: model, run: run, fileDrop: fileDrop, note: clipboardNote)
                .id(TerminalToolbar.screenIdentity(generation: generation, state: run.state))
                // A small inset, so the text does not touch the card's edge.
                .padding(.horizontal, Tokens.Spacing.s)
                .padding(.vertical, Tokens.Spacing.xs)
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
    let note: TerminalClipboardNote

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model, fileDrop: fileDrop)
    }

    func makeNSView(context: Context) -> FileTerminalView {
        let view = FileTerminalView(frame: .zero)
        view.terminalDelegate = context.coordinator
        view.font = NSFont.monospacedSystemFont(ofSize: TerminalLook.fontSize, weight: .regular)
        context.coordinator.applyLook(to: view, scheme: context.environment.colorScheme)
        setPaste(on: view)
        // The guest's OSC 52 sets reach the Mac's clipboard only through this view's gate
        // (ruling L9).
        let gate = TerminalClipboardGate(pasteboard: NSPasteboard.general)
        gate.onWrite = { [weak note] count in note?.show(characters: count) }
        view.clipboardGate = gate
        if TerminalToolbar.attachable(run.state) {
            let coordinator = context.coordinator
            Task { @MainActor [weak view] in
                model.attach(
                    onOutput: { [weak view] data in
                        guard let view else { return }
                        view.feed(byteArray: [UInt8](data)[...])
                        coordinator.outputArrived(view)
                    },
                    onClipboard: { [weak view] text in view?.clipboardGate?.offer(text) })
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
        view.onDrop = nil
        view.clipboardGate = nil
        view.stopEvents()
        coordinator.disconnect()
    }

    /// Paste of files or a picture goes into the run (ruling I3); text is left to the view. A
    /// drag of files, pictures or promised files onto the view goes the same way (ruling L11).
    private func setPaste(on view: FileTerminalView) {
        guard let fileDrop else {
            view.onPaste = nil
            view.onDrop = nil
            return
        }
        let running = run.state == .running
        view.onPaste = { [weak fileDrop] board in
            fileDrop?.paste(from: board, running: running) ?? false
        }
        if view.onDrop == nil || view.dropRunning != running {
            view.dropRunning = running
            view.onDrop = { [weak fileDrop] board in
                fileDrop?.dragged(board, running: running) ?? false
            }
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
            guard fileDrop != nil, typerToken == nil, !connecting, !dismantled
            else { return }
            connecting = true
            let runId = model.runId
            let fileDrop = fileDrop
            Task { @MainActor [weak self, weak view] in
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard let self, !self.dismantled, view != nil else { return }
                self.typerToken = fileDrop?.connect(runId: runId) { [weak view] text in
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

        // OSC 52 never reaches SwiftTerm: the output filter removes it, and a set goes through
        // the view's `TerminalClipboardGate` (ruling L9). A second layer: this hook writes
        // nothing.
        func clipboardCopy(source: TerminalView, content: Data) {}

        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}

        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}

/// SwiftTerm's view as Aviary uses it, for the agent's terminal and the shell terminals alike.
///
/// - Paste and drop of files and pictures (rulings I3, L11). `onPaste` answers true when it took
///   the pasteboard; else the view pastes text exactly as SwiftTerm does. `onDrop` makes the view
///   a drag destination for file URLs, PNG and TIFF data and promised files.
/// - Option-drag makes a selection of the Mac's own while the program has mouse reporting on
///   (ruling L9); Cmd+C and the right-click "Copy" copy it.
/// - The scroll wheel follows `TerminalScroll` (ruling L10).
/// - A click in the view that went to the program opens `clipboardGate` for one OSC 52 set
///   (ruling L9); see `TerminalClipboardGate.opens`.
///
/// SwiftTerm's mouse, key and wheel handlers cannot be overridden outside its module, so the view
/// watches those events with a local monitor while it is in a window, before SwiftTerm gets them.
final class FileTerminalView: TerminalView {
    var onPaste: ((NSPasteboard) -> Bool)?
    /// Takes a drag that ended on the view; nil when the view takes no drags.
    var onDrop: ((NSPasteboard) -> Bool)? {
        didSet {
            if onDrop == nil {
                unregisterDraggedTypes()
            } else {
                registerForDraggedTypes(RunFileDrop.draggedTypes)
            }
        }
    }
    /// The gate of this view for the guest's OSC 52 sets; nil writes nothing.
    var clipboardGate: TerminalClipboardGate?
    /// Whether `onDrop` was made for a Running run; a change makes it again.
    var dropRunning = false

    private var monitor: Any?
    /// Whether the left button went down in this view; its release opens the gate wherever it
    /// is (amendment C80).
    private var pressedHere = false
    /// What is left of a line of a trackpad's scrolling.
    private var scrollRemainder = 0.0

    /// The one-line hint under a terminal (ruling L9).
    static let selectionHint = "Hold Option to select text"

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

    // MARK: Events (rulings L9, L10)

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stopEvents() } else { startEvents() }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { stopEvents() }
        super.viewWillMove(toWindow: newWindow)
    }

    isolated deinit { stopEvents() }

    /// Ends the event monitor. The view's owner calls it when the view goes.
    func stopEvents() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func startEvents() {
        guard monitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [
            .leftMouseDown, .leftMouseUp, .otherMouseUp, .scrollWheel,
        ]
        monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            let used = MainActor.assumeIsolated { self?.uses(event) ?? false }
            return used ? nil : event
        }
    }

    /// Looks at an event before it is dispatched. Answers true when the view used it up.
    private func uses(_ event: NSEvent) -> Bool {
        guard let window, event.window === window else { return false }
        switch event.type {
        case .leftMouseDown:
            pressedHere = isUnder(event)
            guard pressedHere else { return false }
            if event.modifierFlags.contains(.option) {
                // A selection of the Mac's own: SwiftTerm makes it when mouse reporting is
                // off. It stays off while the selection is there, so streaming output does
                // not clear it.
                allowMouseReporting = false
            } else if !allowMouseReporting {
                allowMouseReporting = true
                selectNone()
            }
            return false
        case .leftMouseUp, .otherMouseUp:
            let flags = event.modifierFlags
            // A selection dragged past the view's edge still counts (amendment C80).
            let started = event.type == .leftMouseUp && pressedHere
            if event.type == .leftMouseUp { pressedHere = false }
            if started || isUnder(event),
                TerminalClipboardGate.opens(
                    button: event.buttonNumber,
                    programHasMouse: allowMouseReporting && terminal.mouseMode != .off,
                    option: flags.contains(.option), command: flags.contains(.command))
            {
                clipboardGate?.noteGesture()
            }
            return false
        case .scrollWheel:
            guard isUnder(event) else { return false }
            scroll(event)
            return true
        default:
            return false
        }
    }

    /// True when the event's point lies on this view and nothing covers it there.
    private func isUnder(_ event: NSEvent) -> Bool {
        guard let content = window?.contentView else { return false }
        let point = content.convert(event.locationInWindow, from: nil)
        guard let hit = content.hitTest(point) else { return false }
        return hit === self || hit.isDescendant(of: self)
    }

    private func scroll(_ event: NSEvent) {
        let rows = max(terminal.rows, 1)
        let cols = max(terminal.cols, 1)
        let lineHeight = bounds.height / CGFloat(rows)
        let lines = TerminalScroll.lines(
            deltaY: Double(event.scrollingDeltaY), precise: event.hasPreciseScrollingDeltas,
            lineHeight: Double(lineHeight), remainder: &scrollRemainder)
        var modifiers: TerminalScroll.Modifiers = []
        if event.modifierFlags.contains(.shift) { modifiers.insert(.shift) }
        if event.modifierFlags.contains(.option) { modifiers.insert(.meta) }
        if event.modifierFlags.contains(.control) { modifiers.insert(.control) }
        let action = TerminalScroll.action(
            lines: lines, mouseReporting: allowMouseReporting && terminal.mouseMode != .off,
            alternateScreen: terminal.isCurrentBufferAlternate,
            applicationCursor: terminal.applicationCursor, modifiers: modifiers,
            sendsModifiers: terminal.mouseMode.sendsModifiers())
        switch action {
        case .none:
            break
        case .report(let flags, let count):
            let point = convert(event.locationInWindow, from: nil)
            let cellWidth = bounds.width / CGFloat(cols)
            let col = min(max(Int(point.x / max(cellWidth, 1)), 0), cols - 1)
            let row = min(max(Int((bounds.height - point.y) / max(lineHeight, 1)), 0), rows - 1)
            // SwiftTerm traps on a position the program's encoding cannot carry: skip it.
            guard TerminalScroll.reportable(col: col, row: row) else { break }
            for _ in 0..<count { terminal.sendEvent(buttonFlags: flags, x: col, y: row) }
        case .keys(let bytes):
            send(data: bytes[...])
        case .scrollback(let count):
            if count > 0 { scrollUp(lines: count) } else { scrollDown(lines: -count) }
        }
    }

    // MARK: Copy (ruling L9)

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        let copy = NSMenuItem(title: "Copy", action: #selector(copy(_:)), keyEquivalent: "")
        copy.target = self
        copy.isEnabled = selectionActive
        menu.autoenablesItems = false
        menu.addItem(copy)
        let paste = NSMenuItem(title: "Paste", action: #selector(paste(_:)), keyEquivalent: "")
        paste.target = self
        menu.addItem(paste)
        return menu
    }

    // MARK: Drop (ruling L11)

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard onDrop != nil, RunFileDrop.canTake(sender.draggingPasteboard) else { return [] }
        return .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        draggingEntered(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let onDrop else { return false }
        return onDrop(sender.draggingPasteboard)
    }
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
