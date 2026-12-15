import AppKit
import AviaryTelemetry
import Foundation
import Synchronization

/// Opens an app in the background. Tests pass a fake.
protocol AppOpening: Sendable {
    func openInBackground(appAt url: URL)
}

/// The real opener: `NSWorkspace` with `activates = false`, so the person's terminal keeps the
/// keyboard.
struct WorkspaceAppOpener: AppOpening {
    func openInBackground(appAt url: URL) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, _ in }
    }
}

/// Shared folder plan, W7: a request is only seen when the app runs. When a request is raised
/// and no client listed the requests in the last `listedWithin`, the app is opened in the
/// background, at most once per `minimumGap`. Without an app location it does nothing.
final class AppWaker: Sendable {
    static let listedWithin: Duration = .seconds(5)
    static let minimumGap: Duration = .seconds(30)

    private let appURL: URL?
    private let opener: any AppOpening
    private let clock: any TelemetryClock
    private let state = Mutex(State())

    private struct State {
        var lastListed: Duration?
        var lastOpened: Duration?
    }

    /// - Parameter appContents: the folder given with `--app-contents`; nil when absent. Only a
    ///   folder named `Contents` inside a `.app` counts.
    init(
        appContents: URL?, opener: any AppOpening = WorkspaceAppOpener(),
        clock: any TelemetryClock = SuspendingTelemetryClock()
    ) {
        let app = appContents?.standardizedFileURL.deletingLastPathComponent()
        if let appContents, appContents.lastPathComponent == "Contents",
            app?.pathExtension == "app"
        {
            appURL = app
        } else {
            appURL = nil
        }
        self.opener = opener
        self.clock = clock
    }

    /// A client asked for the open requests.
    func listed() {
        let now = clock.now()
        state.withLock { $0.lastListed = now }
    }

    /// A request was raised. Returns true when the app was opened.
    @discardableResult
    func raised() -> Bool {
        guard let appURL else { return false }
        let now = clock.now()
        let open = state.withLock { s -> Bool in
            if let last = s.lastListed, now - last < Self.listedWithin { return false }
            if let last = s.lastOpened, now - last < Self.minimumGap { return false }
            s.lastOpened = now
            return true
        }
        if open { opener.openInBackground(appAt: appURL) }
        return open
    }
}
