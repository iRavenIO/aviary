import AviaryKit
import AviaryTelemetry
import Foundation
import Synchronization

/// A connection to a run's SSH gate that gives its slot back, once, when it closes. The slot's
/// end ends the run's standby block (desktop SSH plan, D3b).
///
/// It is a `HalfClosableConnection` only when the connection underneath is one (`wrap`): a
/// caller that tests for half-close support must not be told yes by a wrapper that then does
/// nothing, because the other side would never see the end of the stream.
class SSHSlotConnection: GuestConnection, @unchecked Sendable {
    fileprivate let inner: any GuestConnection
    private let onClose: @Sendable () -> Void
    private let closed = Mutex(false)

    /// The wrapper that fits `inner`: with half-close when `inner` has it, without when not.
    static func wrap(
        _ inner: any GuestConnection, onClose: @escaping @Sendable () -> Void
    ) -> SSHSlotConnection {
        inner is any HalfClosableConnection
            ? SSHSlotHalfConnection(inner, onClose: onClose)
            : SSHSlotConnection(inner, onClose: onClose)
    }

    fileprivate init(_ inner: any GuestConnection, onClose: @escaping @Sendable () -> Void) {
        self.inner = inner
        self.onClose = onClose
    }

    func read(maxLength: Int) async throws(AviaryError) -> [UInt8] {
        try await inner.read(maxLength: maxLength)
    }

    func write(_ bytes: [UInt8]) async throws(AviaryError) {
        try await inner.write(bytes)
    }

    func close() {
        let first = closed.withLock { isClosed -> Bool in
            defer { isClosed = true }
            return !isClosed
        }
        inner.close()
        if first { onClose() }
    }
}

/// The wrapper over a connection that can half-close: it passes `closeWrite` on.
final class SSHSlotHalfConnection: SSHSlotConnection, HalfClosableConnection, @unchecked Sendable {
    func closeWrite() async {
        if let half = inner as? any HalfClosableConnection { await half.closeWrite() }
    }
}
