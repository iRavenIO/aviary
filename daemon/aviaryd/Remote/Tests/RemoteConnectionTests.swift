import AviaryGateway
import Darwin
import Foundation
import Testing

@testable import AviaryRemote

/// The other end of the socket, played by the test: a helper that may say anything.
private final class Peer: Sendable {
    let fd: Int32
    let connection: RemoteConnection

    init() {
        var pair: [Int32] = [-1, -1]
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        fd = pair[1]
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        connection = RemoteConnection(socket: pair[0])
    }

    deinit {
        connection.close()
        _ = Darwin.close(fd)
    }

    func say(_ message: String, length: UInt32? = nil) {
        var frame = withUnsafeBytes(of: (length ?? UInt32(message.utf8.count)).bigEndian) {
            Data($0)
        }
        frame.append(Data(message.utf8))
        _ = frame.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
    }

    func hello() { say(#"{"version":1,"type":"hello","id":0,"body":{"protocol":1}}"#) }

    /// The next frame of the daemon.
    func heard() -> [String: Any] {
        func exactly(_ count: Int) -> Data {
            var out = Data(count: count)
            out.withUnsafeMutableBytes { bytes in
                var at = 0
                while at < count {
                    let n = Darwin.read(fd, bytes.baseAddress! + at, count - at)
                    if n <= 0 { return }
                    at += n
                }
            }
            return out
        }
        let length = exactly(4).reduce(0) { $0 << 8 | Int($1) }
        return (try? JSONSerialization.jsonObject(with: exactly(length)) as? [String: Any]) ?? [:]
    }
}

private struct Empty: Encodable, Sendable {}

/// The code with which a request ends when the helper does this after it got it.
private func code(_ does: @escaping @Sendable (Peer) -> Void, timeout: Duration = .seconds(30))
    async -> String
{
    let peer = Peer()
    peer.hello()
    let other = Thread {
        _ = peer.heard()
        does(peer)
    }
    other.start()
    do {
        _ = try await peer.connection.request("get", Empty(), timeout: timeout)
        return "answered"
    } catch let error as RemoteError {
        return error.code
    } catch {
        return "another error"
    }
}

@Suite struct RemoteConnectionTests {
    @Test func anAnswerAndAnErrorComeBack() async {
        #expect(
            await code { $0.say(#"{"version":1,"type":"answer","id":1,"body":{}}"#) } == "answered")
        #expect(
            await code {
                $0.say(
                    #"{"version":1,"type":"error","id":1,"body":{"code":"run_not_found","message":"no"}}"#
                )
            } == "run_not_found")
    }

    @Test(arguments: [
        #"{"version":2,"type":"answer","id":1,"body":{}}"#,
        #"{"version":1,"type":"answer","id":7,"body":{}}"#,
        #"{"version":1,"type":"answer","id":1,"body":{},"more":1}"#,
        #"{"version":1,"type":"event","id":1,"body":{}}"#,
        #"{"version":1,"type":"hello","id":0,"body":{"protocol":1}}"#,
        "not json",
    ])
    func aMessageThatIsNotAllowedEndsEverything(_ message: String) async {
        #expect(await code { $0.say(message) } == "helper_fault")
    }

    @Test func aFrameThatIsTooLongIsNotRead() async {
        #expect(await code { $0.say("", length: 1 << 30) } == "helper_fault")
    }

    @Test func aHelperThatSaysNothingIsGivenUp() async {
        #expect(await code({ _ in }, timeout: .milliseconds(200)) == "timeout")
    }

    @Test func aHelperThatEndsEndsTheRequest() async {
        #expect(await code { _ = shutdown($0.fd, SHUT_RDWR) } == "no_connection")
    }

    @Test func aHelperThatDoesNotStopIsStopped() async {
        let peer = Peer()
        peer.hello()
        let flood = Thread {
            _ = peer.heard()
            let filler = String(repeating: "a", count: 1 << 18)
            for _ in 0..<64 {
                peer.say(#"{"version":1,"type":"event","id":1,"body":{"data":"\#(filler)"}}"#)
            }
        }
        flood.start()
        let (stream, events) = AsyncStream<RemoteMessage>.makeStream()
        var codeOfEnd = "answered"
        do {
            _ = try await peer.connection.request("follow", Empty(), events: events, timeout: nil)
        } catch let error as RemoteError {
            codeOfEnd = error.code
        } catch {}
        #expect(codeOfEnd == "helper_fault")
        var count = 0
        for await _ in stream { count += 1 }
        #expect(count < 32)
    }

    @Test func aHelperThatReadsNothingDoesNotHoldTheCaller() async {
        let peer = Peer()
        peer.hello()
        let large = String(repeating: "a", count: 900_000)
        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: RemoteError.self) {
            _ = try await peer.connection.request(
                "input", ["data": large], timeout: .milliseconds(200))
        }
        #expect(clock.now - start < .seconds(20))
    }

    @Test func nothingIsAnsweredBeforeHello() async {
        let peer = Peer()
        let other = Thread {
            _ = peer.heard()
            peer.say(#"{"version":1,"type":"answer","id":1,"body":{}}"#)
        }
        other.start()
        await #expect(throws: RemoteError.self) {
            _ = try await peer.connection.request("get", Empty())
        }
    }
}

/// The real av-remote under remote.sb, when `AV_REMOTE` names a build of it.
@Suite struct RemoteHelperTests {
    static let helper = ProcessInfo.processInfo.environment["AV_REMOTE"]
    static let profile = URL(filePath: #filePath).deletingLastPathComponent()
        .appending(path: "../../../../sandbox/remote.sb").standardizedFileURL.path

    @Test(.enabled(if: helper != nil))
    func theHelperStartsInItsSandboxAndAnswers() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(
            path: "remote-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let supervisor = HelperSupervisor(logSink: { _ in })
        let started = try await RemoteHelper.start(
            supervisor: supervisor, executable: try #require(Self.helper), profile: Self.profile,
            folder: folder.path)
        let answer = try await started.connection.request("new-key", Empty(), timeout: .seconds(30))
        let key = try #require(try JSONSerialization.jsonObject(with: answer) as? [String: String])
        #expect(key["public_key"]?.isEmpty == false)
        started.connection.close()
        #expect(await started.process.waitForExit(timeout: .seconds(20)) == .exited(code: 0))
    }
}
