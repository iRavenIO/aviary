import Foundation
import Testing

@testable import AviaryKit

/// Guest protocol 11 and XPC 44 (shared folder plan, task W1): `filesystemMode` `direct`,
/// `protectedPaths` in `configureRun` and the access kind `path`. The fixtures of
/// gen_direct_fixtures.py carry one case for each refusal that fits; the tests here add the
/// checks of what the code writes, the worst case and the access kind.
extension GuestFixtures {
    static func direct(_ paths: [String]) -> Message {
        run {
            $0.filesystemMode = .direct
            $0.vmLocalFolders = []
            $0.protectedPaths = paths
        }
    }

    /// The value cases of gen_direct_fixtures.py; the Go side has directExpectedValues.
    static let directExpected: [String: Message] = [
        "configure-run-direct": direct([]),
        "configure-run-protected-paths": direct([".git/hooks", ".claude", ".envrc"]),
        "configure-run-protected-paths-max": direct(
            (0..<63).map { String(format: "p%02d", $0) }
                + [String(repeating: "q", count: ConfigureRun.protectedPathBytes)]),
    ]
}

@Suite struct GuestDirectMessageTests {
    private func directRun(_ paths: [String]) -> ConfigureRun {
        var run = GuestFixtures.configureRun
        run.filesystemMode = .direct
        run.vmLocalFolders = []
        run.protectedPaths = paths
        return run
    }

    private func refused(_ run: ConfigureRun, _ comment: Comment) {
        #expect(throws: AviaryError.self, comment) { try run.asMessage.payload() }
    }

    @Test func protocolNumbers() {
        #expect(GuestProtocol.current >= 11)
        #expect(GuestProtocol.firstDirectProtocol == 11)
        #expect(GuestProtocol.oldestAccepted <= GuestProtocol.firstDirectProtocol)
        #expect(RunFilesystemMode.allCases == [.isolated, .direct])
    }

    @Test func directRunsRoundTrip() throws {
        for paths in [[], [".git/hooks", ".claude", ".envrc"], ["a/b c/\u{E9}"]] {
            let run = directRun(paths)
            let wire = try run.asMessage.payload()
            let text = String(decoding: wire, as: UTF8.self)
            #expect(text.contains("\"filesystemMode\":\"direct\""))
            #expect(text.contains("\"protectedPaths\"") == !paths.isEmpty)
            #expect(try HostControlMessage.decode(payload: wire) == run.asMessage)
        }
        // An isolated run is written as before protocol 11.
        let isolated = try GuestFixtures.configureRun.asMessage.payload()
        #expect(!String(decoding: isolated, as: UTF8.self).contains("protectedPaths"))
    }

    /// Every rule of `protectedPaths`, refused by the writer.
    @Test func protectedPathsRefusals() throws {
        var isolated = GuestFixtures.configureRun
        isolated.protectedPaths = [".envrc"]
        refused(isolated, "protectedPaths on an isolated run")
        var withLocal = directRun([])
        withLocal.vmLocalFolders = ["node_modules"]
        refused(withLocal, "a direct run with VM-local folders")
        refused(
            directRun((0...ConfigureRun.maxProtectedPaths).map { String(format: "p%02d", $0) }),
            "65 entries")
        refused(
            directRun([String(repeating: "q", count: ConfigureRun.protectedPathBytes + 1)]),
            "256 bytes")
        refused(directRun([String(repeating: "\u{E9}", count: 128)]), "256 bytes of UTF-8")
        let bad = [
            "", "/etc/passwd", "/", ".", "..", ".git/../../etc", ".git/./hooks", ".git//hooks",
            ".git/hooks/", ".env\u{0}rc", ".env\nrc", ".env\trc", ".env\u{7F}rc", ".env\u{85}rc",
        ]
        for path in bad {
            refused(directRun([path]), "\(path.debugDescription)")
        }
        refused(directRun([".envrc", ".claude", ".envrc"]), "a path twice")
        // The limit itself is accepted.
        _ = try directRun([String(repeating: "q", count: ConfigureRun.protectedPathBytes)])
            .asMessage.payload()
    }

