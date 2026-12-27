import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Browser tab of a run: the run's browser with its tabs, the
/// latest picture of the viewed tab, and the person's control. Every title, address and
/// message from the VM is shown as plain text.
///
/// The page in the middle is not Aviary's. Nothing tints it, and Aviary's own words stand in the
/// rows above and below it. Only a question the page asked lies over it, on a card that says so.
struct RunBrowserTab: View {
    @Environment(\.closedKeys) private var closed
    @State private var model: RunBrowserModel
    let runActive: Bool
    @State private var address = ""
    @FocusState private var addressFocused: Bool
    @State private var promptText = ""
    /// The height of the page's place; nil before it was measured.
    @State private var pageHeight: Double?
    @Environment(\.browserWords) private var words

    init(model: RunBrowserModel, runActive: Bool) {
        self._model = State(initialValue: model)
        self.runActive = runActive
    }

    private var holder: BrowserHolder {
        BrowserHolder(canAct: model.canAct, paused: model.showsRelease)
    }

    var body: some View {
        if let lock = closed.off(.browser) {
            ClosedValue(lock.value, note: lock.by)
                .padding(Tokens.Spacing.m)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            open
        }
    }

    private var open: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .onAppear {
                model.writeClipboard = { text in
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                model.show()
            }
            .onDisappear { model.hide() }
            .onChange(of: runActive) { model.setRunActive(runActive) }
            .onChange(of: holder) { _, now in
                AccessibilityNotification.Announcement(now.word).post()
            }
            .onChange(of: model.promptNote) { _, note in
                if let note { AccessibilityNotification.Announcement(note).post() }
            }
    }

    @ViewBuilder private var content: some View {
        if model.supported == false {
            ghostBrowser {
                BrowserStill(title: "No browser in this run", line: RunBrowserText.unsupported)
            }
        } else if model.browserOff {
            ghostBrowser { BrowserStill(title: "The browser is off", line: RunBrowserText.off) }
        } else if !runActive && model.tabs.isEmpty {
            ghostBrowser {
                BrowserStill(title: "The browser is closed", line: RunBrowserText.notRunningLine)
            }
        } else if !model.hasLoaded {
            ghostBrowser {
                BrowserStill(
                    title: "The browser is starting", line: RunBrowserText.startingLine,
                    working: true)
            }
        } else if let error = model.errorText, model.tabs.isEmpty {
            ghostBrowser {
                ViewThatFits(in: .vertical) {
                    readFailed(error)
                    ScrollView { readFailed(error) }
                }
            }
        } else {
            browser
        }
    }

    private func readFailed(_ error: String) -> some View {
        ProblemStateView(
            .failed, title: words("No answer from the browser"), message: words(error),
            kept: words("The run itself was not changed."), actionTitle: words("Try again")
        ) {
            Task { await model.refreshState() }
        }
        .padding(.horizontal, Tokens.Spacing.l)
        .fillsPage()
    }

