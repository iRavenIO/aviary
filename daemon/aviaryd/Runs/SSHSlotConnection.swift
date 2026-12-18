import AviaryKit
import AviaryTelemetry
import Foundation
import Synchronization

/// A connection to a run's SSH gate that gives its slot back, once, when it closes. The slot's
/// end ends the run's standby block (desktop SSH plan, D3b).
final class SSHSlotConnection: HalfClosableConnection {
    private let inner: any GuestConnection
    private let onClose: @Sendable () -> Void
    private let closed = Mutex(false)

    init(_ inner: any GuestConnection, onClose: @escaping @Sendable () -> Void) {
        self.inner = inner
        self.onClose = onClose
    }

    func read(maxLength: Int) async throws(AviaryError) -> [UInt8] {
        try await inner.read(maxLength: maxLength)
    }

    func write(_ bytes: [UInt8]) async throws(AviaryError) {
        try await inner.write(bytes)
    }

    /// Passes a half-close on when the connection underneath can do one.
    func closeWrite() async {
        if let half = inner as? any HalfClosableConnection { await half.closeWrite() }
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
