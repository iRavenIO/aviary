import AppKit
import AviaryAppCore
import SwiftUI

/// App entry point: the main window and the menu bar item. The app makes
/// the one model, starts it at launch and shuts it down at quit.
@main
struct AviaryApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model: AppModel
    @State private var navigation: AppNavigation
    @State private var setup: SetupModel
    /// What this launch shows; nil in a test host.
    private let launch: LaunchSurface?

    @MainActor init() {
        let made = AppModel.live(
            bundle: .main, environment: ProcessInfo.processInfo.environment)
        _model = State(initialValue: made)
        Self.addAccount(to: made)
        // The wrapper sits in the configuration root; setup step 2 runs its `shims install`.
        let wrapper: URL? =
            made.configRootPath.isEmpty
            ? nil
            : CommandWrapper.location(root: URL(fileURLWithPath: made.configRootPath))
        let environment = ProcessInfo.processInfo.environment
        let command = wrapper.map {
            CommandSetup(
                program: $0, home: FileManager.default.homeDirectoryForCurrentUser,
                shell: CommandSetup.shell(environment: environment),
                runner: CommandSetup.liveRunner)
        }
        let setupModel = SetupModel(
            app: made, client: made.changesClient as? any CredentialsClient, command: command)
        _setup = State(initialValue: setupModel)
        // What opens at launch. A test host opens no Setup window and keeps the old start.
        let testing = environment["XCTestConfigurationFilePath"] != nil
        let surface: LaunchSurface? = testing ? nil : LaunchRule.atLaunch(defaults: .standard)
        launch = surface
        AppDelegate.launchSurface = surface
        AppDelegate.setup = setupModel
        let nav = AppNavigation(defaults: .standard)
        _navigation = State(initialValue: nav)
        AppDelegate.model = made
        AppDelegate.navigation = nav
    }

    /// ADR 0015: the account, over the daemon. A test host has none.
    @MainActor private static func addAccount(to model: AppModel) {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
            let client = model.changesClient as? any ServerPolicyClient,
            !model.configFilePath.isEmpty
        else { return }
        model.account = AccountModel(
            client: client, configPath: model.configFilePath, defaults: .standard,
            makeSession: { [weak model] info in
                // The model and its account live as long as the app.
                let account = model?.account
                let path = model?.configFilePath ?? ""
                return AccountAdapter.make(info, client: client, configPath: path) {
                    await account?.policyChanged()
                }
            })
        // An administrator's change, or a session that ended, is seen when the app comes to the front.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak model] _ in
            Task { @MainActor in await model?.account?.policyChanged() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak model] _ in
            Task { @MainActor in await model?.account?.wake() }
        }
    }

    var body: some Scene {
        // One window: opening it again brings the existing one to the front.
        Window("Aviary", id: AppWindow.main) {
            RootView(model: model, navigation: navigation)
                // `aviary://review/<run-id>` opens the Review window of that run.
                .modifier(ReviewURLOpener())
                // Not in a test host, which must not write the app's preferences.
                .background {
                    if launch != nil {
                        MainWindowFrame(store: WindowFrameStore(defaults: .standard))
                    }
                }
        }
        // The main window never opens by itself at launch; the panel or Setup does.
        .defaultLaunchBehavior(launch == nil ? .automatic : .suppressed)
        .restorationBehavior(launch == nil ? .automatic : .disabled)
        .defaultSize(width: 1280, height: 800)
        .windowResizability(.contentMinSize)
        .windowStyle(.hiddenTitleBar)

        // The Setup window, opened from the app menu, or at the first launch and
        // any launch while setup is not finished.
        Window("Setup", id: SetupWindowID.scene) {
            SetupWindow(model: setup, navigation: navigation)
                .environment(\.closedKeys, model.closedKeys)
        }
        .defaultLaunchBehavior(launch == .setup ? .presented : .suppressed)
        .restorationBehavior(.disabled)
        .defaultSize(width: SetupWindowSize.width, height: SetupWindowSize.height)
        .commands {
            CommandGroup(after: .appInfo) { SetupMenuItem() }
            CommandGroup(replacing: .appSettings) {
                Button("Settings\u{2026}") {
                    if navigation.page != .settings { navigation.openSettings() }
                    MainWindowOpener.shared.show()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            // Group N: File > New Run opens the Runs page with the New Run sheet.
            CommandGroup(replacing: .newItem) {
                Button("New Run\u{2026}") {
                    navigation.page = .runs
                    model.newRunShown = true
                    MainWindowOpener.shared.show()
                }
                .keyboardShortcut("n", modifiers: .command)
            }
        }

        // The Review window, one per run.
        WindowGroup("Review changes", id: ReviewWindowID.scene, for: String.self) { $runId in
            ReviewWindowRoot(appModel: model, runId: runId)
        }
        .defaultSize(width: ReviewWindowID.width, height: ReviewWindowID.height)
    }
}

/// The "Setup" item of the app menu. SwiftUI builds the menu at launch, before any window, so
/// its `openWindow` is also the one the panel and the menu bar item use to open the main window
/// when no window was opened yet (`MainWindowOpener`).
private struct SetupMenuItem: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        let _ = MainWindowOpener.shared.capture(openWindow)
        Button("Setup\u{2026}") { openWindow(id: SetupWindowID.scene) }
    }
}

