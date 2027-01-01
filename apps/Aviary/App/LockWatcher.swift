import AppKit
import AviaryAppCore

/// Closes the lock when the person leaves the Mac: the screen is locked, the Mac goes to sleep or
/// another user comes to the screen. A quit ends the service, and the lock with it.
@MainActor
final class LockWatcher {
    private var tokens: [(NotificationCenter, any NSObjectProtocol)] = []

    init(lock: ActionLockModel) {
        let workspace = NSWorkspace.shared.notificationCenter
        let places: [(NotificationCenter, Notification.Name)] = [
            (DistributedNotificationCenter.default(), .init("com.apple.screenIsLocked")),
            (workspace, NSWorkspace.willSleepNotification),
            (workspace, NSWorkspace.sessionDidResignActiveNotification),
        ]
        tokens = places.map { center, name in
            (
                center,
                center.addObserver(forName: name, object: nil, queue: .main) { _ in
                    Task { @MainActor in await lock.lock() }
                }
            )
        }
    }
}
