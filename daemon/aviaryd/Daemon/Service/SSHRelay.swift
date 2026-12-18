import AviaryKit
import AviaryTelemetry
import Darwin
import Foundation

/// Carries the bytes of one SSH connection between a client's socket and the guest's SSH gate
/// (desktop SSH plan, D3b), in both directions, until either side closes. The bytes are SSH:
/// nothing here reads or changes them.
enum SSHRelay {
    /// The most bytes of one read.
    static let chunk = 32 * 1024

    /// Starts the relay over `guest` and returns the client's end of a socket pair. When no
    /// socket can be made, `guest` is closed and the error thrown. The daemon's end belongs to
    /// the relay; the returned handle is the only reference to the client's end.
    static func open(guest: any GuestConnection) throws(AviaryError) -> FileHandle {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
            let reason = String(cString: strerror(errno))
            guest.close()
            throw AviaryError(.internal, message: "No SSH socket could be made: \(reason)")
        }
        var on: Int32 = 1
        for descriptor in pair {
            _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
            _ = setsockopt(
                descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        }
        let host = FileDescriptorConnection(adopting: pair[0])
        Task { await pumpDown(guest: guest, host: host) }
        Task { await pumpUp(host: host, guest: guest) }
        return FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
    }

    /// Guest to client. When the guest ends (or a write to the client fails) nothing more can
    /// come, so the client's end is shut down first (the client reads the end of the stream),
    /// then both connections are closed, which also ends the other direction and gives the
    /// run's SSH slot back.
    static func pumpDown(guest: any GuestConnection, host: any GuestConnection) async {
        await copy(from: guest, to: host)
        host.close()
        guest.close()
    }

    /// Client to guest. When the client ends its writing side, the guest connection is
    /// half-closed and the other direction goes on until the guest ends. A guest connection that
    /// cannot half-close is closed whole. A failed write closes both.
    static func pumpUp(host: any GuestConnection, guest: any GuestConnection) async {
        let clean = await copy(from: host, to: guest)
        if clean, let half = guest as? any HalfClosableConnection {
            await half.closeWrite()
            return
        }
        host.close()
        guest.close()
    }

    /// Copies until the source ends or fails. True when the source ended and every byte was
    /// written; false after an error.
    @discardableResult
    static func copy(from source: any GuestConnection, to sink: any GuestConnection) async -> Bool {
        do {
            while true {
                let bytes = try await source.read(maxLength: chunk)
                if bytes.isEmpty { return true }
                try await sink.write(bytes)
            }
        } catch {
            return false
        }
    }
}
