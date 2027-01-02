import AviaryKit
import Darwin
import Foundation
import Synchronization

/// Joins the terminal of a run on a cluster with a client of this Mac. The client speaks the frames of a local run
/// (`TerminalFrame`), so it needs to know nothing of a place.
final class ClusterTerminal: Sendable {
    private struct Attach: Encodable, Sendable {
        var run: String
        var exec = "main"
        var stdoutPosition: UInt64 = 0
        var stderrPosition: UInt64 = 0

        enum CodingKeys: String, CodingKey {
            case run, exec
            case stdoutPosition = "stdout_position"
            case stderrPosition = "stderr_position"
        }
    }
    private struct Attached: Decodable {
        var terminalFilter: Bool?
        enum CodingKeys: String, CodingKey {
            case terminalFilter = "terminal_filter"
        }
    }
    private struct Output: Decodable {
        var stream: Int
        var position: UInt64
        var data: Data
    }
    private struct Typed: Codable { var data: Data }
    private struct Size: Encodable { var columns, rows: Int }
    private struct Accepted: Decodable { var bytes: UInt64 }
    private struct Unsure: Decodable {
        var bytes: Int
        var end: Bool?
    }
    private struct Taken: Encodable {
        var stream: Int
        var position: UInt64
    }
    private struct Signal: Encodable, Sendable {
        var run: String
        var exec = "main"
        var signal: String
    }
    private struct Answer: Decodable {
        struct Exit: Decodable {
            var reason: String
            var exitStatus: Int?
            var signal: String?

            enum CodingKeys: String, CodingKey {
                case reason, signal
                case exitStatus = "exit_status"
            }
        }
        var exit: Exit
    }

    /// How much may be typed beyond what the program took. The helper gives up at 256 KiB.
    static let mostTyped: UInt64 = 128 << 10

    private struct Flow {
        var typed: UInt64 = 0
        var taken: UInt64 = 0
        var over = false
        var size: (columns: Int, rows: Int)?
    }

    private let fd: Int32
    private let run: String
    private let connection: RemoteConnection
    /// Words for the person about this terminal, such as that the place is away. Nil: all is well again.
    private let told: @Sendable (String?) -> Void
    private let flow = Mutex(Flow())
    private let room = DispatchSemaphore(value: 0)