/// Starts the model at launch and holds quit until the model has shut down.
@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    static var model: AppModel?
    static var navigation: AppNavigation?
    static var setup: SetupModel?
    /// What this launch shows; nil in a test host.
    static var launchSurface: LaunchSurface?
    private var statusItem: StatusItemController?
    private var policyWatcher: ActivationPolicyWatcher?
    private var lockWatcher: LockWatcher?

    /// Longest wait for `shutdown()` before the app quits anyway.
    /// Above the worst case of `shutdown()`: 10 s for a build child, 20 s for the daemon's own
    /// exit, 25 s for the label to go.
    private static let shutdownLimit: UInt64 = 60_000_000_000
    private var terminating = false
    private var quitSignals: [DispatchSourceSignal] = []

    /// Asks the main run loop to quit the app. Called on a background queue.
    nonisolated private static func quitFromSignal() {
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
            MainActor.assumeIsolated { NSApp.terminate(nil) }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // These signals take the same way out as Quit, so `kill`, Control-C and a closed
        // terminal also remove the background service.
        for number in [SIGTERM, SIGINT, SIGHUP] {
            signal(number, SIG_IGN)
            // Not on the main queue: `terminate` waits in a nested run loop for the shutdown,
            // and a nested run loop does not serve the main queue from inside one of its own
            // blocks. A run loop block has no such limit.
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { @Sendable in AppDelegate.quitFromSignal() }
            source.resume()
            quitSignals.append(source)
        }
        guard let model = Self.model else { return }
        // A test host starts the app too; it makes no menu bar item and keeps the Dock icon.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            if let navigation = Self.navigation {
                statusItem = StatusItemController(
                    model: model, navigation: navigation, setup: Self.setup)
            }
            policyWatcher = ActivationPolicyWatcher()
            lockWatcher = LockWatcher(lock: model.actionLock)
            UserDefaults.standard.set(true, forKey: LaunchRule.launchedBeforeKey)
            if Self.launchSurface == .panel {
                // After this turn of the run loop, so the menu bar item has its place.
                DispatchQueue.main.async { [weak self] in self?.statusItem?.showPanel() }
            }
        }
        Task { await model.start() }
    }

    /// A Dock click, or opening Aviary again from Finder or Spotlight, shows the panel and
    /// not the main window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        // A test host has no menu bar item and keeps the old behaviour.
        guard let statusItem else { return true }
        statusItem.showPanel()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model = Self.model else { return .terminateNow }
        if terminating { return .terminateLater }
        terminating = true
        var replied = false
        let reply = {
            guard !replied else { return }
            replied = true
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        Task { @MainActor in
            await model.shutdown()
            reply()
        }
        // Safety net: reply even if shutdown never returns.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: Self.shutdownLimit)
            reply()
        }
        return .terminateLater
    }
}
