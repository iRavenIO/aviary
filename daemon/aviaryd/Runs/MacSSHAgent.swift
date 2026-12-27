import AviaryKit
import Darwin
import Foundation
import Synchronization

// The client of the Mac's own SSH agent. The daemon never opens a key file;
// it sends one message per connection to the socket of its `SSH_AUTH_SOCK`.

/// The Mac's SSH agent as the relay uses it. A test passes a fake.
public protocol SSHAgentClient: Sendable {
    /// True when the socket is there and may be used.
    var isUsable: Bool { get }
    /// Sends one message without its length prefix and returns the reply without it.
    func exchange(_ message: [UInt8], limit: Duration) async throws(AviaryError) -> [UInt8]
}

public struct MacSSHAgent: SSHAgentClient {
    static let maxReplyBytes = 256 * 1024

    private let path: String

    /// - Parameter path: the daemon's `SSH_AUTH_SOCK`, or nil when it has none.
    public init(path: String?) {
        self.path = path ?? ""
    }

    public var isUsable: Bool { Self.check(path) }

    /// Absolute, short enough for a socket address, a socket and no link, owned by this user.
    static func check(_ path: String, user: uid_t = getuid()) -> Bool {
        guard path.hasPrefix("/"), path.utf8.count < Self.maxPathBytes, !path.utf8.contains(0)
        else { return false }
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        return info.st_mode & S_IFMT == S_IFSOCK && info.st_uid == user
    }

    /// This user, or root: launchd listens on the Mac's own agent socket, so the peer is root.
    static func trustsPeer(_ peer: uid_t, user: uid_t = getuid()) -> Bool {
        peer == user || peer == 0
    }

    private static var maxPathBytes: Int { MemoryLayout.size(ofValue: sockaddr_un().sun_path) }

    /// The open descriptor, so that a cancelled call can end a blocked read.
    private final class Box: Sendable {
        let state = Mutex<(fd: Int32, cancelled: Bool)>((-1, false))
    }

    public func exchange(_ message: [UInt8], limit: Duration) async throws(AviaryError)
        -> [UInt8]
    {
        let box = Box()
        let path = path
        let reply: [UInt8]? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    continuation.resume(
                        returning: Self.blockingExchange(path, message, limit, box))
                }
            }
        } onCancel: {
            box.state.withLock {
                $0.cancelled = true
                if $0.fd >= 0 { _ = shutdown($0.fd, SHUT_RDWR) }
            }
        }
        guard let reply else {
            throw AviaryError(.invalidState, message: "The SSH agent of this Mac did not answer.")
        }
        return reply
    }

    private static func blockingExchange(
        _ path: String, _ message: [UInt8], _ limit: Duration, _ box: Box
    ) -> [UInt8]? {
        guard check(path) else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer {
            box.state.withLock { $0.fd = -1 }
            close(fd)
        }
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return nil }
        let open = box.state.withLock { state -> Bool in
            state.fd = fd
            return !state.cancelled
        }
        guard open else { return nil }
        let clock = ContinuousClock()
        let deadline = clock.now + limit

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        // A socket of this Mac connects at once; a full queue is a failure.
        guard connected == 0 else { return nil }
        // Checked on what is connected, so a path swapped after `check` gains nothing.
        var peer: uid_t = 0
        var group: gid_t = 0
        guard getpeereid(fd, &peer, &group) == 0, Self.trustsPeer(peer) else { return nil }

        func ready(_ events: Int16) -> Bool {
            let left = deadline - clock.now
            guard left > .zero else { return false }
            let parts = left.components
            let milliseconds = parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000
            var item = pollfd(fd: fd, events: events, revents: 0)
            return poll(&item, 1, Int32(clamping: max(milliseconds, 1))) > 0
        }

        let frame = SSHAgentWire.string(message)
        var sent = 0
        while sent < frame.count {
            guard ready(Int16(POLLOUT)) else { return nil }
            let n = frame.withUnsafeBytes {
                send(fd, $0.baseAddress! + sent, frame.count - sent, 0)
            }
            if n < 0, errno == EAGAIN || errno == EINTR { continue }
            guard n > 0 else { return nil }
            sent += n
        }
        func receive(_ count: Int) -> [UInt8]? {
            var out = [UInt8]()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while out.count < count {
                guard ready(Int16(POLLIN)) else { return nil }
                let n = recv(fd, &buffer, min(buffer.count, count - out.count), 0)
                if n < 0, errno == EAGAIN || errno == EINTR { continue }
                guard n > 0 else { return nil }
                out += buffer[0..<n]
            }
            return out
        }
        guard let head = receive(4) else { return nil }
        var reader = SSHAgentWire.Reader(head)
        guard let length = reader.uint32(), length >= 1, length <= maxReplyBytes else {
            return nil
        }
        return receive(Int(length))
    }
}
