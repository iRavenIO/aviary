import AppKit
import AviaryAppCore
import SwiftUI

/// App entry point (spec 4.5, 5.1, 5.17): the main window and the menu bar item. The app makes
/// the one model, starts it at launch and shuts it down at quit (ruling S6).
@main
struct AviaryApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model: AppModel
    @State private var navigation: AppNavigation
    @State private var setup: SetupModel

    @MainActor init() {
        let made = AppModel.live(
            bundle: .main, environment: ProcessInfo.processInfo.environment)
        _model = State(initialValue: made)
        // The wrapper sits in the configuration root; the link is the one the Setup window asks for.
        let wrapper: URL? =
            made.configRootPath.isEmpty
            ? nil
            : CommandWrapper.location(root: URL(fileURLWithPath: made.configRootPath))
        let link = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/bin/aviary")
        _setup = State(
            initialValue: SetupModel(
                app: made, client: made.changesClient as? any CredentialsClient,
                wrapper: wrapper, link: link))
        let nav = AppNavigation()
        _navigation = State(initialValue: nav)
        AppDelegate.model = made
        AppDelegate.navigation = nav
    }

    var body: some Scene {
        // One window: opening it again brings the existing one to the front.
        Window("Aviary", id: AppWindow.main) {
            RootView(model: model, navigation: navigation)
                // `aviary://review/<run-id>` opens the Review window of that run (ruling H28).
                .modifier(ReviewURLOpener())
                // Opens the Setup window at the real start when a step is not done.
                .modifier(SetupLauncher(app: model, setup: setup))
        }
        .defaultSize(width: 1280, height: 800)
        .windowResizability(.contentMinSize)
        .windowStyle(.hiddenTitleBar)

        // The Setup window (plan M6b), opened from the app menu or at launch.
        Window("Setup", id: SetupWindowID.scene) {
            SetupWindow(model: setup, navigation: navigation)
        }
        .defaultSize(width: 560, height: 480)
        .commands {
            CommandGroup(after: .appInfo) { SetupMenuItem() }
        }

        // The Review window (spec 5.12), one per run.
        WindowGroup("Review changes", id: ReviewWindowID.scene, for: String.self) { $runId in
            ReviewWindowRoot(appModel: model, runId: runId)
        }
        .defaultSize(width: ReviewWindowID.width, height: ReviewWindowID.height)
    }
}

/// The "Setup" item of the app menu.
private struct SetupMenuItem: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Setup\u{2026}") { openWindow(id: SetupWindowID.scene) }
    }
}

/// Starts the model at launch and holds quit until the model has shut down.
@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    static var model: AppModel?
    static var navigation: AppNavigation?
    private var statusItem: StatusItemController?
    private var policyWatcher: ActivationPolicyWatcher?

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
                statusItem = StatusItemController(model: model, navigation: navigation)
            }
            policyWatcher = ActivationPolicyWatcher()
        }
        Task { await model.start() }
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
