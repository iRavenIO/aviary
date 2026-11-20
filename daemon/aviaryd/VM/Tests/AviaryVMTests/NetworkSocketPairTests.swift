import Darwin
import Foundation
import Testing

@testable import AviaryVM

private func socketOption(_ fd: Int32, _ option: Int32) -> Int32 {
    var value: Int32 = 0
    var length = socklen_t(MemoryLayout<Int32>.size)
    guard getsockopt(fd, SOL_SOCKET, option, &value, &length) == 0 else { return -1 }
    return value
}

@Suite struct NetworkSocketPairTests {
    @Test func bothEndsAreDatagramSocketsAndCloseOnExec() throws {
        let pair = try NetworkSocketPair()
        for fd in [pair.vmEnd, pair.hostEnd] {
            #expect(fd >= 0)
            #expect(socketOption(fd, SO_TYPE) == SOCK_DGRAM)
            #expect(fcntl(fd, F_GETFD) & FD_CLOEXEC == FD_CLOEXEC)
        }
    }

    @Test func bothEndsHaveTheBuffersOfSpikeOne() throws {
        let pair = try NetworkSocketPair()
        for fd in [pair.vmEnd, pair.hostEnd] {
            #expect(socketOption(fd, SO_SNDBUF) >= NetworkSocketPair.sendBufferBytes)
            #expect(socketOption(fd, SO_RCVBUF) >= NetworkSocketPair.receiveBufferBytes)
        }
    }

    @Test func datagramsKeepTheirBoundaries() throws {
        let pair = try NetworkSocketPair()
        let frames: [[UInt8]] = [Array(repeating: 0xAB, count: 1514), [1, 2, 3]]
        for frame in frames {
            let sent = frame.withUnsafeBytes { send(pair.vmEnd, $0.baseAddress, $0.count, 0) }
            #expect(sent == frame.count)
        }
        for frame in frames {
            var buffer = [UInt8](repeating: 0, count: 4096)
            let received = buffer.withUnsafeMutableBytes {
                recv(pair.hostEnd, $0.baseAddress, $0.count, 0)
            }
            #expect(received == frame.count)
            #expect(Array(buffer.prefix(received)) == frame)
        }
    }

    @Test func closingTheHostEndCutsTheLink() throws {
        let pair = try NetworkSocketPair()
        pair.closeHostEnd()
        #expect(pair.hostEnd == -1)
        pair.closeHostEnd()
        let byte: [UInt8] = [0]
        let sent = byte.withUnsafeBytes { send(pair.vmEnd, $0.baseAddress, $0.count, 0) }
        #expect(sent == -1)
    }

    @Test func aClosedVMEndGivesNoFileHandle() throws {
        let pair = try NetworkSocketPair()
        _ = try pair.vmFileHandle()
        pair.closeVMEnd()
        #expect(pair.vmEnd == -1)
        #expect(throws: (any Error).self) { try pair.vmFileHandle() }
    }
}
