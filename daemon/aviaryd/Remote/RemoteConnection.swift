// The daemon's end of the protocol of av-remote (go/client/internal/remote/SPEC.md).
//
// The other end speaks to a cluster, so nothing from it is trusted: every frame and every waiting event has a limit,
// every request has an end in time, and a helper that stops reading or writing never holds up the daemon.

import AviaryKit
import Darwin
import Foundation
import Synchronization

/// What a request can end with.
public struct RemoteError: Error, Equatable, Sendable {
    /// A code of the run API or of the helper. `helper_fault` and `timeout` are the daemon's own.
    public var code: String
    /// Text of the place that nobody cleaned: show it as text only.
    public var message: String
    public var passing: Bool

    public init(code: String, message: String, passing: Bool = false) {
        self.code = code
        self.message = message
        self.passing = passing
    }

    static func fault(_ message: String) -> RemoteError {
        RemoteError(code: "helper_fault", message: message)
    }
}

/// A message about an open request: `event`, `waiting`, `attached`, `output`, `gap`, `accepted`, `unsure`.
public struct RemoteMessage: Sendable, Equatable {
    public let type: String
    /// The JSON of its body.
    public let body: Data
}

public final class RemoteConnection: Sendable {
    public static let maxFrame = 1 << 20
    /// How much may wait for one request. The helper itself stops at 1.5 MiB of what was not taken.
    static let maxWaiting = 8 << 20
    static let maxOpen = 64

    private struct Call {
        var answer: CheckedContinuation<Data, any Error>?
        var events: AsyncStream<RemoteMessage>.Continuation?
        var waiting = 0
    }

    private struct State {
        var next: UInt64 = 1
        var calls: [UInt64: Call] = [:]
        /// Why nothing more is done here.
        var dead: RemoteError?
        var greeted = false
    }

    private let fd: Int32
    private let state = Mutex(State())
    private let writes = DispatchQueue(label: "io.iraven.aviary.remote.write")

