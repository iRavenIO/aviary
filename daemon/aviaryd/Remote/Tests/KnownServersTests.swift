import Foundation
import Testing

@testable import AviaryRemote

@Suite struct KnownServersTests {
    private func key(_ kind: String, _ tail: UInt8) -> Data {
        Data([0, 0, 0, UInt8(kind.utf8.count)]) + Data(kind.utf8) + Data([tail])
    }
    private func line(_ name: String, _ key: Data) -> String {
        "\(name) \(KnownServers.kind(of: key)) \(key.base64EncodedString())\n"
    }

    @Test func theListIsJudgedAsBySSH() {
        let good = key("ssh-ed25519", 1)
        let second = key("ssh-ed25519", 2)
        let rsa = key("ssh-rsa", 1)
        let cases: [(named: String, all: String, says: String)] = [
            ("", "", "unknown"),
            (line("a", good), line("a", good), "same"),
            (line("a", second), line("a", second), "other"),
            (line("a", rsa), line("a", rsa), "unknown"),
            ("", line("b", good), "elsewhere"),
            (line("a", good), "@revoked " + line("*", good), "other"),
            (line("a", second) + line("a", good), line("a", good), "same"),
            ("# Host a found\n" + "@cert-authority " + line("a", good), "", "elsewhere"),
            ("a b\n", "a b\n", "unknown"),
        ]
        for (named, all, says) in cases {
            #expect(
                KnownServers.judge(named: named, all: all, key: good) == says, "\(named)|\(all)")
        }
        #expect(KnownServers.kind(of: Data([0, 0, 0, 9, 1])) == "")
    }

    @Test func aNameIsLookedUpInTheListOfThePerson() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent(".ssh"), withIntermediateDirectories: true)
        let known = "AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"
        try Data("github.com ssh-ed25519 \(known)\n".utf8).write(
            to: home.appendingPathComponent(".ssh/known_hosts"))
        let key = try #require(Data(base64Encoded: known))
        #expect(await KnownServers.look(host: "github.com", key: key, home: home.path) == "same")
        #expect(
            await KnownServers.look(host: "evil.example", key: key, home: home.path) == "elsewhere")
        #expect(await KnownServers.look(host: "-R", key: Data([1]), home: home.path) == "unknown")
    }
}
