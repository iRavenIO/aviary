import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

extension EnvironmentValues {
    /// Whether Aviary's background service answers. While it is away, a page shows its normal
    /// empty state and no error line of its own: `ServiceNotice` speaks for every page.
    @Entry var serviceReachable = true
}

/// The one notice about Aviary's background service, the
/// same on every page. While the app starts or reaches the service again it says so with a ring.
/// Once the app has given up it says what happened, why, what is kept and what to do. While the
/// service answers it shows nothing, unless the service was too busy to answer in time.
struct ServiceNotice: View {
    let model: AppModel

    static let startingText = "Starting Aviary's background service"
    static let startingHint = "The pages fill in as soon as it answers."
    static let retryTitle = "Try again"

    @State private var retrying = false
    /// The start is shown only when it takes longer than a moment, so a page does not jump.
    @State private var waited = false
    @Environment(\.avLoadingDelay) private var delay

    var body: some View {
        switch model.service {
        case .starting, .building:
            Group {
                if waited || delay <= 0 {
                    ServiceNoticeCard(
                        notice: .starting(recovering: model.daemonRecovering), retrying: false,
                        onRetry: {})
                } else {
                    // Holds the task below; an empty view would not.
                    Color.clear.frame(height: 0)
                }
            }
            .task {
                try? await Task.sleep(for: .seconds(max(delay, 0)))
                if !Task.isCancelled { waited = true }
            }
            .onDisappear { waited = false }
        case .unreachable(let reason):
            ServiceNoticeCard(notice: .away(reason: reason), retrying: retrying) {
                retrying = true
                Task {
                    await model.retryService()
                    retrying = false
                }
            }
        case .running:
            if model.busy { ServiceNoticeCard(notice: .busy, retrying: false, onRetry: {}) }
        }
    }
}

/// What the notice says in one state of the service.
struct ServiceNoticeText: Equatable {
    enum Kind: Equatable { case starting, busy, moveFirst, otherCopy, down }
    let kind: Kind
    let title: String
    let message: String
    var offersRetry: Bool { kind == .otherCopy || kind == .down }

    static let downTitle = "Aviary's background service is not running"
    static let otherCopyTitle = "Aviary cannot start its background service"
    static let moveTitle = "Aviary is not in your Applications folder"
    /// True in every case: the service writes runs and logs to disk as they come, and nothing
    /// but the service itself removes them. A run at work is not promised: its machine ends with
    /// the service.
    static let kept = "The runs and logs saved so far stay on this Mac."
    /// How `AppModel.otherCopyText` begins.
    static let otherCopyStart = "Another copy of Aviary runs"

    static func starting(recovering: Bool) -> ServiceNoticeText {
        ServiceNoticeText(
            kind: .starting,
            title: recovering ? "Aviary is starting" : ServiceNotice.startingText,
            message: recovering
                ? "It is putting the runs in order that were open when Aviary last stopped."
                : ServiceNotice.startingHint)
    }

    static let busy = ServiceNoticeText(
        kind: .busy, title: "Aviary is busy",
        message: "The Mac or Aviary is busy, and the runs could not be read yet. "
            + "Aviary keeps trying.")

    static func away(reason: String) -> ServiceNoticeText {
        if reason == InstallLocation.dragSentence {
            return ServiceNoticeText(kind: .moveFirst, title: moveTitle, message: reason)
        }
        let isOtherCopy = reason.hasPrefix(otherCopyStart)
        return ServiceNoticeText(
            kind: isOtherCopy ? .otherCopy : .down,
            title: isOtherCopy ? otherCopyTitle : downTitle, message: reason + " " + kept)
    }
}

/// The card of the notice.
struct ServiceNoticeCard: View {
    let notice: ServiceNoticeText
    let retrying: Bool
    let onRetry: () -> Void

    var body: some View {
        Group {
            if notice.offersRetry {
                NoticeCard(
                    title: notice.title, message: notice.message, symbol: symbol, tone: tone
                ) {
                    Button(ServiceNotice.retryTitle, action: onRetry)
                        .buttonStyle(.secondaryPill(busy: retrying))
                }
            } else {
                NoticeCard(
                    title: notice.title, message: notice.message, symbol: symbol, tone: tone,
                    busy: notice.kind == .starting)
            }
        }
        .padding(.horizontal, Tokens.Spacing.contentPadding)
        .padding(.top, Tokens.Spacing.s)
    }

    private var symbol: String {
        switch notice.kind {
        case .starting: "bolt.horizontal.circle"
        case .busy, .moveFirst, .otherCopy: "exclamationmark.triangle"
        case .down: Tokens.Icons.State.failed.symbol
        }
    }

    private var tone: Color {
        switch notice.kind {
        case .starting: Color.av.info
        case .busy, .moveFirst, .otherCopy: Color.av.relaxed
        case .down: Color.av.degraded
        }
    }
}
