import AviaryKit
import Foundation
import Observation

/// The daemon calls behind the "Local log" card.
public protocol LogMarksClient: Sendable {
    func logMarks() async throws -> LogMarksReply
    func acceptRestore(_ request: AcceptRestoreRequest) async throws -> LogMarksReply
}

extension LiveDaemonClient: LogMarksClient {
    public func logMarks() async throws -> LogMarksReply {
        try await perform { try await $0.logMarks() }
    }

    public func acceptRestore(_ request: AcceptRestoreRequest) async throws -> LogMarksReply {
        try await perform(retry: false) { try await $0.acceptRestore(request) }
    }
}

/// The "Local log" card: whether the log holds the newest heads that were sealed, and the one place
/// where a person goes on from an older log after a restore. The window says what is lost, and then
/// the system asks for an administrator's name and password. No run can answer either.
@MainActor @Observable
public final class LogMarksModel {
    public private(set) var reply: LogMarksReply?
    public private(set) var error: String?
    public private(set) var isWorking = false

    @ObservationIgnored private let client: (any LogMarksClient)?
    @ObservationIgnored private let authorizer: any DeleteAuthorizing

    public init(client: (any LogMarksClient)?, authorizer: any DeleteAuthorizing) {
        self.client = client
        self.authorizer = authorizer
    }

    /// True when a person has to decide.
    public var needsPerson: Bool { reply?.state == .refused }

    public var statusText: String {
        guard let reply else { return "The state of the log is not known yet." }
        switch reply.state {
        case .held:
            var text = "The log holds the newest record that was sealed."
            if let since = reply.since {
                let day = Date(timeIntervalSince1970: Double(since) / 1_000_000)
                    .formatted(date: .long, time: .shortened)
                text += " This has been checked since \(day)."
            }
            if let reason = reply.reason { text += " Not stored yet: \(reason)." }
            return text
        case .refused, .unavailable:
            return "The log is not sealed: \(reply.reason ?? "the Keychain gave no answer.")"
        }
    }

    public func refresh() async {
        guard let client else { return }
        do {
            reply = try await client.logMarks()
            error = nil
        } catch { self.error = ErrorText.plain(error) }
    }

    public nonisolated static let confirmTitle = "Go on from this older log?"

    /// What is lost, one line for each mark that does not fit.
    public nonisolated static func confirmMessage(_ refused: [LogMarkRefusal]) -> String {
        let shown = refused.prefix(6).map(line)
        let more = refused.count > shown.count ? ["And \(refused.count - shown.count) more."] : []
        return
            (["Do this only when you restored the data folder yourself."] + shown + more
            + [
                "These records can't be brought back, and the log will say that you accepted this. "
                    + "Copies of the log that others hold may not agree with it any more."
            ]).joined(separator: "\n\n")
    }

    private nonisolated static func line(_ item: LogMarkRefusal) -> String {
        let name = item.runId.map { "Run \($0)" } ?? "Installation log"
        guard let mark = item.markSeq else {
            return "\(name): it can't be said what is missing, because the Keychain has no mark."
        }
        if item.newSeq >= mark {
            return "\(name): the records up to number \(mark) are not the ones that were sealed."
        }
        if item.newSeq + 1 == mark { return "\(name): the record \(mark) is lost." }
        return "\(name): the records \(item.newSeq + 1) to \(mark) are lost."
    }

    /// Asks for the administrator, then sends exactly what the window showed.
    public func accept(_ shown: [LogMarkRefusal]) async {
        guard let client, !isWorking, !shown.isEmpty else { return }
        isWorking = true
        defer { isWorking = false }
        error = nil
        let grant: DeleteAuthorizationGrant
        switch await authorizer.authorize() {
        case .granted(let made): grant = made
        case .cancelled: return
        case .failed(let text):
            error = text
            return
        }
        defer { grant.close() }
        do {
            reply = try await client.acceptRestore(
                AcceptRestoreRequest(shown: shown, authorization: grant.form))
        } catch {
            let text = ErrorText.plain(error)
            await refresh()
            self.error = text
        }
    }
}