    /// `fd` is this end of a socket pair, and belongs to the terminal from now on.
    init(
        fd: Int32, run: String, connection: RemoteConnection,
        told: @escaping @Sendable (String?) -> Void
    ) {
        self.fd = fd
        self.run = run
        self.connection = connection
        self.told = told
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Works until the program or the client is gone.
    func serve() async {
        let events = AsyncStream<RemoteMessage>.makeStream()
        let request = Mutex<UInt64>(0)
        let connection = connection
        let fd = fd
        async let answer = connection.request(
            "attach", Attach(run: run), events: events.continuation, timeout: nil,
            started: { [self] id in
                request.withLock { $0 = id }
                let reader = Thread { [self] in read(id) }
                reader.name = "cluster terminal"
                reader.start()
            })
        for await message in events.stream {
            let id = request.withLock { $0 }
            await take(message, id)
            connection.took(message, id: id)
        }
        do {
            let end = try JSONDecoder().decode(Answer.self, from: try await answer).exit
            let code = end.exitStatus.flatMap { (0...255).contains($0) ? $0 : nil }
            // A program that the place ended has no status of its own. A local run ends with a signal then.
            await write(.exit(code: code ?? 1, signal: 0))
            told(nil)
        } catch let error as RemoteError where error.code != "cancelled" {
            told("The terminal ended: \(error.message)")
        } catch {
            told(nil)
        }
        flow.withLock { $0.over = true }
        room.signal()
        // The reader wakes up and closes the descriptor. Without a request there is no reader.
        shutdown(fd, SHUT_RDWR)
        if request.withLock({ $0 }) == 0 { Darwin.close(fd) }
    }

    private func take(_ message: RemoteMessage, _ id: UInt64) async {
        let decoder = JSONDecoder()
        switch message.type {
        case "attached":
            guard let attached = try? decoder.decode(Attached.self, from: message.body),
                attached.terminalFilter == true
            else {
                // What the program writes can steer a terminal. A place that does not clean it is not shown.
                return stop(
                    "The place does not clean what the program writes to the terminal, so it is not shown."
                )
            }
            told(nil)
            if let size = flow.withLock({ $0.size }) {
                try? connection.tell("resize", id: id, Size(columns: size.columns, rows: size.rows))
            }
        case "output":
            guard let output = try? decoder.decode(Output.self, from: message.body),
                output.stream == 1 || output.stream == 2, !output.data.isEmpty
            else { return stop("The place sent something that is no output.") }
            var rest = output.data[...]
            while !rest.isEmpty {
                let piece = [UInt8](rest.prefix(GuestLimits.terminalPayloadBytes))
                await write(output.stream == 1 ? .data(piece) : .stderr(piece))
                rest = rest.dropFirst(piece.count)
            }
            try? connection.tell(
                "taken", id: id,
                Taken(stream: output.stream, position: output.position &+ UInt64(output.data.count))
            )
        case "accepted":
            if let accepted = try? decoder.decode(Accepted.self, from: message.body) {
                flow.withLock { $0.taken = max($0.taken, accepted.bytes) }
                room.signal()
            }
        case "unsure":
            guard let unsure = try? decoder.decode(Unsure.self, from: message.body),
                unsure.bytes >= 0
            else { return }
            flow.withLock { $0.taken = $0.typed }
            room.signal()
            if unsure.bytes > 0 {
                told(
                    "The connection broke while you typed. Nobody can tell whether the last \(unsure.bytes) bytes arrived."
                )
            }
        case "waiting": told("The place does not answer. Aviary tries again.")
        default: break  // a gap: these bytes are gone, and the next output follows
        }
    }

    private func stop(_ why: String) {
        told(why)
        shutdown(fd, SHUT_RDWR)
    }

    /// Writes one frame without holding up the other tasks of the daemon. A client that is gone is no fault.
    private func write(_ frame: TerminalFrame) async {
        guard let bytes = try? frame.frame(direction: .fromGuest).encoded() else { return }
        let fd = fd
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            Self.writes.async {
                var at = 0
                while at < bytes.count {
                    let n = bytes[at...].withUnsafeBytes {
                        Darwin.write(fd, $0.baseAddress, $0.count)
                    }
                    if n < 0, errno == EINTR { continue }
                    if n <= 0 { break }
                    at += n
                }
                done.resume()
            }
        }
    }

    private static let writes = DispatchQueue(
        label: "io.iraven.aviary.cluster-terminal", qos: .userInteractive, attributes: .concurrent)

    /// What the client typed, on a thread of its own, until the client is gone.
    private func read(_ id: UInt64) {
        defer {
            flow.withLock { $0.over = true }
            try? connection.tell("cancel", id: id, Nothing())
            Darwin.close(fd)
        }
        var decoder = TerminalFrame.makeDecoder()
        var buffer = [UInt8](repeating: 0, count: 32 << 10)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return }
            var rest = buffer[..<n]
            while !rest.isEmpty {
                do {
                    guard let frame = try decoder.next(from: &rest) else { break }
                    guard send(try TerminalFrame.decode(frame: frame, direction: .toGuest), id)
                    else { return }
                } catch { return }
            }
        }
    }

    private func send(_ frame: TerminalFrame, _ id: UInt64) -> Bool {
        switch frame {
        case .data(let bytes):
            while true {
                let (full, over) = flow.withLock { flow in
                    let full = flow.typed - flow.taken + UInt64(bytes.count) > Self.mostTyped
                    if !full { flow.typed += UInt64(bytes.count) }
                    return (full, flow.over)
                }
                if over { return false }
                if !full { break }
                room.wait()
            }
            return (try? connection.tell("type", id: id, Typed(data: Data(bytes)))) != nil
        case .resize(let rows, let columns):
            guard (1...1000).contains(rows), (1...1000).contains(columns) else { return true }
            flow.withLock { $0.size = (columns, rows) }
            return (try? connection.tell("resize", id: id, Size(columns: columns, rows: rows)))
                != nil
        case .endOfInput:
            return (try? connection.tell("type-end", id: id, Nothing())) != nil
        case .signal(let signal):
            let connection = connection
            let run = run
            Task {
                _ = try? await connection.request(
                    "signal", Signal(run: run, signal: "SIG" + signal.rawValue))
            }
            return true
        case .exit, .stderr: return false
        }
    }
}