    /// The card every state of the browser stands on.
    private func frame<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous)
        return VStack(spacing: 0, content: content)
            .background(Color.av.bgCard, in: shape)
            .overlay(
                shape.strokeBorder(
                    model.madeInVM ? Color.av.relaxed : Color.av.separator,
                    lineWidth: model.madeInVM ? BrowserMetrics.madeInVMEdge : 1)
            )
            .clipShape(shape)
    }

    /// The browser frame with no live page. The tab strip, the buttons and the address bar
    /// are greyed out and do nothing; the middle says why.
    private func ghostBrowser<Middle: View>(@ViewBuilder _ middle: () -> Middle) -> some View {
        frame {
            VStack(spacing: 0) {
                HStack(spacing: Tokens.Spacing.s) {
                    HStack(spacing: Tokens.Spacing.xs) {
                        Image(systemName: "globe").font(Font.av(symbol: Tokens.SymbolSize.regular))
                        Text(verbatim: RunBrowserText.startPageName)
                        Text(verbatim: RunBrowserText.startPageHost)
                    }
                    .avStyle("caption")
                    .padding(.horizontal, Tokens.Spacing.m)
                    .frame(height: Tokens.Control.height)
                    .background(Color.av.quiet, in: Capsule())
                    ghostSymbol("plus")
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, Tokens.Spacing.s)
                .padding(.top, Tokens.Spacing.s)
                HStack(spacing: Tokens.Spacing.xs) {
                    ghostSymbol("chevron.left")
                    ghostSymbol("chevron.right")
                    ghostSymbol("arrow.clockwise")
                    RoundedRectangle(cornerRadius: Tokens.Radius.field, style: .continuous)
                        .fill(Color.av.quiet)
                        .overlay(
                            RoundedRectangle(cornerRadius: Tokens.Radius.field, style: .continuous)
                                .strokeBorder(Color.av.separator, lineWidth: 1)
                        )
                        .frame(height: Tokens.Control.height)
                }
                .padding(Tokens.Spacing.s)
            }
            .foregroundStyle(Color.av.textTertiary)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            Divider().overlay(Color.av.separator)
            middle()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.av.bgWindow)
        }
    }

    private func ghostSymbol(_ name: String) -> some View {
        Image(systemName: name)
            .font(Font.av(symbol: Tokens.SymbolSize.large))
            .frame(width: Tokens.Control.height, height: Tokens.Control.height)
    }

    private var browser: some View {
        frame {
            tabStrip
            toolbar
            BrowserControlRow(
                holder: holder, sentence: sentence, sentenceSymbol: sentenceSymbol,
                resumeIsMain: !asksSomething,
                onFollow: offersFollow ? { model.followAgent() } : nil,
                onChange: {
                    if model.showsRelease {
                        model.releaseControl()
                    } else {
                        Task { await model.takeControl() }
                    }
                })
            Divider().overlay(Color.av.separator)
            viewport
            Divider().overlay(Color.av.separator)
            statusRow
        }
        .overlay {
            if asksSomething, coversBars {
                question.background(Color.av.bgWindow.opacity(BrowserMetrics.veil))
            }
        }
    }

    // MARK: Tabs

    private var tabStrip: some View {
        HStack(spacing: Tokens.Spacing.s) {
            ViewThatFits(in: .horizontal) {
                tabRow
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        tabRow.padding(.trailing, Tokens.Spacing.s)
                    }
                    // Where the tabs go on, they pass under a line and are not cut in the open.
                    .overlay(alignment: .trailing) {
                        Color.av.separator.frame(width: PageLayout.cardBorder)
                            .accessibilityHidden(true)
                    }
                    .onAppear { proxy.scrollTo(model.viewTarget) }
                    .onChange(of: model.viewTarget) { _, id in proxy.scrollTo(id) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            IconButton(symbol: "plus", label: "New tab", kind: .quiet) {
                Task { await model.newTab() }
            }
            .disabled(!model.canOpenTab)
        }
        .padding(.horizontal, Tokens.Spacing.xs)
        .padding(.trailing, Tokens.Spacing.xs)
        .padding(.top, Tokens.Spacing.xs)
    }

    private var tabRow: some View {
        HStack(spacing: Tokens.Spacing.xs) {
            ForEach(model.tabs, id: \.id) { tab in
                BrowserTabChip(
                    name: RunBrowserText.tabName(title: tab.title, url: tab.url),
                    loading: tab.loading, viewed: tab.id == model.viewTarget,
                    agentHere: tab.id == model.agentTarget, canClose: model.canAct,
                    onPick: { model.pick(tab.id) },
                    onClose: { Task { await model.close(tab.id) } }
                )
                .id(tab.id)
            }
        }
        // The ring of the keyboard focus reaches past a chip.
        .padding(Tokens.Spacing.xs)
    }

    // MARK: Toolbar

    /// One row at every width: with little room the two switches are their icons alone.
    private var toolbar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Tokens.Spacing.s) {
                navigation
                addressPart
                switches
            }
            HStack(spacing: Tokens.Spacing.s) {
                navigation
                addressPart
                switches.labelStyle(.iconOnly)
            }
        }
        .padding(.horizontal, Tokens.Spacing.s)
        .padding(.top, Tokens.Spacing.xs)
        .padding(.bottom, Tokens.Spacing.s)
    }

    private var navigation: some View {
        HStack(spacing: Tokens.Spacing.xs) {
            pageButton("chevron.left", "Back") { await model.back() }
            pageButton("chevron.right", "Forward") { await model.forward() }
            pageButton("arrow.clockwise", "Reload") { await model.reload() }
        }
        .fixedSize()
    }

    private func pageButton(_ symbol: String, _ label: String, _ action: @escaping () async -> Void)
        -> some View
    {
        IconButton(symbol: symbol, label: label, kind: .quiet) { Task { await action() } }
            .disabled(!model.canAct || model.viewTarget.isEmpty)
    }

    /// The two switches for what the person types. Each says its name; what it does is its help.
    private var switches: some View {
        HStack(spacing: Tokens.Spacing.s) {
            Toggle(isOn: $model.isProtected) {
                Label(
                    words(model.isProtected ? "Protected" : "Not protected"),
                    systemImage: model.secretTypingCount != nil
                        ? "lock.shield" : (model.isProtected ? "shield" : "shield.slash"))
            }
            .toggleStyle(BrowserQuietToggleStyle())
            .accessibilityLabel(words("Protected"))
            .help(RunBrowserText.protectedHelp)
            .accessibilityHint(RunBrowserText.protectedHelp)
            // Review C1: the person's own control, which the VM cannot change.
            Toggle(
                isOn: Binding(
                    get: { model.secretOverride }, set: { model.setSecretOverride($0) })
            ) {
                Label(words(RunBrowserText.secretOverride), systemImage: "key")
            }
            .toggleStyle(.aviaryButton)
            .help(RunBrowserText.secretOverrideHelp)
            .accessibilityHint(RunBrowserText.secretOverrideHelp)
        }
        .fixedSize()
    }

    /// The address, with the mark of a page the agent made itself before it. The mark stands
    /// outside the field, so no address can look like it.
    private var addressPart: some View {
        HStack(spacing: Tokens.Spacing.s) {
            if model.madeInVM {
                BrowserPill(
                    word: words(RunBrowserText.madeInVM), symbol: "shippingbox",
                    tone: Color.av.relaxed)
            }
            TextField("Address", text: $address)
                .focused($addressFocused)
                .onSubmit { Task { await model.navigate(address) } }
                .aviaryField()
                .disabled(!model.canAct || model.viewTarget.isEmpty)
                .frame(
                    minWidth: BrowserMetrics.addressLeast, idealWidth: BrowserMetrics.addressIdeal,
                    maxWidth: .infinity)
        }
        .onChange(of: model.viewedTab?.url ?? "", initial: true) { _, url in
            if !addressFocused { address = url }
        }
        .onChange(of: addressFocused) { _, focused in
            if !focused { address = model.viewedTab?.url ?? "" }
        }
    }

    // MARK: Who holds the browser

    /// The words beside the holder: what goes on, or which site the typed password is bound to.
    private var sentence: String {
        if typesPassword { return RunBrowserText.passwordFor(model.secretTypingSite) }
        switch holder {
        case .nobody: return RunBrowserText.stopped
        case .person: return RunBrowserText.held
        case .agent:
            if let note = model.controlNote { return note }
            if model.agentInViewedTab { return RunBrowserText.agentHere }
            return model.tabs.contains { $0.id == model.agentTarget }
                ? RunBrowserText.agentElsewhere : ""
        }
    }

    private var sentenceSymbol: String? {
        if typesPassword { return "lock.shield" }
        return holder == .agent && model.controlNote != nil
            ? Tokens.Icons.State.warning.symbol : nil
    }

    private var typesPassword: Bool {
        model.secretTypingCount != nil && !model.secretTypingSite.isEmpty
    }

    /// While a page asks something, its answer is the main action, and Resume agent is a plain one.
    private var asksSomething: Bool {
        model.dialog != nil || model.fileChooser != nil || model.auth != nil
    }

    private var offersFollow: Bool {
        holder == .agent && !model.agentInViewedTab && !model.followsAgent
    }

    // MARK: The picture

    private var viewport: some View {
        ZStack {
            // One view measures the whole pane, picture or not, and takes
            // the scale from its own window.
            Color.av.bgWindow
                .background(PaneMeter { model.setViewSize($0, scale: $1) })
            // A blank tab shows its own page only. Chromium's white picture of
            // about:blank under it showed as white corners, because the AppKit layer of the
            // picture is not clipped by SwiftUI's rounded shapes over it.
            if BlankTabPage.isBlank(model.viewedTab) {
                BlankTabPage(onType: model.canAct ? { addressFocused = true } : nil)
            } else if let image = model.image {
                BrowserFrameView(
                    image: image, held: model.canSendInput,
                    onMouse: { event, point, button, count in
                        model.mouse(event, at: point, button: button, clickCount: count)
                    },
                    onWheel: { point, dx, dy in model.wheel(at: point, deltaX: dx, deltaY: dy) },
                    onKey: { press, down in model.key(press, down: down) },
                    onPaste: { model.paste($0) },
                    onCopy: { Task { await model.copySelection() } }
                )
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Picture of the page in this tab")
            } else if !model.canAct {
                BrowserStill(title: "The browser is closed", line: RunBrowserText.notRunningLine)
            } else if model.tabs.isEmpty {
                BrowserStill(
                    title: "No page yet", line: RunBrowserText.waiting, actionTitle: "Open a tab",
                    action: model.canOpenTab ? { Task { await model.newTab() } } : nil)
            } else {
                BrowserNoPicture { Task { await model.reload() } }
                    .id(model.viewTarget)
            }
            if asksSomething, !coversBars { question }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .onGeometryChange(for: Double.self, of: { $0.size.height }, action: { pageHeight = $0 })
    }

    /// Whether a question of the page needs more height than the page's place has.
    private var coversBars: Bool { pageHeight.map { $0 < BrowserMetrics.questionLeast } ?? false }

    /// What the page asks: a dialog, files or a sign-in.
    @ViewBuilder private var question: some View {
        if let dialog = model.dialog {
            pageDialog(dialog)
        } else if let chooser = model.fileChooser {
            BrowserFileChooserSheet(
                chooser: chooser, hostTitle: RunBrowserText.dialogTitle(host: model.dialogHost),
                onAnswer: { paths in Task { await model.answerFileChooser(paths: paths) } })
        } else if let auth = model.auth {
            BrowserSignInSheet(
                auth: auth,
                onSignIn: { user, password in model.signIn(user: user, password: password) },
                onCancel: { model.cancelSignIn() })
        }
    }

    /// The names of the answer that agrees, for each kind of dialog. The page's own text may
    /// speak of "OK" and "Cancel": only "Cancel" keeps that name.
    static func acceptWord(_ kind: BrowserDialogType) -> String {
        switch kind {
        case .alert: "Close"
        case .prompt: "Send the answer"
        case .confirm: "Accept"
        case .beforeunload: "Leave the page"
        }
    }

    private func pageDialog(_ dialog: BrowserDialogRow) -> some View {
        BrowserPromptCard(
            label: RunBrowserText.dialogLabel,
            title: RunBrowserText.dialogTitle(host: model.dialogHost)
        ) {
            BrowserPageWords(text: RunBrowserText.dialogShown(dialog.message))
            if dialog.dialogType == .prompt {
                TextField(words("Your answer"), text: $promptText).aviaryField()
            }
        } buttons: {
            if dialog.dialogType != .alert {
                Button(words("Cancel")) { Task { await model.answerDialog(accept: false) } }
                    .buttonStyle(.secondaryPill)
            }
            Button(words(Self.acceptWord(dialog.dialogType))) {
                Task { await model.answerDialog(accept: true, promptText: promptText) }
            }
            .buttonStyle(.primaryPill)
        }
        .onAppear { promptText = dialog.defaultPrompt }
    }

    // MARK: The status row

    /// What went wrong or changed, under the page. The row has room for two lines, so a note
    /// does not move the page while the person types; more words make it higher.
    private var statusRow: some View {
        HStack(alignment: .center, spacing: Tokens.Spacing.m) {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                // No bar for passwords; the person types in the page's own field, and the
                // Protected shield fills while a password is typed. Only a note shows here.
                if let note = model.secretTypingNote {
                    BrowserNote(text: note, symbol: "lock.slash", tone: Color.av.degraded)
                }
                if let warning = model.protectionWarning {
                    BrowserNote(
                        text: warning, symbol: "shield.slash", tone: Color.av.relaxed,
                        actionTitle: "Hide this note"
                    ) { model.dismissProtectionWarning() }
                }
                if let error = model.actionError {
                    BrowserNote(
                        text: error, symbol: Tokens.Icons.State.failed.symbol,
                        tone: Color.av.degraded)
                }
                if let error = model.errorText {
                    BrowserNote(
                        text: error + " " + Self.staleLine, symbol: "bolt.horizontal.circle",
                        tone: Color.av.relaxed)
                }
                if let note = model.promptNote {
                    BrowserNote(text: note, symbol: "info.circle", tone: Color.av.info)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !model.downloads.isEmpty || model.downloadsShown {
                Button {
                    model.downloadsShown.toggle()
                } label: {
                    Label(
                        words(RunBrowserText.downloads(model.downloads.count)),
                        systemImage: "arrow.down.circle")
                }
                .buttonStyle(.secondaryPill)
                .fixedSize()
                .popover(isPresented: $model.downloadsShown) {
                    BrowserDownloadsList(
                        rows: model.downloads, canMove: model.canAct,
                        onMove: { id in Task { await model.moveDownload(id) } })
                }
            }
        }
        // The height of its button also without one: the page never moves.
        .frame(minHeight: Tokens.Control.height)
        .padding(.leading, Tokens.Spacing.m)
        .padding(.trailing, Tokens.Spacing.s)
        .padding(.vertical, Tokens.Spacing.xs)
    }

    static let staleLine = "What you see here may be old."
}

// MARK: - The parts of the tab

/// The sizes the browser's own parts read.
enum BrowserMetrics {
    /// The edge of the frame round a page the agent made itself.
    static let madeInVMEdge = 3.0
    static let addressLeast = 96.0
    static let addressIdeal = 220.0
    static let tabLeast = 96.0
    static let tabWithAgentLeast = 156.0
    static let tabIdeal = 116.0
    static let tabWithAgentIdeal = 176.0
    static let tabMost = 220.0
    /// The least height of the page's place in which a question of the page has all its room; with
    /// less it covers the bars too.
    static let questionLeast = 300.0
    /// How much the bars fade behind a question that covers them.
    static let veil = 0.6
    /// The width the words beside the holder ask for; they get what is left, on two lines.
    static let sentenceIdeal = 120.0
    static let downloadsWidth = 360.0
    static let downloadsHeight = 320.0
}

extension EnvironmentValues {
    /// The words as they are, in the app. A picture of the tab puts longer ones in, to show that
    /// nothing is cut.
    @Entry var browserWords = BrowserWords()
}

struct BrowserWords {
    var change: (String) -> String = { $0 }
    func callAsFunction(_ text: String) -> String { change(text) }
}

/// Who acts in the browser now. The agent acts until the person pauses it; a paused agent's
/// actions wait. The daemon's lock counts too, so a release that failed still reads as paused.
enum BrowserHolder: Equatable {
    case agent, person, nobody

    init(canAct: Bool, paused: Bool) {
        self = !canAct ? .nobody : (paused ? .person : .agent)
    }

    var word: String {
        switch self {
        case .agent: "Agent has the browser"
        case .person: "You have the browser"
        case .nobody: "Browser closed"
        }
    }

    var symbol: String {
        switch self {
        case .agent: "brain.head.profile"
        case .person: "person"
        case .nobody: "stop.circle"
        }
    }

    var tone: Color {
        switch self {
        case .agent: Color.av.info
        case .person: Color.av.statePaused
        case .nobody: Color.av.stateCompleted
        }
    }
}

/// An icon in the tone and a word in the text's colour, on a flat tint.
struct BrowserPill: View {
    let word: String
    let symbol: String
    let tone: Color

    var body: some View {
        StateBadge(word, tone: tone, symbol: symbol)
    }
}

/// The row that always says who holds the browser, with the one button that changes it. It stands
/// between the tools and the page in every state.
struct BrowserControlRow: View {
    let holder: BrowserHolder
    let sentence: String
    let sentenceSymbol: String?
    let resumeIsMain: Bool
    let onFollow: (() -> Void)?
    let onChange: () -> Void
    @Environment(\.browserWords) private var words

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Tokens.Spacing.m) {
                pill
                line.frame(
                    minWidth: BrowserMetrics.sentenceIdeal,
                    idealWidth: BrowserMetrics.sentenceIdeal, maxWidth: .infinity,
                    alignment: .leading)
                follow
                control
            }
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                HStack(spacing: Tokens.Spacing.m) {
                    pill
                    Spacer(minLength: 0)
                    control
                }
                HStack(spacing: Tokens.Spacing.m) {
                    line.frame(
                        idealWidth: BrowserMetrics.sentenceIdeal, maxWidth: .infinity,
                        alignment: .leading)
                    follow
                }
            }
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                pill
                line
                control
                follow
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, Tokens.Spacing.s)
        .padding(.bottom, Tokens.Spacing.s)
    }

    private var pill: some View {
        BrowserPill(word: words(holder.word), symbol: holder.symbol, tone: holder.tone)
    }

    @ViewBuilder private var line: some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.xs) {
            if let sentenceSymbol {
                Image(systemName: sentenceSymbol)
                    .font(Font.av(symbol: Tokens.SymbolSize.regular))
                    .foregroundStyle(
                        sentenceSymbol == Tokens.Icons.State.warning.symbol
                            ? Color.av.relaxed : Color.av.textPrimary
                    )
                    .accessibilityHidden(true)
            }
            Text(verbatim: sentence.isEmpty ? "" : words(sentence))
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var follow: some View {
        if let onFollow {
            Button(words("Follow the agent"), action: onFollow)
                .buttonStyle(.secondaryPill)
                .fixedSize()
        }
    }

    /// Pause agent, or Resume agent while the agent is paused.
    private var control: some View {
        let paused = holder == .person
        return Button(action: onChange) {
            Label(
                words(paused ? RunBrowserText.giveBack : RunBrowserText.takeControl),
                systemImage: paused ? "play.circle" : "pause.circle")
        }
        .buttonStyle(AviaryPillButtonStyle(kind: paused && resumeIsMain ? .primary : .secondary))
        .fixedSize()
        .help(paused ? RunBrowserText.resumeHelp : RunBrowserText.pauseHelp)
        .accessibilityHint(paused ? "" : RunBrowserText.pauseHelp)
        .disabled(holder == .nobody)
    }
}

