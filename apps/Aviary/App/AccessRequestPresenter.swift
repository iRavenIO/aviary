import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import Observation
import SwiftUI
import UserNotifications

/// Receives the notification's answers and clicks. It copies plain strings out of the response
/// and hands them to the main actor, so no framework object crosses an isolation boundary.
final class AccessNotificationResponder: NSObject, UNUserNotificationCenterDelegate,
    @unchecked Sendable
{
    /// (action identifier, request id); the default action is `UNNotificationDefaultActionIdentifier`.
    let onAction: @MainActor @Sendable (String, String?) -> Void

    init(onAction: @escaping @MainActor @Sendable (String, String?) -> Void) {
        self.onAction = onAction
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping @Sendable () -> Void
    ) {
        let action = response.actionIdentifier
        let id = response.notification.request.content.userInfo["id"] as? String
        let handler = onAction
        Task { @MainActor in
            handler(action, id)
            completionHandler()
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler:
            @escaping @Sendable (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }
}

/// Shows a new access request without the person looking for it. A
/// non-activating panel under the menu bar icon (the terminal keeps the keyboard) and a macOS
/// notification with the answers the kind allows. Without notification rights the panel is
/// used alone.
@MainActor final class AccessRequestPresenter {
    private let model: AppModel
    /// The menu bar item's frame on the screen; nil when it has none.
    private let anchor: () -> NSRect?
    private var panel: NSPanel?
    private var host: NSHostingView<AccessRequestPanelRoot>?
    private var seen = AccessSeenSet()
    private var posted: Set<String> = []
    /// nil until the first request asked for it.
    private var authorization: Bool?
    private var asking = false
    private var responder: AccessNotificationResponder?

    init(model: AppModel, anchor: @escaping () -> NSRect?) {
        self.model = model
        self.anchor = anchor
        let responder = AccessNotificationResponder { [weak self] action, id in
            self?.handle(action: action, id: id)
        }
        self.responder = responder
        UNUserNotificationCenter.current().delegate = responder
        refresh()
    }

    var isShown: Bool { panel?.isVisible ?? false }

    func toggle() {
        if isShown { hide() } else { show() }
    }

    func show() {
        guard model.access.hasOpen else { return }
        let panel = self.panel ?? makePanel()
        resize()
        panel.orderFrontRegardless()
        tellGate(panel)
    }

    func hide() {
        guard let panel else { return }
        panel.orderOut(nil)
        tellGate(panel)
    }

    /// The panel keeps its view while it is hidden, so the question in it must start its reading
    /// time again.
    private func tellGate(_ panel: NSPanel) {
        NotificationCenter.default.post(name: .aviaryWindowShownOrHidden, object: panel)
    }

    // MARK: - Following the queue

    private func refresh() {
        let open = withObservationTracking {
            model.access.queue
        } onChange: { [weak self] in
            Task { @MainActor in self?.refresh() }
        }
        let fresh = seen.fresh(open)
        // Notifications of requests that are no longer open go away.
        let ids = Set(open.map(\.id))
        let gone = posted.subtracting(ids)
        if !gone.isEmpty {
            UNUserNotificationCenter.current().removeDeliveredNotifications(
                withIdentifiers: Array(gone))
            posted.subtract(gone)
        }
        if open.isEmpty {
            hide()
            return
        }
        if fresh.isEmpty {
            if isShown { resize() }
            return
        }
        show()
        for request in fresh { notify(request) }
    }

    // MARK: - The panel

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: AccessRequestPanel.width, height: 200),
            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isFloatingPanel = true
        panel.hasShadow = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: AccessRequestPanelRoot(model: model))
        host.wantsLayer = true
        host.layer?.cornerRadius = Tokens.Radius.dialog
        host.layer?.masksToBounds = true
        panel.contentView = host
        self.host = host
        self.panel = panel
        return panel
    }

    /// Fits the panel to its content and puts it under the icon, inside the screen.
    private func resize() {
        guard let panel, let host else { return }
        let size = host.fittingSize
        guard size.width > 0, size.height > 0 else { return }
        var origin = NSPoint(x: 0, y: 0)
        if let icon = anchor() {
            origin = NSPoint(x: icon.midX - size.width / 2, y: icon.minY - size.height - 4)
            if let frame = (NSScreen.screens.first { $0.frame.intersects(icon) } ?? NSScreen.main)?
                .visibleFrame
            {
                origin.x = min(max(origin.x, frame.minX + 8), frame.maxX - size.width - 8)
                origin.y = max(origin.y, frame.minY + 8)
            }
        } else if let frame = NSScreen.main?.visibleFrame {
            origin = NSPoint(x: frame.maxX - size.width - 8, y: frame.maxY - size.height - 8)
        }
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
    }

    // MARK: - The notification

    private func notify(_ request: AccessRequest) {
        let center = UNUserNotificationCenter.current()
        switch authorization {
        case false:
            return
        case true:
            post(request)
        case nil:
            // One question, at the first request; later requests wait for its answer.
            pending.append(request)
            guard !asking else { return }
            asking = true
            center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                Task { @MainActor [weak self] in self?.authorized(granted) }
            }
        }
    }

    private var pending: [AccessRequest] = []

    private func authorized(_ granted: Bool) {
        asking = false
        authorization = granted
        let waiting = pending
        pending = []
        guard granted else { return }
        registerCategories()
        let open = Set(model.access.queue.map(\.id))
        for request in waiting where open.contains(request.id) { post(request) }
    }

    private func registerCategories() {
        let categories = AccessNotificationCategories.allAnswerSets.map { answers in
            UNNotificationCategory(
                identifier: AccessNotificationCategories.id(for: answers),
                actions: answers.map {
                    UNNotificationAction(
                        identifier: $0.rawValue, title: AccessRequestPanelText.answerTitle($0),
                        options: $0 == .deny ? [.destructive] : [])
                }
                    + (AccessNotificationCategories.hasShow(answers)
                        ? [
                            UNNotificationAction(
                                identifier: AccessNotificationCategories.showID,
                                title: AccessNotificationCategories.showTitle, options: [])
                        ] : []),
                intentIdentifiers: [], options: [])
        }
        // A Desktop folder request has its own category, whose third
        // action is Always.
        let folder = AccessRequest(
            id: "", runId: "", kind: .path, target: "/", source: .agent, raisedAt: 0)
        let desktop = UNNotificationCategory(
            identifier: AccessNotificationCategories.desktopFolderID,
            actions: folder.answers.map {
                UNNotificationAction(
                    identifier: $0.rawValue,
                    title: AccessRequestPanelText.answerTitle($0, for: folder),
                    options: $0 == .deny ? [.destructive] : [])
            },
            intentIdentifiers: [], options: [])
        UNUserNotificationCenter.current().setNotificationCategories(
            Set(categories + [desktop]))
    }

    private func post(_ request: AccessRequest) {
        let run = model.runs.first { $0.id == request.runId }
        let content = UNMutableNotificationContent()
        content.title = AccessRequestPanelText.notificationTitle(request, run: run)
        content.body = AccessRequestPanelText.notificationBody(request)
        content.categoryIdentifier = AccessNotificationCategories.id(for: request)
        content.userInfo = ["id": request.id, "runId": request.runId]
        content.sound = .default
        posted.insert(request.id)
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: request.id, content: content, trigger: nil)
        ) { _ in }
    }

    /// An action of a notification: an answer, or a click on the body (shows the panel).
    private func handle(action: String, id: String?) {
        if let request = model.access.queue.first(where: { $0.id == id }),
            let answer = AccessNotificationCategories.answer(action, to: request)
        {
            Task { await model.access.answer(answer, id: request.id) }
        } else if action == UNNotificationDefaultActionIdentifier
            || action == AccessNotificationCategories.showID
        {
            show()
        }
    }
}
