import Foundation
import Testing

@testable import AviaryKit

/// Guest protocol 12 (desktop SSH plan, task D3a): `ssh` in `configureRun`, checked as the
/// guest checks it.
@Suite struct GuestSSHMessageTests {
    private static let key =
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl a"

    private func run(_ key: String?) -> ConfigureRun {
        var run = GuestFixtures.configureRun
        run.ssh = key.map { ConfigureRunSSH(authorizedKey: $0) }
        return run
    }

    @Test func protocolNumbers() {
        #expect(GuestProtocol.firstSSHProtocol == 12)
        #expect(GuestProtocol.current >= GuestProtocol.firstSSHProtocol)
        #expect(GuestPort.ssh.rawValue == 1017)
        #expect(GuestPort.ssh.rawValue < GuestPort.firstUnprivilegedPort)
    }

    @Test func sshIsWrittenOnlyWhenSet() throws {
        let without = try run(nil).asMessage.payload()
        #expect(!String(decoding: without, as: UTF8.self).contains("\"ssh\""))
        #expect(try HostControlMessage.decode(payload: without) == run(nil).asMessage)
        let with = try run(Self.key).asMessage.payload()
        let text = String(decoding: with, as: UTF8.self)
        #expect(text.contains("\"ssh\":{\"authorizedKey\":\"\(Self.key)\"}"))
        #expect(try HostControlMessage.decode(payload: with) == run(Self.key).asMessage)
    }

    /// Negative: every refused form of the key, by the writer.
    @Test func keyRefusals() throws {
        let tail = "AAAAC3NzaC1lZDI1NTE5AAAAIOMq"
        let bad: [String] = [
            "", "ssh-ed25519", "ssh-ed25519 ", " ssh-ed25519 \(tail)",
            "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQ", "ecdsa-sha2-nistp256 \(tail)",
            "ssh-ed25519 \(tail)\nssh-ed25519 \(tail)", "ssh-ed25519 \(tail)\r",
            "ssh-ed25519 \(tail)\n", "ssh-ed25519 \(tail)\u{0}", "ssh-ed25519 \(tail)\t",
            "ssh-ed25519 \(tail)\u{7F}", "ssh-ed25519 \(tail)\u{85}",
            "command=\"x\" ssh-ed25519 \(tail)",
            "ssh-ed25519 " + String(repeating: "A", count: 501),
        ]
        for key in bad {
            #expect(throws: AviaryError.self, "\(key.debugDescription)") {
                try run(key).asMessage.payload()
            }
        }
        // The limit itself is accepted.
        let limit = "ssh-ed25519 " + String(repeating: "A", count: 500)
        #expect(limit.utf8.count == ConfigureRunSSH.maxKeyBytes)
        _ = try run(limit).asMessage.payload()
    }

    /// Negative: the reader refuses what the writer would, an empty object, and extra names.
    @Test func readerRefusals() throws {
        let text = String(decoding: try run(Self.key).asMessage.payload(), as: UTF8.self)
        let good = "\"ssh\":{\"authorizedKey\":\"\(Self.key)\"}"
        for (replacement, comment) in [
            ("\"ssh\":{}", "an empty object"),
            ("\"ssh\":{\"authorizedKey\":\"\(Self.key)\",\"extra\":1}", "an extra name"),
            ("\"ssh\":{\"authorizedKey\":\"ssh-rsa AAAA\"}", "an rsa key"),
            ("\"ssh\":{\"authorizedKey\":\"\(Self.key)\\nx\"}", "a line break"),
            ("\"ssh\":\"\(Self.key)\"", "a string"),
        ] {
            let changed = text.replacingOccurrences(of: good, with: replacement)
            #expect(changed != text)
            #expect(throws: AviaryError.self, "\(comment)") {
                try HostControlMessage.decode(payload: Array(changed.utf8))
            }
        }
    }
}