    /// The reader refuses a present but empty list and an entry over the limit.
    @Test func protectedPathsReaderRefusals() throws {
        let text = String(
            decoding: try directRun([".envrc"]).asMessage.payload(), as: UTF8.self)
        for (replacement, comment) in [
            ("[]", "an empty list"), ("[\"/etc\"]", "an absolute path"),
            ("[\"\(String(repeating: "q", count: 256))\"]", "256 bytes"),
            ("[\".envrc\",\".envrc\"]", "a path twice"),
        ] {
            let changed = text.replacingOccurrences(
                of: "\"protectedPaths\":[\".envrc\"]", with: "\"protectedPaths\":\(replacement)")
            #expect(changed != text)
            #expect(throws: AviaryError.self, "\(comment)") {
                try HostControlMessage.decode(payload: Array(changed.utf8))
            }
        }
    }

    /// The worst case of a direct `configureRun`, every field at its limit and no VM-local
    /// folder, fits one frame with `messageRoom` free.
    @Test func theWorstCaseDirectRunFitsInOneFrame() throws {
        let quote = "\""
        var run = directRun(
            (0..<ConfigureRun.maxProtectedPaths).map {
                String(format: "%02d", $0)
                    + String(repeating: quote, count: ConfigureRun.protectedPathBytes - 2)
            })
        run.mountPath = "/" + String(repeating: "a", count: GuestLimits.pathBytes - 1)
        run.workingFolder = run.mountPath
        run.guestUser.home = "/" + String(repeating: quote, count: GuestLimits.pathBytes - 1)
        run.environment = Dictionary(
            uniqueKeysWithValues: (0..<GuestLimits.environmentEntries).map {
                (
                    String(repeating: "A", count: 126) + String(format: "%02d", $0),
                    String(repeating: quote, count: GuestLimits.environmentValueBytes)
                )
            })
        run.argv = Array(
            repeating: String(repeating: "\n", count: GuestLimits.argumentBytes),
            count: GuestLimits.argvEntries)
        run.caCertificate = String(repeating: "\u{1}", count: GuestLimits.caCertificateBytes)
        run.homeFiles = (0..<GuestLimits.homeFiles).map {
            RunHomeFile(
                path: String(format: "%02d", $0) + String(repeating: quote, count: 510),
                mode: "0600",
                data: Array(
                    repeating: 0xFF, count: GuestLimits.homeFilesBytes / GuestLimits.homeFiles))
        }
        run.systemFiles = (0..<GuestLimits.systemFiles).map {
            RunSystemFile(
                path: "/etc/\($0)"
                    + String(repeating: quote, count: GuestLimits.systemFilePathBytes - 6),
                mode: "0600",
                data: Array(
                    repeating: 0xFF,
                    count: GuestLimits.systemFilesBytes / GuestLimits.systemFiles))
        }
        run.contextFiles = (0..<GuestLimits.contextFiles).map {
            RunContextFile(
                id: String(format: "%02d", $0)
                    + String(repeating: "a", count: GuestLimits.contextIdBytes - 2),
                base: .workspace,
                path: String(format: "%02d", $0)
                    + String(repeating: quote, count: GuestLimits.relativePathBytes - 2),
                folder: true)
        }
        let wire = try run.asMessage.payload()
        #expect(
            wire.count <= Frame.maxPayloadLength - GuestLimits.messageRoom, "\(wire.count) bytes")
        #expect(try HostControlMessage.decode(payload: wire) == run.asMessage)
    }

    @Test func pathKindAnswersAndTarget() {
        #expect(AccessRequestKind(rawValue: "path") == .path)
        #expect(AccessRequestKind.path.answers == [.deny, .session, .project])
        let request = AccessRequest(
            id: "a", runId: "r", kind: .path, target: ".envrc", source: .agent, raisedAt: 1)
        #expect(request.answers == [.deny, .session, .project])
        #expect(!request.answers.contains(.once))
        #expect(AccessRequest.maxPathTargetBytes == 1_024)
        for good in [
            ".envrc", ".git/hooks/pre-commit", "a b/\u{E9}",
            String(repeating: "a", count: AccessRequest.maxPathTargetBytes),
        ] {
            #expect(AccessRequest.isValidPathTarget(good), "\(good.prefix(40))")
        }
        for bad in [
            "", "/etc/passwd", "/", ".", "..", "../x", "a/../b", "./a", "a/.", "a//b", "a/",
            "a\u{0}b", "a\nb", "a\u{7F}b", "a\u{85}b",
            String(repeating: "a", count: AccessRequest.maxPathTargetBytes + 1),
            String(repeating: "\u{E9}", count: 513),
        ] {
            #expect(!AccessRequest.isValidPathTarget(bad), "\(bad.debugDescription.prefix(40))")
        }
    }

    /// A `path` request from the untrusted guest: a clean relative target and no port.
    @Test func pathRequestFromTheGuest() throws {
        func frame(_ target: String, port: Int = 0) -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            let quoted = String(decoding: try! encoder.encode(target), as: UTF8.self)
            return "{\"id\":\"req-1\",\"kind\":\"path\",\"port\":\(port),\"reason\":\"hook\","
                + "\"target\":\(quoted),\"type\":\"accessRequest\"}"
        }
        let message = try GuestControlMessage.decode(
            payload: Array(frame(".git/hooks/pre-commit").utf8))
        #expect(
            message
                == .accessRequest(
                    GuestAccessRequest(
                        id: "req-1", kind: .path, target: ".git/hooks/pre-commit", port: 0,
                        reason: "hook")))
        // An absolute folder is a Desktop run's request: the wire accepts the shape, and the
        // daemon accepts it only from a Desktop run and only inside its roots.
        #expect(AccessRequest.isValidDesktopFolderTarget("/Users/dev/code/app"))
        _ = try GuestControlMessage.decode(payload: Array(frame("/Users/dev/code/app").utf8))
        for bad in [
            "/", "//", "/a/../b", "/a/./b", "/a//b", "/a/", "/a\u{0}b", "/a\nb", "/a\u{7F}b",
            String(repeating: "/a", count: 600),
        ] {
            #expect(!AccessRequest.isValidDesktopFolderTarget(bad), "\(bad.prefix(30))")
            #expect(throws: AviaryError.self, "\(bad.prefix(30))") {
                try GuestControlMessage.decode(payload: Array(frame(bad).utf8))
            }
        }
        for bad in ["..", "a/../b", "a//b", "a/", "./a"] {
            #expect(throws: AviaryError.self, "\(bad)") {
                try GuestControlMessage.decode(payload: Array(frame(bad).utf8))
            }
            #expect(throws: AviaryError.self, "\(bad)") {
                try GuestControlMessage.accessRequest(
                    GuestAccessRequest(id: "a", kind: .path, target: bad, port: 0, reason: "")
                ).payload()
            }
        }
        #expect(throws: AviaryError.self, "a port") {
            try GuestControlMessage.decode(payload: Array(frame(".envrc", port: 22).utf8))
        }
    }
}