/// One tab of the run's browser: a button that shows it and one that closes it, on one pill. The
/// viewed tab has the ground of a chosen thing; the tab the agent works in says "Agent".
struct BrowserTabChip: View {
    let name: String
    let loading: Bool
    let viewed: Bool
    let agentHere: Bool
    let canClose: Bool
    let onPick: () -> Void
    let onClose: () -> Void
    @Environment(\.browserWords) private var words
    @State private var hovered = false

    private var ground: Color {
        if viewed { return Color.av.chosen }
        return hovered ? Color.av.quietHover : Color.av.quiet
    }

    var body: some View {
        HStack(spacing: 0) {
            Button(action: onPick) {
                HStack(spacing: Tokens.Spacing.xs) {
                    if loading {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "globe")
                            .font(Font.av(symbol: Tokens.SymbolSize.regular))
                    }
                    Text(verbatim: name).avStyle(viewed ? "section" : "caption").lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                    if agentHere { agentMark }
                }
                .padding(.leading, Tokens.Spacing.m)
                .frame(height: Tokens.Control.height)
                .contentShape(Rectangle())
            }
            .buttonStyle(BrowserPlainButtonStyle())
            .help(name)
            .accessibilityLabel(name)
            .accessibilityValue(
                [agentHere ? "The agent is here" : nil, loading ? "Loading" : nil]
                    .compactMap { $0 }.joined(separator: ", ")
            )
            .accessibilityAddTraits(viewed ? .isSelected : [])
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(Font.av(symbol: Tokens.SymbolSize.small))
                    .frame(width: Tokens.Spacing.xl, height: Tokens.Control.height)
                    .contentShape(Rectangle())
            }
            .buttonStyle(BrowserPlainButtonStyle())
            .disabled(!canClose)
            .help("Close tab")
            .accessibilityLabel("Close tab \(name)")
        }
        .padding(.trailing, Tokens.Spacing.xs)
        .foregroundStyle(viewed ? Color.av.textPrimary : Color.av.textSecondary)
        .background(ground, in: Capsule())
        .onHover { hovered = $0 }
        .frame(
            minWidth: agentHere ? BrowserMetrics.tabWithAgentLeast : BrowserMetrics.tabLeast,
            idealWidth: agentHere ? BrowserMetrics.tabWithAgentIdeal : BrowserMetrics.tabIdeal,
            maxWidth: BrowserMetrics.tabMost)
    }

    private var agentMark: some View {
        HStack(spacing: Tokens.Spacing.xs) {
            Image(systemName: BrowserHolder.agent.symbol)
                .font(Font.av(symbol: Tokens.SymbolSize.regular))
            Text(verbatim: words("Agent")).avStyle("section")
        }
        .foregroundStyle(Color.av.textPrimary)
        .fixedSize()
    }
}

