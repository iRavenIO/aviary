import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

#if canImport(AppKit)
    import AppKit
#endif

/// The id of the Setup window.
enum SetupWindowID {
    static let scene = "setup"
}

/// The Setup window's default size. Every step fits in it with no scroll, the longest one with
/// the installer's plan too, and it fits a 13-inch screen with the title bar
/// (`SetupWindowFitTests`).
enum SetupWindowSize {
    static let width = 560.0
    static let height = 770.0
}

/// The first-launch setup: one short flow of four steps, one at a time. The person can leave it at
/// any step: the next time it opens at the first step that is not done. It builds no image: the
/// first run of an agent does. Each step shows its state (done, doing, or failed with the reason
/// and "Try again"), one sentence and the one action that completes it. Nothing asks for an
/// administrator password.
struct SetupWindow: View {
    let model: SetupModel
    let navigation: AppNavigation
    /// The ways of the agent the "Connect agents" step shows: the same rows as Settings, so the
    /// setup command runs here.
    @State private var credentials: CredentialsModel
    @State private var signIn: SignInSetupModel
    /// The step that makes Aviary known to Claude Desktop.
    @State private var desktopStep: DesktopStepModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    /// "Check again" is running (the button turns busy until the steps are read).
    @State private var checking = false
    /// The step the person went to or is working in. Nil shows the first step that is not done, and
    /// the end when all are done; so a step someone works in stays until "Continue".
    @State private var chosen: SetupStepID?

    /// The raven's side.
    private enum Look {
        static let ravenSide = 56.0
    }

    /// `at` opens the window at one step, for the render tests.
    init(model: SetupModel, navigation: AppNavigation, at step: SetupStepID? = nil) {
        self.model = model
        _chosen = State(initialValue: step)
        self.navigation = navigation
        let made = model.makeCredentialsModel()
        _credentials = State(initialValue: made)
        _signIn = State(
            initialValue: SignInSetupModel(host: LiveSignInHostCommand(), sink: made))
        _desktopStep = State(
            initialValue: model.makeDesktopStepModel(
                home: NSHomeDirectory(),
                executable: Bundle.main.bundleURL
                    .appendingPathComponent("Contents/Helpers/aviary").path))
    }

