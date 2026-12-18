import AviaryKit
import Foundation
import Synchronization

/// The SSH answers and record of one fake daemon (desktop SSH plan, D4).
struct SSHFake {
    /// The descriptor `openSSH` hands out; the system copies it, so the test keeps its own.
    /// Nil refuses with `refusal`.
    var gate: Int32?
    var refusal = AviaryError(.invalidState, message: "no SSH gate in the fake")
    var opened: [String] = []
    /// What `sshKeyPath` answers; nil answers `keyError`.
    var keyPath: String?
    var keyError = AviaryError(.internal, message: "no key in the fake")
    var keyCalls = 0
}

extension FakeDaemon {
    private static let sshFakes = Mutex<[ObjectIdentifier: SSHFake]>([:])

    /// Reads or changes this daemon's SSH answers.
    func sshFake<T>(_ body: (inout SSHFake) -> T) -> T {
        Self.sshFakes.withLock { body(&$0[ObjectIdentifier(self), default: SSHFake()]) }
    }

    func openSSH(runId: String, reply: @escaping @Sendable (FileHandle?, Data?) -> Void) {
        let fake = sshFake { fake -> SSHFake in
            fake.opened.append(runId)
            return fake
        }
        guard let gate = fake.gate else {
            reply(
                nil, XPCEnvelope.reply(Result<RunSummary, AviaryError>.failure(fake.refusal)).error)
            return
        }
        // The reply's handle is closed when the reply is done, so it gets its own copy.
        reply(FileHandle(fileDescriptor: dup(gate), closeOnDealloc: true), nil)
    }

    /// The Desktop run's gate: recorded as `desktop` in `opened`, answered as `openSSH` is.
    func desktopRoots(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(try! XPCEnvelope.encode(DesktopRootsReply(roots: [], custom: false)), nil)
    }

    func setDesktopRoots(roots: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(try! XPCEnvelope.encode(DesktopRootsReply(roots: [], custom: false)), nil)
    }

    func removeDesktopWritable(path: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(try! XPCEnvelope.encode(DesktopRootsReply(roots: [], custom: false)), nil)
    }

    func openDesktopSSH(reply: @escaping @Sendable (FileHandle?, Data?) -> Void) {
        openSSH(runId: "desktop", reply: reply)
    }

    func sshKeyPath(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let fake = sshFake { fake -> SSHFake in
            fake.keyCalls += 1
            return fake
        }
        guard let path = fake.keyPath else {
            reply(
                nil,
                XPCEnvelope.reply(Result<SSHKeyPathReply, AviaryError>.failure(fake.keyError)).error
            )
            return
        }
        reply(try! XPCEnvelope.encode(SSHKeyPathReply(path: path)), nil)
    }
}
