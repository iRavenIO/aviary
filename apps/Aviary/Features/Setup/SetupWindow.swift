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

/// The Setup window (plan M6b, ruling P6): four rows, each with a state mark, one sentence and
/// the one action that completes it.
struct SetupWindow: View {
    let model: SetupModel
    let navigation: AppNavigation
    /// The credential step's ways: the same rows as Settings, so the setup command runs here.
    @State private var credentials: CredentialsModel
    @State private var signIn: SignInSetupModel
    @Environment(\.openWindow) private var openWindow
    @AppStorage(SetupModel.hideAtLaunchKey) private var hideAtLaunch = false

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
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            Text("Setup").avStyle("title").foregroundStyle(Color.av.textPrimary)
            Text(
                model.allDone
                    ? "Everything is ready. You can start a run."
                    : "These steps make a new Mac ready for the first run."
            )
            .avStyle("caption").foregroundStyle(Color.av.textSecondary)
            ForEach(model.steps) { row($0) }
            HStack {
                Toggle("Do not show at launch", isOn: $hideAtLaunch)
                Spacer()
                Button("Check again") { Task { await model.refresh() } }
            }
        }
    }

    private func row(_ step: SetupStep) -> some View {
        HStack(alignment: .top, spacing: Tokens.Spacing.m) {
            Image(systemName: step.done ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(step.done ? Color.av.textPrimary : Color.av.textSecondary)
                .accessibilityLabel(step.done ? "Done" : "Not done")
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                Text(step.title).avStyle("bodyStrong").foregroundStyle(Color.av.textPrimary)
                Text(step.sentence).avStyle("caption").foregroundStyle(Color.av.textSecondary)
                if step.id == .credential {
                    SignInWayRows(model: credentials, signIn: signIn)
                } else {
                    action(step.action)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(Tokens.Spacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.av.bgCard, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
    }

    @ViewBuilder private func action(_ action: SetupAction) -> some View {
        switch action {
        case .none: EmptyView()
        case .openImages: Button("Open Images") { show(.images) }
        case .openCredentials: Button("Open Settings") { show(.settings) }
        case .command(let text):
            HStack {
                Text(text).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                Button("Copy") { copy(text) }
            }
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
