import ArgumentParser
import AviaryKit
import Darwin
import Foundation
import Synchronization

/// `aviary ssh-proxy <run>` (desktop SSH plan, D4): the `ProxyCommand` of `aviary ssh-config`.
/// It opens one connection to the SSH gate of a run and copies standard input to it and it to
/// standard output, raw bytes, both ways at once. Standard output carries SSH and nothing else:
/// a failure is one line on standard error. It needs no terminal.
struct SSHProxyCommand: ContextCommand {
    static let configuration = CommandConfiguration(
        commandName: "ssh-proxy",
        abstract: "Connect standard input and output to the SSH gate of a run.",
        discussion: """
            This is the ProxyCommand that `aviary ssh-config` prints. It copies bytes in both \
            ways and prints nothing else on standard output. The run must be started with SSH. \
            The word `desktop` in place of a run id connects to your Desktop run, which Aviary \
            starts when none is running.
            Exit status: 0 when the connection ended cleanly, 69 when the daemon or the gate \
            is not available, 64 when the run id is not valid.
            """)

    @Argument(
        help: ArgumentHelp(
            "The id of the run, as `aviary ps` shows it, or `desktop` for your Desktop run.",
            valueName: "run"),
        completion: .runIds)
    var runId: String

    /// The target that means the user's Desktop run (desktop SSH plan, D3c). A real run id is
    /// `run_` and a ULID (`RunIDPrefix`), so no run id is ever the word `desktop`.
    static let desktopTarget = "desktop"

    /// A run id is letters, digits, `_` and `-`, up to 128 bytes. The same rule keeps a run id
    /// out of a line of an SSH configuration (see `SSHConfigCommand`).
    static func isPlausible(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 128
            && id.utf8.allSatisfy {
                ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A)
                    || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x5F || $0 == 0x2D
            }
    }

    static let unavailable: Int32 = 69

    func perform(in context: CLIContext) async -> Int32 {
        await perform(in: context, services: .live(context: context))
    }

    func perform(in context: CLIContext, services: RunServices) async -> Int32 {
        let prefix = "aviary ssh-proxy: "
        guard Self.isPlausible(runId) else {
            context.printError(prefix + "that is not a run id")
            return ExitStatus.usage
        }
        // A broken pipe is an error code of a write, not a signal that ends the process.
        signal(SIGPIPE, SIG_IGN)
        let connection: DaemonConnection
        switch await services.launcher.connect() {
        case .success(let made): connection = made
        case .failure(let failure):
            context.printError(
                prefix + "the Aviary daemon is not available: "
                    + SafeText.clean(failure.reason, keepNewlines: false))
            return Self.unavailable
        }
        defer { connection.close() }
        let handle: FileHandle
        do {
            handle =
                runId == Self.desktopTarget
                ? try await connection.openDesktopSSH() : try await connection.openSSH(runId)
        } catch let error as AviaryError {
            context.printError(
                prefix + SafeText.clean(error.description, keepNewlines: false))
            return Self.unavailable
        } catch {
            context.printError(prefix + "the SSH gate could not be opened.")
            return Self.unavailable
        }
        let outcome = await SSHPump.run(
            input: services.standard.input, output: services.standard.output,
            connection: handle.fileDescriptor)
        withExtendedLifetime(handle) {}
        switch outcome {
        case .clean: return ExitStatus.valid
        case .failed(let reason):
            context.printError(prefix + reason)
            return Self.unavailable
        }
    }
}

/// Copies bytes between standard input and output and one socket, both ways at once.
enum SSHPump {
    /// A flag two threads share.
    final class Flag: Sendable {
        private let value = Mutex(false)
        var isSet: Bool { value.withLock { $0 } }
        func set() { value.withLock { $0 = true } }
    }

    enum Outcome: Equatable, Sendable {
        case clean
        case failed(String)
    }

    private static let bufferSize = 64 * 1024

    /// Copies `input` to `connection` and `connection` to `output` until the connection ends.
    /// When `input` ends the write side of the connection is shut down and the copy back goes
    /// on (half-close). The end of the connection ends the copy.
    static func run(input: Int32, output: Int32, connection: Int32) async -> Outcome {
        var on: Int32 = 1
        _ = setsockopt(
            connection, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let done = Flag()
        let upEnded = DispatchSemaphore(value: 0)
        let up = Thread {
            Self.copyUp(input: input, connection: connection, done: done)
            upEnded.signal()
        }
        up.start()
        let outcome = await withCheckedContinuation {
            (continuation: CheckedContinuation<Outcome, Never>) in
            let down = Thread {
                continuation.resume(
                    returning: Self.copyDown(connection: connection, output: output))
            }
            down.start()
        }
        done.set()
        // The input side leaves within one poll wait; a write that cannot end is not waited for.
        Self.wait(upEnded)
        return outcome
    }

    private static func wait(_ semaphore: DispatchSemaphore) {
        _ = semaphore.wait(timeout: .now() + 0.5)
    }

    /// Standard input to the connection; at the end of input, shuts the write side down.
    private static func copyUp(input: Int32, connection: Int32, done: Flag) {
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        while !done.isSet {
            var poller = pollfd(fd: input, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, 100)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if ready == 0 { continue }
            if done.isSet { return }
            let count = buffer.withUnsafeMutableBytes { read(input, $0.baseAddress, $0.count) }
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            if count <= 0 { break }
            if !writeAll(connection, buffer, count) { return }
        }
        if !done.isSet { _ = shutdown(connection, SHUT_WR) }
    }

    /// The connection to standard output, until the connection ends.
    private static func copyDown(connection: Int32, output: Int32) -> Outcome {
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        while true {
            let count = buffer.withUnsafeMutableBytes {
                read(connection, $0.baseAddress, $0.count)
            }
            if count < 0 {
                if errno == EINTR { continue }
                return .failed("the connection to the SSH gate broke.")
            }
            if count == 0 { return .clean }
            if !writeAll(output, buffer, count) { return .failed("standard output is closed.") }
        }
    }

    private static func writeAll(_ descriptor: Int32, _ buffer: [UInt8], _ count: Int) -> Bool {
        var sent = 0
        while sent < count {
            let wrote = buffer.withUnsafeBytes {
                write(descriptor, $0.baseAddress! + sent, count - sent)
            }
            if wrote < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return false
            }
            sent += wrote
        }
        return true
    }
}
