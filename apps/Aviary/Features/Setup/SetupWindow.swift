import AviaryAppCore
import AviaryDesignSystem
import SwiftUI

#if canImport(AppKit)
    import AppKit
#endif

/// The id of the Setup window.
enum SetupWindowID {
    static let scene = "setup"
}

/// The Setup window (plan M6b, ruling P6): rows, each with a state mark, one sentence and
/// the one action that completes it.
struct SetupWindow: View {
    let model: SetupModel
    let navigation: AppNavigation
    /// The credential step's ways: the same rows as Settings, so the setup command runs here.
    @State private var credentials: CredentialsModel
    @State private var signIn: SignInSetupModel
    @Environment(\.openWindow) private var openWindow
    @AppStorage(SetupModel.hideAtLaunchKey) private var hideAtLaunch = false
    /// "Check again" is running (G9: the button turns busy until the steps are read).
    @State private var checking = false

    /// The sizes of Preen's first-launch look. Spec is silent: the raven's side.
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
        .frame(minWidth: 520, minHeight: 360, alignment: .topLeading)
        .background(Color.av.bgWindow)
        .task {
            // Look again every few seconds while the window is open.
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
        .task { await credentials.refresh() }
        // A typed token is not kept when the window closes.
        .onDisappear { credentials.discardForm() }
        // The credential step shows the ways of the chosen agent.
        .onChange(of: model.chosenAgentId) {
            credentials.discardForm()
            let made = model.makeCredentialsModel()
            credentials = made
            signIn = SignInSetupModel(host: LiveSignInHostCommand(), sink: made)
            Task { await made.refresh() }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            // Preen's first-launch look: the raven on top, the title and one sentence under it.
            VStack(spacing: Tokens.Spacing.s) {
                RavenMark()
                    .frame(width: Look.ravenSide, height: Look.ravenSide)
                    .padding(.vertical, Tokens.Spacing.s)
                Text("Setup").avStyle("title").foregroundStyle(Color.av.textPrimary)
                Text(
                    model.allDone
                        ? "Everything is ready. You can start a run."
                        : "These steps make a new Mac ready for the first run."
                )
                .avStyle("caption").foregroundStyle(Color.av.textSecondary)
                .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            // G9: the first check is still running, so the steps are not known yet.
            if model.isChecking && model.credentials == nil && !model.credentialCheckFailed {
                LoadingStateView(sentence: "Checking this Mac.")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach(model.steps) { row($0) }
            HStack {
                Toggle("Do not show at launch", isOn: $hideAtLaunch)
                    .toggleStyle(.aviary)
                Spacer()
                Button("Check again") { checkAgain() }
                    .buttonStyle(.secondaryPill(busy: checking))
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
        model.steps.first { !$0.done && !$0.blocked }?.id
    }

    private func isCurrent(_ step: SetupStep) -> Bool { step.id == currentStepId }

    private static func symbol(_ id: SetupStepID) -> String {
        switch id {
        case .agent: "person.crop.circle"
        case .service: "gearshape.2"
        case .baseImage: "shippingbox"
        case .credential: "key"
        case .command: "terminal"
        }
    }

    private static func tint(_ id: SetupStepID) -> CategoryTint {
        switch id {
        case .agent: .violet
        case .service: .blue
        case .baseImage: .teal
        case .credential: .amber
        case .command: .slate
        }
    }

    private func row(_ step: SetupStep) -> some View {
        HStack(alignment: .top, spacing: Tokens.Spacing.m) {
            IconTile(symbol: Self.symbol(step.id), tint: Self.tint(step.id))
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                HStack(spacing: Tokens.Spacing.s) {
                    Text(step.title).avStyle("bodyStrong").foregroundStyle(Color.av.textPrimary)
                    Spacer(minLength: Tokens.Spacing.s)
                    Image(systemName: step.done ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(
                            step.done ? Color.av.stateCompleted : Color.av.textSecondary
                        )
                        .accessibilityLabel(step.done ? "Done" : "Not done")
                }
                Text(step.sentence).avStyle("caption").foregroundStyle(Color.av.textSecondary)
                if step.id == .agent {
                    agentChoice(step)
                } else if step.id == .credential {
                    SignInWayRows(model: credentials, signIn: signIn)
                        .disabled(step.blocked)
                } else {
                    action(step.action, primary: isCurrent(step)).disabled(step.blocked)
                }
                if step.blocked {
                    Text(SetupModel.chooseFirstSentence)
                        .avStyle("caption").foregroundStyle(Color.av.textSecondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .pageCard()
    }

    /// The agent list with one selected, and the button that keeps the choice.
    @ViewBuilder private func agentChoice(_ step: SetupStep) -> some View {
        @Bindable var bound = model
        let selected = model.agents.first { $0.id == model.selectedAgentId }
        if model.agents.count > 1 {
            // A choice among a few: one chip per agent, the chosen one selected.
            HStack(spacing: Tokens.Spacing.s) {
                ForEach(model.agents) { agent in
                    let chosen = agent.id == model.selectedAgentId
                    Button(agent.title) { bound.selectedAgentId = agent.id }
                        .buttonStyle(.chip(selected: chosen))
                        .accessibilityAddTraits(chosen ? .isSelected : [])
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Agent")
        } else if let only = model.agents.first {
            Text(only.title).avStyle("body").foregroundStyle(Color.av.textPrimary)
        }
        if let selected, !step.done || model.chosenAgentId != selected.id {
            pill("Use \(selected.title)", primary: isCurrent(step)) {
                model.useSelectedAgent()
            }
        }
    }

    @ViewBuilder private func action(_ action: SetupAction, primary: Bool) -> some View {
        switch action {
        case .none: EmptyView()
        case .openImages: pill("Open Images", primary: primary) { show(.images) }
        case .openCredentials: pill("Open Settings", primary: primary) { show(.settings) }
        case .chooseAgent: EmptyView()
        case .command(let text):
            HStack(spacing: Tokens.Spacing.s) {
                // A value to copy, not to edit: a fixed field, not a look-alike of an input.
                FixedValueField(text, monospaced: true)
                pill("Copy", primary: primary) { copy(text) }
            }
        }
    }

    /// The main action of the current step is the primary pill; every other is secondary.
    @ViewBuilder private func pill(
        _ title: String, primary: Bool, action: @escaping () -> Void
    ) -> some View {
        if primary {
            Button(title, action: action).buttonStyle(.primaryPill)
        } else {
            Button(title, action: action).buttonStyle(.secondaryPill)
        }
    }

    private func show(_ page: SidebarPage) {
        navigation.page = page
        openWindow(id: AppWindow.main)
        #if canImport(AppKit)
            NSApp.activate(ignoringOtherApps: true)
        #endif
    }

    private func copy(_ text: String) {
        #if canImport(AppKit)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}

/// Opens the Setup window once, at the real app start, when a step is not done. Nothing but
/// `AviaryApp` applies it, so tests and render fixtures never open the window by themselves.
struct SetupLauncher: ViewModifier {
    let app: AppModel
    let setup: SetupModel
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.task {
            // Once per launch: this task runs again whenever the main window appears.
            guard !setup.launchHandled else { return }
            setup.launchHandled = true
            // A test host starts the app too; it must not open a window.
            guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
            else { return }
            // Wait up to 30 seconds for the service to answer, then look at the steps once.
            for _ in 0..<60 where app.service == .starting {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            await setup.refresh()
            let hide = UserDefaults.standard.bool(forKey: SetupModel.hideAtLaunchKey)
            if SetupModel.shouldOpenAtLaunch(
                steps: setup.steps, hideAtLaunch: hide, alreadyHandled: false)
            {
                openWindow(id: SetupWindowID.scene)
            }
        }
    }
}
