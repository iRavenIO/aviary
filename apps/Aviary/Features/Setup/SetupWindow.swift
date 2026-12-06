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

/// The Setup window's default size. The height is the measured height of the first view (every
/// step, no agent picked, the installer's plan shown) at this width, so it opens with no
/// scroll, and it still fits a 13-inch screen with the title bar (`SetupWindowFitTests`).
enum SetupWindowSize {
    static let width = 560.0
    static let height = 770.0
}

/// The first-launch setup (plan M6b, ruling P6; owner's review of 6 December 2026, B2): one
/// short flow of three steps. It builds no image (C64, point 22): the first run of an agent does. Each step shows its state (done, doing, or failed with the reason
/// and "Try again"), one sentence and the one action that completes it. Nothing asks for an
/// administrator password.
struct SetupWindow: View {
    let model: SetupModel
    let navigation: AppNavigation
    /// The ways of the agent the "Connect agents" step shows: the same rows as Settings, so the
    /// setup command runs here.
    @State private var credentials: CredentialsModel
    @State private var signIn: SignInSetupModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    /// "Check again" is running (G9: the button turns busy until the steps are read).
    @State private var checking = false

    /// Spec is silent: the raven's side.
    private enum Look {
        static let ravenSide = 64.0
    }

    init(model: SetupModel, navigation: AppNavigation) {
        self.model = model
        self.navigation = navigation
        let made = model.makeCredentialsModel()
        _credentials = State(initialValue: made)
        _signIn = State(
            initialValue: SignInSetupModel(host: LiveSignInHostCommand(), sink: made))
    }

    var body: some View {
        ScrollView {
            content
        }
        .padding(Tokens.Spacing.contentPadding)
        .frame(minWidth: 520, minHeight: 420, alignment: .topLeading)
        .background(Color.av.bgWindow)
        .task {
            // The window can open the main window from here on (B1).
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
        // The step shows the ways of the agent picked in its list.
        .onChange(of: model.signInAgentId) {
            credentials.discardForm()
            let made = model.makeCredentialsModel()
            credentials = made
            signIn = SignInSetupModel(host: LiveSignInHostCommand(), sink: made)
            Task { await made.refresh() }
        }
    }

    /// The steps without the scroll view, so a render test can draw them.
    var content: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            VStack(spacing: Tokens.Spacing.s) {
                RavenMark()
                    .frame(width: Look.ravenSide, height: Look.ravenSide)
                    .accessibilityHidden(true)
                Text("Set up Aviary").avStyle("title").foregroundStyle(Color.av.textPrimary)
                Text(
                    model.allDone
                        ? "Everything is ready. You can start a run."
                        : "Three short steps make this Mac ready for the first run."
                )
                .avStyle("caption").foregroundStyle(Color.av.textSecondary)
                .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            ForEach(Array(model.steps.enumerated()), id: \.element.id) { index, step in
                row(step, number: index + 1)
            }
            HStack {
                Spacer()
                Button("Check again") { checkAgain() }
                    .buttonStyle(.secondaryPill(busy: checking))
                if model.allDone {
                    Button("Open Aviary") { openAviary() }
                        .buttonStyle(.primaryPill)
                }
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

    /// The first step that is not done; its main action is the primary pill.
    private var currentStepId: SetupStepID? {
        model.steps.first { !$0.done }?.id
    }

    private static func symbol(_ id: SetupStepID) -> String {
        switch id {
        case .service: "gearshape.2"
        case .command: "terminal"
        case .signIn: "key"
        }
    }

    private static func tint(_ id: SetupStepID) -> CategoryTint {
        switch id {
        case .service: .blue
        case .command: .slate
        case .signIn: .amber
        }
    }

    private func row(_ step: SetupStep, number: Int) -> some View {
        let current = step.id == currentStepId
        return HStack(alignment: .top, spacing: Tokens.Spacing.m) {
            IconTile(symbol: Self.symbol(step.id), tint: Self.tint(step.id))
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                HStack(spacing: Tokens.Spacing.s) {
                    Text("\(number). \(step.title)")
                        .avStyle("bodyStrong").foregroundStyle(Color.av.textPrimary)
                    Spacer(minLength: Tokens.Spacing.s)
                    SetupStateMark(state: step.state)
                }
                Text(step.sentence).avStyle("caption").foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if case .failed(let reason) = step.state, reason != step.sentence {
                    ResultLine(text: reason, tone: .failure)
                }
                actions(step, current: current)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .pageCard()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Step \(number), \(step.title), \(SetupStateMark.word(step.state))")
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
                }
                mcpLine
                if step.canSkip {
                    Button("Skip for now") { model.skipSignIn() }
                        .buttonStyle(.secondaryPill)
                }
            }
        }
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
                        .avStyle("caption").foregroundStyle(Color.av.textSecondary)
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
            ) { Task { await model.installCommand() } }
            if step.canSkip {
                Button("Skip") { model.skipCommand() }.buttonStyle(.secondaryPill)
            }
        }
        if step.canSkip {
            Text("You can add it later in Settings.")
                .avStyle("caption").foregroundStyle(Color.av.textSecondary)
        }
    }

    /// Step 3 (C64, point 22): every agent of the catalog, each with a done mark once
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
                model.pickSignInAgent(agent.id)
            } label: {
                HStack(spacing: Tokens.Spacing.xs) {
                    Image(systemName: connected ? "checkmark.circle.fill" : "circle")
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

    /// Point 22 with point 19: the MCP choice of an agent is the way of each server, which
    /// starts at Off. The daemon has no call to refuse reading the agent's MCP file, so Setup
    /// points to the Context page, where each server's way is chosen.
    private var mcpLine: some View {
        HStack(spacing: Tokens.Spacing.s) {
            Text(Self.mcpSentence)
                .avStyle("caption").foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Open Context") { show(.context) }
                .buttonStyle(.secondaryPill)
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

    /// "Open Aviary" (C64): the main window opens on Runs and Setup closes, so only one
    /// window is left in front.
    private func openAviary() {
        show(.runs)
        dismissWindow(id: SetupWindowID.scene)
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
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.av.stateCompleted)
            case .failed:
                Image(systemName: "xmark.octagon.fill").foregroundStyle(Color.av.stateFailed)
            case .toDo:
                Image(systemName: "circle").foregroundStyle(Color.av.textSecondary)
            case .skipped:
                Image(systemName: "arrow.uturn.forward.circle").foregroundStyle(
                    Color.av.textSecondary)
            }
            Text(Self.word(state)).avStyle("caption").foregroundStyle(Color.av.textSecondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.word(state))
    }
}
