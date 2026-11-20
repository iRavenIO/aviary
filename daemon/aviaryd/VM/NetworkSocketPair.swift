import AviaryKit
import Darwin
import Foundation
import Synchronization

/// The datagram socket pair behind a VM's only network device (spec 8.2 network row, MC-5).
///
/// One end goes to the VM through the framework's file-handle attachment. The other end goes to
/// `av-netstack`, or for a run VM in M1 stays in `aviaryd`, which drains it (plan R7). Both ends
/// are close-on-exec, so a helper inherits an end only when it is passed on purpose (task 8).
///
/// The pair owns both descriptors. Each end is closed at most once, through `closeVMEnd()` and
/// `closeHostEnd()`, or when the pair is released.
public final class NetworkSocketPair: Sendable {
    /// Send buffer on both ends: 1 MiB (spike 1 finding, plan section 3).
    public static let sendBufferBytes: Int32 = 1 * 1024 * 1024
    /// Receive buffer on both ends: 4 MiB (spike 1 finding, plan section 3).
    public static let receiveBufferBytes: Int32 = 4 * 1024 * 1024

    private struct Ends {
        var vm: Int32
        var host: Int32
    }

    private let ends: Mutex<Ends>

    /// Creates the pair with `socketpair(AF_UNIX, SOCK_DGRAM)`, sets the buffers and marks both
    /// ends close-on-exec. Any failure closes what was opened and throws.
    public init() throws(AviaryError) {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &fds) == 0 else {
            throw Self.failure("create the socket pair")
        }
        do {
            for fd in fds {
                try Self.setCloseOnExec(fd)
                try Self.setBuffer(fd, SO_SNDBUF, Self.sendBufferBytes)
                try Self.setBuffer(fd, SO_RCVBUF, Self.receiveBufferBytes)
            }
        } catch {
            close(fds[0])
            close(fds[1])
            throw error
        }
        ends = Mutex(Ends(vm: fds[0], host: fds[1]))
    }

    deinit {
        ends.withLock { ends in
            if ends.vm >= 0 { close(ends.vm) }
            if ends.host >= 0 { close(ends.host) }
            ends.vm = -1
            ends.host = -1
        }
    }

    /// The VM's end, or -1 after `closeVMEnd()`.
    public var vmEnd: Int32 { ends.withLock { $0.vm } }

    /// The end for `av-netstack` or the drain in `aviaryd`, or -1 after `closeHostEnd()`.
    public var hostEnd: Int32 { ends.withLock { $0.host } }

    /// A file handle on the VM's end for the framework's attachment. The handle does not close
    /// the descriptor; the pair does.
    public func vmFileHandle() throws(AviaryError) -> FileHandle {
        let fd = vmEnd
        guard fd >= 0 else {
            throw AviaryError(
                .internal, message: "The VM end of the network socket pair is closed.")
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    }

    /// Closes the VM's end. Call it after the VM has stopped.
    public func closeVMEnd() {
        ends.withLock { ends in
            if ends.vm >= 0 { close(ends.vm) }
            ends.vm = -1
        }
    }

    /// Closes this process's copy of the host end. Call it after the helper that received the end
    /// has started (amendment B16), so the pair does not outlive the helper.
    public func closeHostEnd() {
        ends.withLock { ends in
            if ends.host >= 0 { close(ends.host) }
            ends.host = -1
        }
    }

    private static func setCloseOnExec(_ fd: Int32) throws(AviaryError) {
        let flags = fcntl(fd, F_GETFD)
        guard flags >= 0, fcntl(fd, F_SETFD, flags | FD_CLOEXEC) == 0 else {
            throw failure("mark the socket pair close-on-exec")
        }
    }

    private static func setBuffer(_ fd: Int32, _ option: Int32, _ size: Int32) throws(AviaryError) {
        var value = size
        let length = socklen_t(MemoryLayout<Int32>.size)
        guard setsockopt(fd, SOL_SOCKET, option, &value, length) == 0 else {
            let name = option == SO_SNDBUF ? "send" : "receive"
            throw failure("set the \(name) buffer of the socket pair to \(size) bytes")
        }
    }

    private static func failure(_ action: String) -> AviaryError {
        let reason = String(cString: strerror(errno))
        return AviaryError(.internal, message: "Aviary could not \(action): \(reason).")
    }
}
