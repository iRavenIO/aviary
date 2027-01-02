import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftTerm
import SwiftUI

/// The Terminal tab: the run's terminal in a SwiftTerm view, with Play, Stop
/// and Pause. The guest's output is untrusted: `TerminalLink` removes its control strings, and the
/// delegate below refuses links, titles and the working directory again. The clipboard is set
/// only through the view's `TerminalClipboardGate`.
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
    /// Resumes the ended run; nil when the page cannot. The page opens the new run
    /// and shows a refusal.
    let onResume: (() -> Void)?
    /// Deletes the ended run; nil when the page cannot.
    let onDelete: (() -> Void)?
    /// Files dropped or pasted into the run; nil with no daemon.
    let fileDrop: RunFileDrop?
    /// The shell terminals below the card, whose button stands in the foot line while they are
    /// closed; nil draws none.
    let shells: RunShells?
    @Environment(\.retryService) private var retryService
    @Environment(\.showBuild) private var showBuild

    init(
        run: RunSummary, client: (any TerminalClient)?, preview: String? = nil,
        onResume: (() -> Void)? = nil, onDelete: (() -> Void)? = nil,
        fileDrop: RunFileDrop? = nil, shells: RunShells? = nil
    ) {
        self.run = run
        self.shells = shells
        self.preview = preview
        self.onResume = onResume
        self.onDelete = onDelete
        // Files are handed over by typing their paths, which a run without input cannot take.
        let takesInput = TerminalToolbar.takesInput(run)
        self.fileDrop = takesInput ? fileDrop : nil
        self._model = State(
            initialValue: RunTerminalModel(runId: run.id, client: client, takesInput: takesInput))
    }

    private var attached: Bool { model.phase == .attached || model.phase == .connecting }

    /// Play attaches to a live run and resumes an ended one.
    private var playEnabled: Bool {
        if TerminalToolbar.playResumes(run.state) {
            // A resume the daemon said it would refuse is not offered; its reason is the help.
            return onResume != nil && !TerminalToolbar.resumeRefused(run)
        }
        return TerminalToolbar.playEnabled(run.state, attached: attached) && model.hasDaemon
    }

    /// Whether there is a run to act on; a preview counts as one.
    private var available: Bool { model.hasDaemon || preview != nil }

    /// The terminal fills its tab in one framed card. The state of the run and its
    /// actions are the card's top bar, the hint and the shell button its foot line. With no
    /// background service there is neither bar: the middle says it once and holds the action. The
    /// shell terminals are a docked panel of the run page below this card, not part of
    /// it. The words of the bars are Aviary's own; what a program in the machine writes stands only
    /// between them.
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if available {
                toolbar
                    .padding(.horizontal, Tokens.Spacing.m)
                    .padding(.vertical, Tokens.Spacing.s)
                cardDivider
            }
            screen
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if showsFoot {
                cardDivider
                foot
            }
        }
        .terminalCard()
        .padding(.bottom, Tokens.Spacing.s)
        .onChange(of: run.state) {
            if !Formatting.isActive(run.state) { confirmingStop = false }
        }
        .alert(RunListColumn.stopTitle(RunListColumn.name(run)), isPresented: $confirmingStop) {
            Button("Stop run", role: .destructive) { Task { await model.stop() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(AppModel.stopConfirmation)
        }
        .alert(
            AppModel.deleteTitle(RunListColumn.name(run)), isPresented: $confirmingDelete
        ) {
            Button("Delete run", role: .destructive) { onDelete?() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(DiskUseText.deleteMessage(bytes: run.diskBytes))
        }
        .onDisappear { model.detach() }
    }

    /// Whether the foot line shows the selection hint (or the clipboard note in its place).
    private var showsHint: Bool { model.hasDaemon && preview == nil && screenShown }

    /// While the shell panel is open its button stands in the panel's top row.
    private var showsShellButton: Bool {
        guard let shells, available else { return false }
        return !(run.state == .running && shells.isShown(run.id))
    }

    private var showsFoot: Bool { showsHint || showsShellButton }

    private var foot: some View {
        HStack(spacing: Tokens.Spacing.s) {
            if showsHint {
                Text(clipboardNote.text ?? FileTerminalView.selectionHint)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if showsShellButton { ShellBottomToggle(shells: shells, run: run) }
        }
        .padding(.leading, Tokens.Spacing.m)
        .padding(.trailing, Tokens.Spacing.s)
        .padding(.vertical, Tokens.Spacing.xs)
        .frame(minHeight: Tokens.Control.height + Tokens.Spacing.s)
    }

    /// The terminal is seen once it is connected, and after that also when its program ended: an
    /// empty screen with a caret would look as if one could type.
    private var screenShown: Bool {
        switch model.phase {
        case .attached, .ended: true
        case .idle, .connecting, .failed: false
        }
    }

    /// The hairline between the card's bars and the terminal.
    private var cardDivider: some View {
        Rectangle().fill(Color.av.separator).frame(height: ShellTerminalMetrics.dividerLine)
    }

    /// The card's top bar: what the run does, as an icon and a sentence, then the actions that the
    /// run can take now.
    private var toolbar: some View {
        let status = TerminalStatus.of(
            run, phase: model.phase, available: available,
            problem: model.stopError ?? model.pauseError, building: showBuild != nil)
        return HStack(spacing: Tokens.Spacing.m) {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                Image(systemName: status.symbol)
                    .foregroundStyle(Color.av.named(status.tone))
                    .accessibilityHidden(true)
                Text(verbatim: status.text)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            if run.state == .queued, let showBuild {
                Button("Show the build", action: showBuild)
                    .buttonStyle(.secondaryPill)
                    .help("Open Images, where the build and its log stand")
                    .fixedSize()
            }
            actions.fixedSize()
        }
        .frame(minHeight: Tokens.Control.height)
    }

    private var unreachable: Bool { if case .failed = model.phase { true } else { false } }

    private var actions: some View {
        HStack(spacing: Tokens.Spacing.s) {
            if TerminalToolbar.playResumes(run.state) {
                Button("Resume") { onResume?() }
                    .buttonStyle(.secondaryPill)
                    .disabled(!playEnabled)
                    .help(TerminalToolbar.playHelp(run))
                    .accessibilityLabel(TerminalToolbar.playLabel(run.state))
                    .accessibilityHint(
                        TerminalToolbar.resumeRefused(run) ? TerminalToolbar.playHelp(run) : "")
                if onDelete != nil {
                    IconButton(
                        symbol: "trash", label: TerminalToolbar.deleteHelp(run.state),
                        kind: .destructive
                    ) { confirmingDelete = true }
                    .disabled(!available)
                }
            } else {
                if playEnabled, !unreachable {
                    Button("Attach") { generation += 1 }
                        .buttonStyle(.secondaryPill)
                        .help(TerminalToolbar.playHelp(run))
                        .accessibilityLabel(TerminalToolbar.playLabel(run.state))
                }
                if TerminalToolbar.offersPause(run) {
                    IconButton(symbol: "pause.fill", label: TerminalToolbar.pauseHelp) {
                        Task { await model.pause() }
                    }
                    .disabled(!TerminalToolbar.pauseEnabled(run.state) || !available)
                }
                IconButton(symbol: "stop.fill", label: "Stop the run", symbolToken: "degraded") {
                    confirmingStop = true
                }
                .disabled(!TerminalToolbar.stopEnabled(run.state) || !available)
            }
        }
    }

    @ViewBuilder private var screen: some View {
        if let preview {
            Text(preview)
                .font(.system(size: TerminalLook.fontSize, design: .monospaced))
                .foregroundStyle(Color.av.textPrimary)
                .padding(Tokens.Spacing.m)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .terminalGround(roundBottom: !showsFoot)
        } else if model.hasDaemon {
            ZStack {
                TerminalScreen(model: model, run: run, fileDrop: fileDrop, note: clipboardNote)
                    .id(TerminalToolbar.screenIdentity(generation: generation, state: run.state))
                    // A small inset, so the text does not touch the card's edge.
                    .padding(.horizontal, Tokens.Spacing.s)
                    .padding(.vertical, Tokens.Spacing.xs)
                    .opacity(screenShown ? 1 : 0)
                    .allowsHitTesting(screenShown)
                    .accessibilityHidden(!screenShown)
                if model.phase == .connecting {
                    LoadingStateView(sentence: "Connecting to the terminal")
                } else if !screenShown, !Formatting.isActive(run.state) {
                    TabEmptyState(
                        symbol: "stop.circle", title: TerminalEndedText.title,
                        line: TerminalEndedText.line(
                            run, home: FileManager.default.homeDirectoryForCurrentUser))
                } else if case .failed(let words) = model.phase, Formatting.isActive(run.state) {
                    TerminalUnreachable(words: words, runId: run.id) { generation += 1 }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .terminalGround(roundBottom: !showsFoot)
        } else {
            away
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .terminalGround(roundTop: true, roundBottom: true)
        }
    }

    /// No background service: why there is no terminal, and what the person can do now. An ended
    /// run can still be resumed.
    @ViewBuilder private var away: some View {
        if TerminalToolbar.playResumes(run.state) {
            TerminalUnreachable(
                title: "The run has ended.",
                message: TerminalToolbar.resumeRefused(run)
                    ? TerminalToolbar.playHelp(run) : "Resume it to go on. Its record is kept.",
                words: RunTabPlaceholder.reason, runId: run.id,
                actionTitle: "Resume", onTry: playEnabled ? onResume : nil)
        } else {
            TerminalUnreachable(
                title: "The terminal is not available now.",
                message: RunTabPlaceholder.reason,
                words: "The run and its record are not changed.", runId: run.id,
                onTry: retryService)
        }
    }
}

/// In the middle of a terminal that could not be reached: what happened, what was not
/// lost, and the way to try again. The service's own words and the run's id are under "Details".
struct TerminalUnreachable: View {
    static let title = "The terminal cannot reach this run."
    static let kept = "The run and its record are kept."

    var title = Self.title
    var message = Self.kept
    let words: String
    let runId: String
    @State var showsDetails = false
    var actionTitle = "Try again"
    /// Nil offers no action.
    let onTry: (() -> Void)?

    var body: some View {
        GeometryReader { geometry in
            // A scroll, so a low terminal cuts nothing of it.
            AvScroll {
                VStack(spacing: Tokens.Spacing.s) {
                    ProblemStateView(
                        .offline, title: title, message: message,
                        actionTitle: onTry == nil ? nil : actionTitle, action: onTry
                    )
                    .padding(.bottom, -Tokens.Spacing.l)
                    Button(showsDetails ? "Hide details" : "Details") { showsDetails.toggle() }
                        .buttonStyle(.secondaryPill)
                    if showsDetails {
                        Text(verbatim: Self.details(words, runId: runId))
                            .avStyle("caption")
                            .foregroundStyle(Color.av.textSecondary)
                            .multilineTextAlignment(.center)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: Tokens.Reading.width)
                    }
                }
                .padding(.horizontal, Tokens.Spacing.l)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
        }
    }

    /// The service's words, with the run's id when they do not name it.
    static func details(_ words: String, runId: String) -> String {
        words.contains(runId) ? words : "\(words)\nRun \(runId)"
    }
}

/// What the top bar of the Terminal tab says: one sentence with its icon. The sentences are
/// Aviary's own or the background service's; no output of the run stands in one.
struct TerminalStatus: Equatable {
    let symbol: String
    /// The name of the icon's colour.
    let tone: String
    let text: String

    /// `problem` is why a stop or a pause failed; it stands before everything else.
    static func of(
        _ run: RunSummary, phase: RunTerminalModel.Phase, available: Bool, problem: String? = nil,
        building: Bool = false
    ) -> TerminalStatus {
        if let problem { return failed(problem) }
        if !Formatting.isActive(run.state) {
            if TerminalToolbar.resumeRefused(run) {
                return TerminalStatus(
                    symbol: Tokens.Icons.State.refused.symbol, tone: "relaxed",
                    text: TerminalToolbar.playHelp(run))
            }
            let how =
                if let reason = endWords(run) {
                    reason
                } else if case .ended(let text?) = phase {
                    text
                } else {
                    "The run has ended."
                }
            return TerminalStatus(
                symbol: "stop.circle", tone: "textSecondary",
                text: "\(how) Resume it to go on.")
        }
        guard available else {
            return TerminalStatus(
                symbol: "bolt.horizontal.circle", tone: "relaxed",
                text: "The terminal is not available now.")
        }
        switch run.state {
        case .queued:
            return TerminalStatus(
                symbol: Tokens.Icons.State.waiting.symbol, tone: "textSecondary",
                text: building
                    ? "The Linux image is being built. The first time this takes several minutes."
                    : "The run waits for its turn.")
        case .starting:
            return TerminalStatus(
                symbol: "circle.dotted", tone: "textSecondary", text: "The machine is starting.")
        case .paused:
            let words = [TerminalToolbar.stateLabel(run.state).map { "\($0)." }]
            let more = TerminalToolbar.stateNote(run) ?? TerminalToolbar.taskNote(run)
            return TerminalStatus(
                symbol: "pause.circle", tone: "statePaused",
                text: (words + [more]).compactMap { $0 }.joined(separator: " "))
        default: break
        }
        switch phase {
        case .failed:
            // The middle of the terminal says why.
            return TerminalStatus(
                symbol: "bolt.horizontal.circle", tone: "relaxed",
                text: "The terminal is not connected.")
        case .connecting:
            // The middle of the terminal says that it connects.
            return TerminalStatus(
                symbol: "play.circle", tone: "stateRunning", text: "The run is live.")
        case .ended(let text):
            return TerminalStatus(
                symbol: Tokens.Icons.State.stopped.symbol, tone: "textSecondary",
                text: text ?? "The terminal closed.")
        default:
            return TerminalStatus(
                symbol: "play.circle", tone: "stateRunning",
                text: TerminalToolbar.taskNote(run) ?? "The run is live. Type to talk to the agent."
            )
        }
    }

    /// Why an interrupted run ended; nil when its row does not say so.
    static func endWords(_ run: RunSummary) -> String? {
        let words: String? =
            switch run.endReason {
            case .stopped: "You stopped this run."
            case .daemonStopped: "The background service stopped this run."
            case .daemonRestarted: "The background service restarted."
            case .gatewayStopped: "The network gateway of this run ended."
            case .timeLimit: "The run reached its time limit."
            case .modelCallLimit: "The run reached its limit of model calls."
            case .modelGatewayCeiling: "The model gateway refused more cost for this run."
            case .exited, .failed, .clientClosed, .interrupted, nil: nil
            }
        return words.map {
            run.startedAt == nil ? $0 + " It ended before its machine started." : $0
        }
    }

    private static func failed(_ text: String) -> TerminalStatus {
        TerminalStatus(
            symbol: Tokens.Icons.State.failed.symbol, tone: "degraded", text: text)
    }
}

extension View {
    /// The ground of a terminal, dark in both appearances, and Aviary's own words on
    /// it in the colours of the dark one. The corners are round only where they are the card's: a
    /// clip round the whole card would round them at the bars too. The ground ends inside the
    /// card's line, so no dark shows beside it in the light appearance.
    func terminalGround(roundTop: Bool = false, roundBottom: Bool = false) -> some View {
        let line = PageLayout.cardBorder
        let radius = Tokens.Radius.card - line
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: roundTop ? radius : 0, bottomLeadingRadius: roundBottom ? radius : 0,
            bottomTrailingRadius: roundBottom ? radius : 0,
            topTrailingRadius: roundTop ? radius : 0,
            style: .continuous)
        return background(TerminalLook.ground)
            .clipShape(shape)
            .padding(.horizontal, line)
            .padding(.top, roundTop ? line : 0)
            .padding(.bottom, roundBottom ? line : 0)
            .environment(\.colorScheme, .dark)
    }

    /// The card of a terminal, whose bars stand on the card's own ground.
    func terminalCard() -> some View {
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous)
        return
            self
            .background(Color.av.bgCard, in: shape)
            .overlay(shape.strokeBorder(Color.av.separator, lineWidth: PageLayout.cardBorder))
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
        view.setCellFont(TerminalLook.font)
        TerminalLook.apply(to: view)
        setPaste(on: view)
        // The guest's OSC 52 sets reach the Mac's clipboard only through this view's gate.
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

    func updateNSView(_ view: FileTerminalView, context: Context) {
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

    /// Paste of files or a picture goes into the run; text is left to the view. A
    /// drag of files, pictures or promised files onto the view goes the same way.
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
        /// Set when the view goes; a typer is never connected after that.
        private var dismantled = false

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
        // the view's `TerminalClipboardGate`. A second layer: this hook writes
        // nothing.
        func clipboardCopy(source: TerminalView, content: Data) {}

        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}

        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}

/// SwiftTerm's view as Aviary uses it, for the agent's terminal and the shell terminals alike.
///
/// - Paste and drop of files and pictures. `onPaste` answers true when it took
///   the pasteboard; else the view pastes text exactly as SwiftTerm does. `onDrop` makes the view
///   a drag destination for file URLs, PNG and TIFF data and promised files.
/// - Option-drag makes a selection of the Mac's own while the program has mouse reporting on; Cmd+C and the right-click "Copy" copy it.
/// - The scroll wheel follows `TerminalScroll`.
/// - A click in the view that went to the program opens `clipboardGate` for one OSC 52 set; see `TerminalClipboardGate.opens`.
///
/// SwiftTerm's mouse, key and wheel handlers cannot be overridden outside its module, so the view
/// watches those events with a local monitor while it is in a window, before SwiftTerm gets them.
final class FileTerminalView: PixelTerminalView {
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
    /// is.
    private var pressedHere = false
    /// Hides the scroll bar again after the last scroll.
    private var scrollerRest: Task<Void, Never>?
    /// What is left of a line of a trackpad's scrolling.
    private var scrollRemainder = 0.0

    /// The one-line hint under a terminal.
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

    // MARK: Events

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
        scrollerRest?.cancel()
    }

    private func startEvents() {
        guard monitor == nil else { return }
        scroller?.alphaValue = 0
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
            if let scroller,
                scroller.bounds.contains(scroller.convert(event.locationInWindow, from: nil))
            {
                showScroller()
                return false
            }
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
            // A selection dragged past the view's edge still counts.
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

    /// SwiftTerm draws a scroll bar of the old kind, which is always there. It is seen only while
    /// the person scrolls or holds it.
    private var scroller: NSScroller? { subviews.lazy.compactMap { $0 as? NSScroller }.first }

    private func showScroller() {
        guard let scroller, scroller.isEnabled else { return }
        scroller.alphaValue = 1
        scrollerRest?.cancel()
        scrollerRest = Task { @MainActor [weak scroller] in
            repeat {
                try? await Task.sleep(for: Self.scrollerStays)
                if Task.isCancelled { return }
            } while NSEvent.pressedMouseButtons & 1 != 0
            scroller?.animator().alphaValue = 0
        }
    }

    private static let scrollerStays: Duration = .seconds(1)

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
            showScroller()
        }
    }

    // MARK: Copy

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

    // MARK: Drop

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

/// The terminal's colours: dark in both appearances, with the text, the
/// caret and the selection of the design system's dark table. The sixteen named colours a program
/// writes with are not Aviary's to set: they stay as the terminal view has them.
@MainActor enum TerminalLook {
    /// The solid ground of every terminal: the dark field.
    static let ground = SwiftUI.Color(nsColor: color("field"))
    /// The size of the terminals' monospaced font, the agent's and the shells' alike.
    static let fontSize: CGFloat = Tokens.textStyle("mono").size
    static let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
    /// How strong the selection lies on the ground.
    static let selectionStrength: CGFloat = 0.4

    /// Fixed colours, because the terminal turns them into its own colour values once.
    static let foreground = color("textPrimary")
    static let caret = color("mark")
    static let caretText = color("field")
    static let selection = color("fieldBorder").withAlphaComponent(selectionStrength)

    static func apply(to view: TerminalView) {
        view.appearance = NSAppearance(named: .darkAqua)
        // No ground of its own: the one under it shows.
        view.nativeBackgroundColor = .clear
        view.layer?.backgroundColor = NSColor.clear.cgColor
        view.layer?.isOpaque = false
        view.nativeForegroundColor = foreground
        view.caretColor = caret
        view.caretTextColor = caretText
        view.selectedTextBackgroundColor = selection
    }

    private static func color(_ name: String) -> NSColor {
        guard let hex = Tokens.allColors.first(where: { $0.name == name })?.darkColor else {
            return .labelColor
        }
        return NSColor(
            srgbRed: CGFloat(hex.red) / 255, green: CGFloat(hex.green) / 255,
            blue: CGFloat(hex.blue) / 255, alpha: 1)
    }
}