/// A switch that stands beside the address as a quiet word: an outlined icon and its word in the
/// second colour of text, with a ground only under the pointer.
private struct BrowserQuietToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        let isOn = configuration.isOn
        return Button {
            configuration.isOn.toggle()
        } label: {
            configuration.label.foregroundStyle(Color.av.textSecondary)
        }
        .buttonStyle(.quietPill)
        .accessibilityRemoveTraits(.isButton)
        .accessibilityAddTraits(.isToggle)
        .accessibilityValue(isOn ? "On" : "Off")
    }
}

/// A button inside a pill: no ground of its own, only the ring of the keyboard focus.
struct BrowserPlainButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Ringed(label: configuration.label) }

    private struct Ringed: View {
        let label: ButtonStyleConfiguration.Label
        @Environment(\.isFocused) private var focused

        var body: some View {
            label
                .cardFocusRing(focused, radius: Tokens.Radius.row)
                .focusEffectDisabled()
        }
    }
}

/// One note under the page: an icon in the tone, the words in the text's colour, and a button
/// where the note can be put away.
struct BrowserNote: View {
    let text: String
    let symbol: String
    let tone: Color
    var actionTitle: String?
    var action: (() -> Void)?
    @Environment(\.browserWords) private var words

    // With less room than this for the words, the button stands under them.
    private static let besideButton = 280.0

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
            Image(systemName: symbol)
                .font(Font.av(symbol: Tokens.SymbolSize.regular))
                .foregroundStyle(tone)
                .accessibilityHidden(true)
            if let actionTitle, let action {
                let button = Button(words(actionTitle), action: action)
                    .buttonStyle(.secondaryPill).fixedSize()
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Tokens.Spacing.s) {
                        sentence.frame(idealWidth: Self.besideButton)
                        button
                    }
                    VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                        sentence
                        button
                    }
                }
            } else {
                sentence
            }
        }
    }

    private var sentence: some View {
        Text(verbatim: words(text))
            .avStyle("caption")
            .foregroundStyle(Color.av.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The files the run's browser fetched. They stay in the VM until the person moves one.
struct BrowserDownloadsList: View {
    let rows: [BrowserDownloadRow]
    let canMove: Bool
    let onMove: (String) -> Void
    @Environment(\.browserWords) private var words

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            Text(verbatim: words("Downloads in the VM"))
                .avStyle("bodyStrong")
                .foregroundStyle(Color.av.textPrimary)
                .accessibilityAddTraits(.isHeader)
            if rows.isEmpty {
                Text(verbatim: words("Nothing downloaded yet."))
                    .avStyle("body")
                    .foregroundStyle(Color.av.textSecondary)
            } else {
                ViewThatFits(in: .vertical) {
                    list
                    ScrollView { list }
                }
                .frame(maxHeight: BrowserMetrics.downloadsHeight)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(Tokens.Spacing.l)
        .frame(width: BrowserMetrics.downloadsWidth, alignment: .leading)
        .background(Color.av.bgPopover)
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            ForEach(rows, id: \.id) { row in
                HStack(alignment: .top, spacing: Tokens.Spacing.s) {
                    Image(systemName: Self.symbol(row.state))
                        .font(Font.av(symbol: Tokens.SymbolSize.large))
                        .foregroundStyle(Color.av.textSecondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                        Text(verbatim: row.name)
                            .avStyle("body")
                            .foregroundStyle(Color.av.textPrimary)
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .help(row.name)
                        Text(verbatim: words(Self.stateText(row)))
                            .avStyle("caption")
                            .foregroundStyle(Color.av.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if row.state == .completed {
                            Button(words("Move to project folder")) { onMove(row.id) }
                                .buttonStyle(.secondaryPill)
                                .disabled(!canMove)
                                .accessibilityHint(row.name)
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
        }
    }

    static func symbol(_ state: BrowserDownloadState) -> String {
        switch state {
        case .inProgress: "arrow.down.circle"
        case .completed: "checkmark.circle"
        case .canceled: "xmark.circle"
        }
    }

    static func stateText(_ row: BrowserDownloadRow) -> String {
        func size(_ bytes: Int) -> String {
            Int64(bytes).formatted(.byteCount(style: .file, spellsOutZero: false))
        }
        switch row.state {
        case .inProgress:
            return row.total > 0
                ? "Downloading, \(size(row.bytes)) of \(size(row.total))"
                : "Downloading, \(size(row.bytes))"
        case .completed: return "Complete, \(size(row.bytes))"
        case .canceled: return "Stopped before it was complete"
        }
    }
}

// MARK: The picture and the person's input

/// Reports the pane's size in points and its window's backing scale: on layout, on a move to another window and on a change of the screen's scale.
private struct PaneMeter: NSViewRepresentable {
    let onSize: (CGSize, CGFloat) -> Void

    func makeNSView(context: Context) -> MeterView { MeterView() }

    func updateNSView(_ view: MeterView, context: Context) {
        view.onSize = onSize
        view.report()
    }

    final class MeterView: NSView {
        var onSize: (CGSize, CGFloat) -> Void = { _, _ in }

        func report() {
            guard let window else { return }
            onSize(bounds.size, window.backingScaleFactor)
        }

        override func layout() {
            super.layout()
            report()
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            report()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            report()
        }

        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            report()
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// Draws the picture at the view's size and turns the person's mouse and keys into calls. It
/// takes the keyboard only while the person holds control.
private struct BrowserFrameView: NSViewRepresentable {
    let image: CGImage
    let held: Bool
    let onMouse: (String, CGPoint, String, Int) -> Void
    let onWheel: (CGPoint, Double, Double) -> Void
    let onKey: (BrowserKeyMap.Press, Bool) -> Void
    let onPaste: (String) -> Void
    let onCopy: () -> Void

    func makeNSView(context: Context) -> BrowserNSView {
        let view = BrowserNSView()
        view.wantsLayer = true
        view.layer?.contentsGravity = .resizeAspect
        view.layer?.masksToBounds = true
        return view
    }

    func updateNSView(_ view: BrowserNSView, context: Context) {
        view.layer?.contents = image
        view.held = held
        view.onMouse = onMouse
        view.onWheel = onWheel
        view.onKey = onKey
        view.onPaste = onPaste
        view.onCopy = onCopy
    }
}

private final class BrowserNSView: NSView {
    var held = false
    var onMouse: (String, CGPoint, String, Int) -> Void = { _, _, _, _ in }
    var onWheel: (CGPoint, Double, Double) -> Void = { _, _, _ in }
    var onKey: (BrowserKeyMap.Press, Bool) -> Void = { _, _ in }
    var onPaste: (String) -> Void = { _ in }
    var onCopy: () -> Void = {}
    private var buttonDown: String?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { held }
    /// The first click in the pane goes to the page, also when the window was not
    /// key, and the pane takes the keyboard on it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { held }

    private func point(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

    override func mouseDown(with event: NSEvent) { press("left", event) }
    override func mouseUp(with event: NSEvent) { release("left", event) }
    override func rightMouseDown(with event: NSEvent) { press("right", event) }
    override func rightMouseUp(with event: NSEvent) { release("right", event) }
    override func mouseDragged(with event: NSEvent) { drag(event) }
    override func rightMouseDragged(with event: NSEvent) { drag(event) }

    private func press(_ button: String, _ event: NSEvent) {
        guard held else { return }
        window?.makeFirstResponder(self)
        buttonDown = button
        onMouse("mousePressed", point(event), button, event.clickCount)
    }

    private func release(_ button: String, _ event: NSEvent) {
        guard held else { return }
        buttonDown = nil
        onMouse("mouseReleased", point(event), button, event.clickCount)
    }

    private func drag(_ event: NSEvent) {
        guard held, let button = buttonDown else { return }
        onMouse("mouseMoved", point(event), button, 0)
    }

    override func scrollWheel(with event: NSEvent) {
        guard held else { return }
        // CDP wheel deltas are positive downward and to the right; the Mac's are the opposite
        // for natural scrolling's content motion.
        onWheel(point(event), Double(-event.scrollingDeltaX), Double(-event.scrollingDeltaY))
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard held, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command
        else { return false }
        // Command-V sends the clipboard as text. Command-C asks the page for its selection and
        // puts it on the clipboard. The other Command keys stay with the Mac.
        if event.keyCode == 8 {
            onCopy()
            return true
        }
        if event.keyCode == 9, let text = NSPasteboard.general.string(forType: .string) {
            onPaste(text)
            return true
        }
        return false
    }

    override func keyDown(with event: NSEvent) { key(event, down: true) }
    override func keyUp(with event: NSEvent) { key(event, down: false) }

    private func key(_ event: NSEvent, down: Bool) {
        guard held else { return }
        let flags = event.modifierFlags
        let press = BrowserKeyMap.Press(
            macKeyCode: event.keyCode, characters: event.characters ?? "",
            shift: flags.contains(.shift), option: flags.contains(.option),
            control: flags.contains(.control), command: flags.contains(.command))
        onKey(press, down)
    }
}

/// The middle of the browser when there is no page: the empty page every tab has, with
/// one button where there is something to do. With little height the icon goes first.
struct BrowserStill: View {
    let title: String
    let line: String
    var working = false
    var actionTitle: String?
    var action: (() -> Void)?
    @Environment(\.browserWords) private var words

    private static let lineWidth = 420.0

    var body: some View {
        ViewThatFits(in: .vertical) {
            if !working {
                TabEmptyState(
                    symbol: Tokens.Icons.Thing.browser.symbol, title: words(title),
                    line: words(line), actionTitle: actionTitle.map { words($0) }, action: action)
            }
            rest.padding(Tokens.Spacing.l)
            ScrollView { rest.padding(Tokens.Spacing.l) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var rest: some View {
        VStack(spacing: Tokens.Spacing.m) {
            if working {
                LoadingStateView(sentence: words(line))
            } else {
                VStack(spacing: Tokens.Spacing.s) {
                    Text(verbatim: words(title))
                        .avStyle("cardTitle")
                        .foregroundStyle(Color.av.textPrimary)
                    Text(verbatim: words(line))
                        .avStyle("body")
                        .foregroundStyle(Color.av.textSecondary)
                }
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: Self.lineWidth)
            }
            if let actionTitle, let action {
                Button(words(actionTitle), action: action).buttonStyle(.secondaryPill)
            }
        }
    }
}

/// A tab whose picture has not come. A picture comes at once as a rule, so this shows after the
/// time that loading waits.
struct BrowserNoPicture: View {
    let onReload: () -> Void
    @Environment(\.avLoadingDelay) private var delay
    @State private var waited = false

    var body: some View {
        BrowserStill(
            title: "No picture of this tab yet", line: "Reload the page to ask for one.",
            actionTitle: "Reload the page", action: onReload
        )
        .opacity(waited || delay <= 0 ? 1 : 0)
        .accessibilityHidden(!waited && delay > 0)
        .task {
            try? await Task.sleep(for: .seconds(max(delay, 0)))
            if !Task.isCancelled { waited = true }
        }
    }
}

/// Aviary's own page for a tab at `about:blank` or with no address: what it is and the way to the address field. It covers the page area only.
struct BlankTabPage: View {
    static let line = "Type an address, or ask the agent to open a page."
    var onType: (() -> Void)?

    /// True for a viewed tab whose address is empty or `about:blank`.
    static func isBlank(_ tab: BrowserTabRow?) -> Bool {
        guard let tab else { return false }
        let url = tab.url.trimmingCharacters(in: .whitespaces).lowercased()
        return url.isEmpty || url == "about:blank"
    }

    var body: some View {
        BrowserStill(
            title: "A blank tab", line: Self.line, actionTitle: "Type an address", action: onType
        )
        .background(Color.av.bgWindow)
    }
}
