import AviaryKit
import Foundation
import Observation

/// The open access requests of the runs. It asks the daemon for
/// them every second while a run is active, keeps them oldest first and shows one at a time.
/// `answer(_:)` sends the person's answer and drops the request. It holds no view code.
@MainActor @Observable
public final class AccessRequestModel {
    /// Seconds between two asks while a run is active.
    public static let interval: TimeInterval = 1

    /// The open requests, oldest first.
    public private(set) var queue: [AccessRequest] = []
    public private(set) var errorText: String? {
        didSet { AppLog.showed(errorText, on: "AccessRequestModel") }
    }

    @ObservationIgnored private let client: (any AccessRequestsClient)?
    @ObservationIgnored private let sleep: @Sendable (TimeInterval) async -> Void
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    /// Ids being answered; a poll that still lists them does not bring them back.
    @ObservationIgnored private var answering: Set<String> = []

    /// - Parameters:
    ///   - client: the two daemon calls; nil shows nothing.
    ///   - sleep: the pause between asks; tests pass one that does not wait.
    public init(
        client: (any AccessRequestsClient)?,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = EventFeed.realSleep
    ) {
        self.client = client
        self.sleep = sleep
    }

    /// The request the sheet shows: the oldest.
    public var current: AccessRequest? { queue.first }
    /// Whether a request is open (the menu bar mark).
    public var hasOpen: Bool { !queue.isEmpty }
    /// Whether the asking loop runs.
    public var isPolling: Bool { pollTask != nil }

    /// "1 of 3" while more than one waits; nil for one or none.
    public var countText: String? {
        queue.count > 1 ? "1 of \(queue.count)" : nil
    }

    /// Starts or stops the asking. Called when the set of active runs changes. With no active
    /// run the queue is emptied: the daemon denies open requests when a run stops (R-C5).
    public func setActive(_ active: Bool) {
        if active {
            guard pollTask == nil, client != nil else { return }
            let pause = sleep
            pollTask = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.poll()
                    await pause(Self.interval)
                    if self == nil { return }
                }
            }
        } else {
            pollTask?.cancel()
            pollTask = nil
            queue = []
            answering = []
        }
    }

    /// Asks the daemon once and replaces the queue.
    public func poll() async {
        guard let client else { return }
        do {
            let list = try await client.accessRequests(runId: nil)
            let open = list.filter { !answering.contains($0.id) }.sorted {
                ($0.raisedAt, $0.id) < ($1.raisedAt, $1.id)
            }
            if open != queue { queue = open }
            if errorText != nil { errorText = nil }
        } catch {
            errorText = ErrorText.plain(error)
        }
    }

    /// Sends the answer for the current request and drops it. A request that is no longer open
    /// is dropped too; any other failure keeps its sentence and the next ask brings it back.
    /// With `id` it answers that request; without, the current one. A button always passes the id
    /// of the request it shows: the first answer takes the request out of the queue, so a second
    /// click or key finds nothing and cannot answer the next request, which nobody has seen.
    public func answer(_ answer: AccessAnswer, id: String? = nil) async {
        guard let client else { return }
        let target: AccessRequest?
        if let id { target = queue.first { $0.id == id } } else { target = current }
        guard let request = target else { return }
        // An answer the dialog does not offer for the kind is never sent.
        // A cut root command has no once either.
        guard request.answers.contains(answer) else {
            let asked =
                request.kind == .ssh ? "An SSH key request" : "A \(request.kind.rawValue) request"
            errorText = "\(asked) can't be answered \(answer.rawValue)."
            return
        }
        answering.insert(request.id)
        queue.removeAll { $0.id == request.id }
        defer { answering.remove(request.id) }
        do {
            try await client.answerAccessRequest(
                runId: request.runId, id: request.id, answer: answer)
            errorText = nil
        } catch {
            errorText = ErrorText.plain(error)
        }
    }

    /// Stops the loop at the end of the app.
    public func shutdown() { setActive(false) }
}