    var body: some View {
        VStack(spacing: Tokens.Spacing.l) {
            ScrollView { page }
            footer
        }
        .padding(Tokens.Spacing.contentPadding)
        .frame(minWidth: 520, minHeight: 420, alignment: .topLeading)
        .background(Color.av.bgWindow)
        .task {
            // The window can open the main window from here on.
            MainWindowOpener.shared.action = { openWindow(id: AppWindow.main) }
            // Look again every few seconds while the window is open.
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
        .task { await credentials.refresh() }
        // A typed token is not kept when the window closes.
        .onDisappear { credentials.discardForm() }
        // A way stored or removed here shows as the agent's done mark at once.
        .onChange(of: credentials.currentWayId) {
            Task { await model.refresh() }

        }
        // Only a way the person stores or links here does the Claude Desktop step. A read of
        // the stored sign-in (load, picking an agent) never does.
        .onChange(of: credentials.storeCount) {
            if credentials.storeCount > 0 { Task { await desktopStep.goOn() } }
        }
        // The step shows the ways of the agent picked in its list.
        .onChange(of: model.signInAgentId) {
            credentials.discardForm()
            let made = model.makeCredentialsModel()
            credentials = made
            signIn = SignInSetupModel(host: LiveSignInHostCommand(), sink: made)
            Task { await made.refresh() }
        }
    }

    /// The window without the scroll view, so a render test can draw it.
    var content: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            page
            footer
        }
    }

    // MARK: Where the person is

    private var steps: [SetupStep] { model.steps }

    /// The step on screen; nil at the end.
    private var shown: SetupStep? {
        steps.first { $0.id == chosen } ?? steps.first { !$0.done }
    }

    private func number(_ step: SetupStep) -> Int {
        (steps.firstIndex { $0.id == step.id } ?? 0) + 1
    }

    /// Goes to the step before the one on screen, or from the end to the last step.
    private func back() {
        let index = shown.map(number).map { $0 - 1 } ?? steps.count
        if index > 0 { chosen = steps[index - 1].id }
    }

    private var page: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xl) {
            HStack(spacing: Tokens.Spacing.l) {
                RavenMark()
                    .frame(width: Look.ravenSide, height: Look.ravenSide)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    Text(shown == nil ? "All done" : "Set up Aviary").avStyle("dialogTitle")
                        .foregroundStyle(Color.av.textPrimary)
                    Text(
                        shown.map { "Step \(number($0)) of \(steps.count)" }
                            ?? (model.connectedAgentIds.isEmpty
                                ? "Connect an agent before your first run."
                                : "This Mac is ready. You can start a run.")
                    )
                    .avStyle("body").foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let step = shown {
                card(step)
                if step.id == .service {
                    NoteLine(
                        text: "Setup takes four short steps. You can close this window at any "
                            + "time and go on later with Setup in the Aviary menu.")
                }
            } else {
                summary
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: The end

    /// What was set up, each with a way back to its step.
    private var summary: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(steps) { step in
                if step.id != steps.first?.id { ListRowLine() }
                HStack(spacing: Tokens.Spacing.m) {
                    VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                        Text(step.title).avStyle("bodyStrong")
                            .foregroundStyle(Color.av.textPrimary)
                        Text(step.sentence).avStyle("caption")
                            .foregroundStyle(Color.av.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: Tokens.Spacing.s)
                    SetupStateMark(state: step.state)
                    if step.action != .none {
                        Button(Self.changeTitle(step)) {
                            chosen = step.id
                        }
                        .buttonStyle(.quietPill)
                        .fixedSize()
                        .accessibilityLabel("Go to \(step.title)")
                    }
                }
                .listRow()
            }
        }
        .pageCard()
    }

    private static func changeTitle(_ step: SetupStep) -> String {
        guard step.id == .signIn else { return "Go back" }
        return step.state == .done ? "Connect another" : "Connect an agent"
    }

    /// The buttons that move through Setup; the step's own action is in its card.
    private var footer: some View {
        HStack(spacing: Tokens.Spacing.s) {
            if shown.map({ number($0) > 1 }) ?? true {
                Button("Back") { back() }.buttonStyle(.quietPill)
            }
            Spacer(minLength: 0)
            Button("Check again") { checkAgain() }
                .buttonStyle(.secondaryPill(busy: checking))
            if let shown {
                if shown.done {
                    Button("Continue") { chosen = nil }
                        .buttonStyle(.primaryPill)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Finish later") { dismissWindow(id: SetupWindowID.scene) }
                        .buttonStyle(.secondaryPill)
                }
            } else {
                Button("Open Aviary") { openAviary() }.buttonStyle(.secondaryPill)
                Button("Start a first run") { startFirstRun() }
                    .buttonStyle(.primaryPill)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func checkAgain() {
        guard !checking else { return }
        checking = true
        Task {
            await model.refresh()
            checking = false
        }
    }

    // MARK: One step

    private static func symbol(_ id: SetupStepID) -> String {
        switch id {
        case .service: "gearshape.2"
        case .command: "terminal"
        case .signIn: "key"
        case .account: "person.crop.circle"
        }
    }

    /// Why the step is there, in one sentence.
    static func why(_ id: SetupStepID) -> String {
        switch id {
        case .service: "It starts and stops the virtual machines that your agents work in."
        case .command: "With it you can also start runs from Terminal, not only in this app."
        case .signIn:
            "An agent needs your account to work. One agent is enough to start; you can add the "
                + "others later."
        case .account: "An account at the server is optional."
        }
    }

    private func card(_ step: SetupStep) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            HStack(spacing: Tokens.Spacing.s) {
                Image(systemName: Self.symbol(step.id))
                    .font(.av(symbol: Tokens.SymbolSize.place))
                    .foregroundStyle(Color.av.textSecondary)
                    .accessibilityHidden(true)
                Text(step.title)
                    .avStyle("cardTitle").foregroundStyle(Color.av.textPrimary)
                Spacer(minLength: Tokens.Spacing.s)
                SetupStateMark(state: step.state)
            }
            Text(step.why ?? Self.why(step.id)).avStyle("body").foregroundStyle(
                Color.av.textPrimary
            )
            .fixedSize(horizontal: false, vertical: true)
            Text(step.sentence).avStyle("body").foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if case .failed(let reason) = step.state, reason != step.sentence {
                ResultLine(text: reason, tone: .failure)
            }
            // While the step has something to do, that is the filled button; then "Continue" is.
            actions(step, current: !step.done)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .pageCard()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            "Step \(number(step)), \(step.title), \(SetupStateMark.word(step.state))")
    }

    @ViewBuilder private func actions(_ step: SetupStep, current: Bool) -> some View {
        let failed: Bool = {
            if case .failed = step.state { return true }
            return false
        }()
        switch step.action {
        case .none:
            EmptyView()
        case .retryService:
            pill(SetupStateMark.tryAgain, primary: current) {
                Task { await model.retryService() }
            }
        case .installCommand:
            commandActions(step, current: current, failed: failed)
        case .signIn:
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                agentPicker
                // The ways show once the person picks an agent; none is picked at first.
                if model.signInAgentId != nil {
                    SignInWayRows(model: credentials, signIn: signIn)
                    // Shown with the ways, so the first view still fits without a scroll.
                    DesktopStepCard(model: desktopStep)
                }
                mcpLine
                if step.canSkip {
                    Button("Skip for now") {
                        chosen = nil
                        model.skipSignIn()
                    }
                    .buttonStyle(.secondaryPill)
                }
            }
        case .account:
            accountActions(step, current: current)
        }
    }

    /// Step 4: the account page in the browser, and signing in where the app can.
    private func accountActions(_ step: SetupStep, current: Bool) -> some View {
        let invite = model.accountInvite
        return VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            if !invite.canSignIn, invite.page != nil {
                Text(AccountInvite.signInLater)
                    .avStyle("caption").foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let reason = invite.noPageReason {
                Text(verbatim: reason)
                    .avStyle("body").foregroundStyle(Color.av.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: Tokens.Spacing.s) {
                if let page = invite.page {
                    pill(invite.buttonTitle, primary: current) {
                        chosen = .account
                        openPage(page)
                    }
                }
                if invite.canSignIn {
                    Button("Sign in") {
                        navigation.openSettings(.account)
                        MainWindowOpener.shared.show()
                    }
                    .buttonStyle(.secondaryPill)
                }
                if step.canSkip {
                    Button("Skip for now") {
                        chosen = nil
                        model.skipAccount()
                    }
                    .buttonStyle(.secondaryPill)
                }
            }
        }
    }

    private func openPage(_ page: URL) {
        #if canImport(AppKit)
            if NSWorkspace.shared.open(page) { model.openedAccountPage() }
        #endif
    }

    /// Step 2: what the installer writes, then the button that writes it. Nothing is written
    /// before the person presses it.
    @ViewBuilder private func commandActions(
        _ step: SetupStep, current: Bool, failed: Bool
    ) -> some View {
        let file = model.command?.startupFileShown ?? "~/.zshrc"
        if step.state != .skipped, let plan = model.commandPlan, !plan.isEmpty {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                ForEach(plan, id: \.path) { change in
                    Text(Self.shown(change.path, home: model.command?.home))
                        .avStyle("mono").foregroundStyle(Color.av.textSecondary)
                        .lineLimit(1).truncationMode(.middle).help(change.path)
                    let shell = model.command?.shell ?? "zsh"
                    if change.path.hasSuffix(CommandSetup.startupFile(shell: shell)) {
                        FixedValueField(change.lines.joined(separator: "\n"), monospaced: true)
                    }
                }
            }
        }
        HStack(spacing: Tokens.Spacing.s) {
            pill(
                failed ? SetupStateMark.tryAgain : "Add the aviary block to \(file)",
                primary: current, busy: step.state == .doing
            ) {
                // Stays on this step, so what happened is read before "Continue".
                chosen = step.id
                Task { await model.installCommand() }
            }
            if step.canSkip {
                Button("Skip") {
                    chosen = nil
                    model.skipCommand()
                }
                .buttonStyle(.secondaryPill)
            }
        }
        if step.canSkip {
            Text("You can add it later in Settings.")
                .avStyle("caption").foregroundStyle(Color.av.textSecondary)
        }
    }

    /// Step 3: every agent of the catalog, each with a done mark once
    /// connected. Picking one shows its sign-in ways below.
    private var agentPicker: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Tokens.Spacing.s) { agentChips }
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) { agentChips }
        }
    }

    private var agentChips: some View {
        ForEach(model.agents) { agent in
            let connected = model.isConnected(agent.id)
            Button {
                // The step stays while the person signs in, also once an agent is connected.
                chosen = .signIn
                model.pickSignInAgent(agent.id)
            } label: {
                HStack(spacing: Tokens.Spacing.xs) {
                    Image(systemName: connected ? Tokens.Icons.State.done.symbol : "circle")
                        .foregroundStyle(
                            connected ? Color.av.stateCompleted : Color.av.textSecondary)
                    Text(agent.title)
                }
            }
            .buttonStyle(.chip(selected: agent.id == model.signInAgentId))
            .accessibilityLabel(
                "\(agent.title), \(connected ? "connected" : "not connected")")
        }
    }

    static let mcpSentence =
        "MCP servers of this Mac stay off until you choose Copy or Connect for one on the "
        + "Context page."

    /// The MCP choice of an agent is the way of each server, which
    /// starts at Off. The daemon has no call to refuse reading the agent's MCP file, so Setup
    /// points to the Context page, where each server's way is chosen.
    private var mcpLine: some View {
        HStack(spacing: Tokens.Spacing.m) {
            Text(Self.mcpSentence)
                .avStyle("caption").foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Open Context") { show(.context) }
                .buttonStyle(.quietPill)
                .fixedSize()
                .accessibilityHint("Opens the Context page in the main window.")
        }
    }

    /// A path with `~` for the home folder.
    private static func shown(_ path: String, home: URL?) -> String {
        guard let home, path.hasPrefix(home.path + "/") else { return path }
        return "~" + path.dropFirst(home.path.count)
    }

    /// The main action of the current step is the primary pill; every other is secondary.
    @ViewBuilder private func pill(
        _ title: String, primary: Bool, busy: Bool = false, action: @escaping () -> Void
    ) -> some View {
        if primary {
            Button(title, action: action).buttonStyle(.primaryPill(busy: busy))
        } else {
            Button(title, action: action).buttonStyle(.secondaryPill(busy: busy))
        }
    }

    /// "Open Aviary": the main window opens on Runs and Setup closes, so only one
    /// window is left in front.
    private func openAviary() {
        show(.runs)
        dismissWindow(id: SetupWindowID.scene)
    }

    /// Opens New Run in the main window; Setup closes.
    private func startFirstRun() {
        openAviary()
        model.app.newRunShown = true
    }

    private func show(_ page: SidebarPage) {
        navigation.page = page
        openWindow(id: AppWindow.main)
        #if canImport(AppKit)
            NSApp.activate(ignoringOtherApps: true)
        #endif
    }
}

/// The state mark of a setup step: done, doing, failed, to do or skipped.
struct SetupStateMark: View {
    let state: SetupStepState

    static let tryAgain = "Try again"

    static func word(_ state: SetupStepState) -> String {
        switch state {
        case .done: "Done"
        case .doing: "Working"
        case .failed: "Failed"
        case .toDo: "To do"
        case .skipped: "Skipped"
        }
    }

    var body: some View {
        HStack(spacing: Tokens.Spacing.xs) {
            switch state {
            case .doing:
                ProgressView().controlSize(.small)
            case .done:
                Image(systemName: "checkmark.circle").foregroundStyle(Color.av.stateRunning)
            case .failed:
                Image(systemName: Tokens.Icons.State.failed.symbol).foregroundStyle(
                    Color.av.degraded)
            case .toDo:
                Image(systemName: "circle").foregroundStyle(Color.av.textSecondary)
            case .skipped:
                Image(systemName: "arrow.uturn.forward.circle").foregroundStyle(
                    Color.av.textSecondary)
            }
            Text(Self.word(state)).avStyle("caption").foregroundStyle(Color.av.textPrimary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.word(state))
    }
}