    /// Takes over the socket to a helper and reads it on a thread of its own.
    public init(socket: Int32) {
        fd = socket
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var limit = timeval(tv_sec: 30, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        let reader = Thread { [self] in
            read()
            // Behind every write that is queued, so none meets a number that was given to another file.
            writes.async { _ = Darwin.close(self.fd) }
        }
        reader.name = "io.iraven.aviary.remote.read"
        reader.start()
    }

    /// Ends the connection and every open request.
    public func close() {
        end(RemoteError(code: "no_connection", message: "The connection to the helper was closed."))
    }

    public var isOpen: Bool { state.withLock { $0.dead == nil } }

    /// Sends one request and gives the JSON of its answer. `events` gets what comes before the answer, and is
    /// finished with it. A request that has no answer in `timeout` is taken back.
    public func request(
        _ type: String, _ body: some Encodable & Sendable,
        events: AsyncStream<RemoteMessage>.Continuation? = nil, timeout: Duration? = .seconds(150),
        started: (@Sendable (UInt64) -> Void)? = nil
    ) async throws -> Data {
        defer { events?.finish() }
        let json = try JSONEncoder().encode(body)
        let id = try state.withLock { state throws -> UInt64 in
            if let dead = state.dead { throw dead }
            guard state.calls.count < Self.maxOpen else {
                throw RemoteError(
                    code: "too_many_requests", message: "Too much is open at this place already.")
            }
            defer { state.next += 1 }
            state.calls[state.next] = Call(events: events)
            return state.next
        }
        let clock = timeout.map { limit in
            Task { [weak self] in
                try await Task.sleep(for: limit)
                self?.abandon(
                    id,
                    RemoteError(
                        code: "timeout", message: "The place did not answer in time.", passing: true
                    ))
            }
        }
        defer { clock?.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Data, any Error>) in
                let gone: RemoteError? = state.withLock { state in
                    guard state.calls[id] != nil else {
                        return state.dead
                            ?? RemoteError(
                                code: "cancelled", message: "The request was taken back.")
                    }
                    state.calls[id]?.answer = continuation
                    return nil
                }
                if let gone { return continuation.resume(throwing: gone) }
                send(type, id: id, json: json)
                started?(id)
            }
        } onCancel: {
            abandon(id, RemoteError(code: "cancelled", message: "The request was taken back."))
        }
    }

    /// A message about an open request: `taken`, `type`, `type-end`, `resize`.
    public func tell(_ type: String, id: UInt64, _ body: some Encodable) throws {
        send(type, id: id, json: try JSONEncoder().encode(body))
    }

    /// The daemon took a message of a request, so it no longer waits here.
    public func took(_ message: RemoteMessage, id: UInt64) {
        state.withLock { $0.calls[id]?.waiting -= message.body.count }
    }

    private func abandon(_ id: UInt64, _ why: RemoteError) {
        guard let call = state.withLock({ $0.calls.removeValue(forKey: id) }) else { return }
        send("cancel", id: id, json: Data("{}".utf8))
        call.events?.finish()
        call.answer?.resume(throwing: why)
    }

    private func end(_ why: RemoteError) {
        let calls: [Call] = state.withLock { state in
            guard state.dead == nil else { return [] }
            state.dead = why
            defer { state.calls = [:] }
            _ = shutdown(fd, SHUT_RDWR)
            return Array(state.calls.values)
        }
        for call in calls {
            call.events?.finish()
            call.answer?.resume(throwing: why)
        }
    }

    // MARK: Frames

    private func send(_ type: String, id: UInt64, json: Data) {
        var message = Data(#"{"version":1,"type":"\#(type)","id":\#(id),"body":"#.utf8)
        message.append(json)
        message.append(UInt8(ascii: "}"))
        guard message.count <= Self.maxFrame else {
            let call = state.withLock { $0.calls.removeValue(forKey: id) }
            call?.events?.finish()
            call?.answer?.resume(
                throwing: RemoteError(code: "bad_request", message: "The request is too large."))
            return
        }
        var frame = withUnsafeBytes(of: UInt32(message.count).bigEndian) { Data($0) }
        frame.append(message)
        writes.async { [self, frame] in
            guard isOpen else { return }
            let sent = frame.withUnsafeBytes { bytes -> Bool in
                var at = 0
                while at < bytes.count {
                    let n = Darwin.write(fd, bytes.baseAddress! + at, bytes.count - at)
                    if n > 0 {
                        at += n
                    } else if n < 0 && errno == EINTR {
                        continue
                    } else {
                        return false
                    }
                }
                return true
            }
            if !sent { end(.fault("The helper does not take what is sent to it.")) }
        }
    }

    private func exactly(_ count: Int) -> Data? {
        var out = Data(count: count)
        let whole = out.withUnsafeMutableBytes { bytes -> Bool in
            var at = 0
            while at < count {
                let n = Darwin.read(fd, bytes.baseAddress! + at, count - at)
                if n > 0 {
                    at += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        return whole ? out : nil
    }

    private func read() {
        while isOpen {
            guard let head = exactly(4) else { break }
            let length = head.reduce(0) { $0 << 8 | Int($1) }
            guard length > 0, length <= Self.maxFrame, let message = exactly(length) else {
                return end(.fault("The helper sent a frame that is not allowed."))
            }
            guard take(message) else {
                return end(.fault("The helper sent a message that is not allowed."))
            }
        }
        end(RemoteError(code: "no_connection", message: "The helper ended.", passing: true))
    }

    private static let streamed: Set<String> = [
        "event", "waiting", "attached", "output", "gap", "accepted", "unsure",
        "line", "folder", "ask-host", "ask-sign", "ask-agent", "ask-sign-in", "question-over",
        "model-call",
    ]

    private func take(_ message: Data) -> Bool {
        guard let whole = try? JSONSerialization.jsonObject(with: message) as? [String: Any],
            whole.count == 4,
            whole["version"] as? Int == 1, let type = whole["type"] as? String,
            let id = (whole["id"] as? NSNumber)?.uint64Value,
            let body = whole["body"] as? [String: Any],
            let json = try? JSONSerialization.data(
                withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return false }
        if type == "hello" {
            return state.withLock { state in
                defer { state.greeted = true }
                return id == 0 && !state.greeted && body["protocol"] as? Int == 1
            }
        }
        enum Next {
            case nothing, fault
            case answer(
                CheckedContinuation<Data, any Error>, AsyncStream<RemoteMessage>.Continuation?)
        }
        let next: Next = state.withLock { state in
            // A number that this daemon never gave is a fault. One that it gave up on is not.
            guard state.greeted, id >= 1, id < state.next else { return .fault }
            guard var call = state.calls[id] else { return .nothing }
            if type == "answer" || type == "error" {
                state.calls[id] = nil
                return call.answer.map { .answer($0, call.events) } ?? .nothing
            }
            guard Self.streamed.contains(type), let events = call.events else { return .fault }
            call.waiting += json.count
            state.calls[id] = call
            guard call.waiting <= Self.maxWaiting else { return .fault }
            events.yield(RemoteMessage(type: type, body: json))
            return .nothing
        }
        switch next {
        case .nothing: return true
        case .fault: return false
        case .answer(let continuation, let events):
            events?.finish()
            if type == "answer" {
                continuation.resume(returning: json)
            } else {
                continuation.resume(
                    throwing: RemoteError(
                        code: body["code"] as? String ?? "failed",
                        message: body["message"] as? String ?? "",
                        passing: body["passing"] as? Bool ?? false))
            }
            return true
        }
    }
}
