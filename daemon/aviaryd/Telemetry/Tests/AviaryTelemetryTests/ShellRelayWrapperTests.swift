import Foundation
import Testing

@testable import AviaryKit
@testable import AviaryTelemetry

/// Review of group D: a shell connection wrapper claims half-close only when the connection
/// underneath can do one.
@Suite struct ShellRelayWrapperTests {
    private final class PlainConnection: GuestConnection {
        func read(maxLength: Int) async throws(AviaryError) -> [UInt8] { [] }
        func write(_ bytes: [UInt8]) async throws(AviaryError) {}
        func close() {}
    }

    /// Security negative: no half-close claim over a connection that cannot do one.
    @Test func noHalfCloseClaimOverAPlainConnection() {
        #expect(!(TrackedShellConnection.wrap(PlainConnection()) {} is any HalfClosableConnection))
    }

    @Test func halfCloseOverAConnectionThatCan() {
        var fds: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let mine = fds[0]
        let inner = FileDescriptorConnection(
            descriptor: mine, closer: { Darwin.close(mine) })
        let wrapped = TrackedShellConnection.wrap(inner) {}
        #expect(wrapped is any HalfClosableConnection)
        wrapped.close()
        Darwin.close(fds[1])
    }
}
