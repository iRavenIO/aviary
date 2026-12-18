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
        Task { await pump(from: guest, to: host, ending: [guest, host]) }
        Task { await pump(from: host, to: guest, ending: [guest, host]) }
        return FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
    }

    /// Copies until the source ends or a write fails, then closes both sides.
    static func pump(
        from source: any GuestConnection, to sink: any GuestConnection,
        ending: [any GuestConnection]
    ) async {
        do {
            while true {
                let bytes = try await source.read(maxLength: chunk)
                if bytes.isEmpty { break }
                try await sink.write(bytes)
            }
        } catch {
        }
        for connection in ending { connection.close() }
    }
}
