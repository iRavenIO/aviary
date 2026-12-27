import Foundation
import Testing

@testable import AviaryKit

/// Guest protocol 6: systemFiles and contextFiles
/// in configureRun and the context messages. The fixtures carry one case for each refusal that
/// fits; the tests here add the byte limits a fixture would make too large and the checks of
/// what the code writes.
extension GuestFixtures {
    static let claudeMD = RunContextFile(
        id: "claude-md", base: .workspace, path: "CLAUDE.md", folder: false)

    static func contextData(
        _ status: ContextStatus = .ok, size: Int = 0, data: String = "", truncated: Bool = false
    ) -> Message {
        .guest(
            .contextData(
                ContextData(
                    request: 2, status: status, size: size, data: Array(data.utf8),
                    truncated: truncated)))
    }

    static func listed(_ status: ContextStatus, _ files: [ContextListedFile] = []) -> Message {
        .guest(.contextListed(ContextListed(request: 1, status: status, files: files)))
    }

    /// The value cases of gen_context_fixtures.py; the Go side has contextExpectedValues.
    static let contextExpected: [String: Message] = [
        "configure-run-context": run {
            $0.systemFiles = [
                RunSystemFile(
                    path: "/etc/claude-code/managed-settings.d/50-aviary-run.json", mode: "0644",
                    data: Array("{}\n".utf8))
            ]
            $0.contextFiles = [
                claudeMD,
                RunContextFile(id: "memory", base: .home, path: ".claude/projects", folder: true),
            ]
        },
        "configure-run-system-files-max": run {
            $0.systemFiles =
                (0..<3).map {
                    RunSystemFile(path: "/etc/a\($0)", mode: "0600", data: Array("x".utf8))
                } + [
                    RunSystemFile(
                        path: "/etc/" + String(repeating: "b", count: 251), mode: "0644",
                        data: Array("{}\n".utf8))
                ]
        },
        "configure-run-context-files-max": run {
            $0.contextFiles =
                (0..<15).map {
                    RunContextFile(
                        id: String(format: "e%02d", $0), base: .workspace, path: "f\($0)",
                        folder: false)
                } + [
                    RunContextFile(
                        id: String(repeating: "z", count: 32), base: .home,
                        path: String(repeating: "p", count: 512), folder: true)
                ]
        },
        "context-list": .host(.contextList(ContextList(request: 1, entry: "claude-md"))),
        "context-list-max": .host(
            .contextList(
                ContextList(
                    request: GuestLimits.maxSafeInteger, entry: String(repeating: "a", count: 32)))),
        "context-list-request-zero": .host(
            .contextList(ContextList(request: 0, entry: "claude-md"))),
        "context-read": .host(.contextRead(ContextRead(request: 2, entry: "memory", index: 0))),
        "context-read-index-max": .host(
            .contextRead(ContextRead(request: 2, entry: "memory", index: 63))),
        "context-listed": listed(
            .ok,
            [
                ContextListedFile(name: "a.md", size: 10),
                ContextListedFile(name: "sub/b.md", size: 0),
            ]),
        "context-listed-file-entry": listed(.ok, [ContextListedFile(name: "", size: 5)]),
        "context-listed-not-found": listed(.notFound),
        "context-listed-refused": listed(.refused),
        "context-listed-failed": listed(.failed),
        "context-listed-max": .guest(
            .contextListed(
                ContextListed(
                    request: GuestLimits.maxSafeInteger, status: .ok,
                    files: (0..<63).map {
                        ContextListedFile(
                            name: String(format: "f%02d", $0), size: GuestLimits.maxSafeInteger)
                    } + [ContextListedFile(name: String(repeating: "n", count: 512), size: 1)]))),
        "context-data": contextData(size: 5, data: "hello"),
        "context-data-truncated": contextData(size: 1000, data: "hello", truncated: true),
        "context-data-empty-file": contextData(),
        "context-data-binary": .guest(
            .contextData(
                ContextData(
                    request: 2, status: .ok, size: 4, data: [0x00, 0xFF, 0x1B, 0x0A],
                    truncated: false))),
        "context-data-notFound": contextData(.notFound),
        "context-data-refused": contextData(.refused),
        "context-data-failed": contextData(.failed),
    ]
}

@Suite struct GuestContextMessageTests {
    private func runRefused(_ change: (inout ConfigureRun) -> Void, _ comment: Comment) {
        var run = GuestFixtures.configureRun
        change(&run)
        #expect(throws: AviaryError.self, comment) { try run.asMessage.payload() }
    }

    private func hostRefused(_ message: HostControlMessage, _ comment: Comment) {
        #expect(throws: AviaryError.self, comment) { try message.payload() }
    }

    private func guestRefused(_ message: GuestControlMessage, _ comment: Comment) {
        #expect(throws: AviaryError.self, comment) { try message.payload() }
        // The reader refuses it too: the payload is built by hand.
    }

    private func guestDecodeRefused(_ json: String, _ comment: Comment) {
        #expect(throws: AviaryError.self, comment) {
            try GuestControlMessage.decode(payload: Array(json.utf8))
        }
    }

    private func hostDecodeRefused(_ json: String, _ comment: Comment) {
        #expect(throws: AviaryError.self, comment) {
            try HostControlMessage.decode(payload: Array(json.utf8))
        }
    }

    private func base64(_ count: Int) -> String {
        Data(repeating: 0x41, count: count).base64EncodedString()
    }

    @Test func withoutTheListsTheMessageHasNoProtocol6Field() throws {
        let wire = String(
            decoding: try GuestFixtures.configureRun.asMessage.payload(), as: UTF8.self)
        #expect(!wire.contains("systemFiles"))
        #expect(!wire.contains("contextFiles"))
        // An empty list on the wire is refused: the writer leaves it out.
        let base = wire.replacingOccurrences(
            of: #""type":"configureRun""#, with: #""type":"configureRun","systemFiles":[]"#)
        hostDecodeRefused(base, "an empty systemFiles")
        let other = wire.replacingOccurrences(
            of: #""type":"configureRun""#, with: #""type":"configureRun","contextFiles":[]"#)
        hostDecodeRefused(other, "an empty contextFiles")
    }

    // MARK: Security: system files

    @Test func systemFilesStayUnderEtcWithTwoModes() {
        let fine = RunSystemFile(path: "/etc/x", mode: "0644", data: [])
        for path in [
            "/root/.ssh/authorized_keys", "/etc", "/etc/", "/etcx/a", "/etc/../root/x", "/etc/x/",
            "/etc//x", "/etc/./x", "etc/x", "/etc/a\u{0}b",
            "/etc/" + String(repeating: "a", count: 252),
        ] {
            runRefused(
                { $0.systemFiles = [RunSystemFile(path: path, mode: "0644", data: [])] }, "\(path)")
        }
        for mode in ["0755", "4644", "644", "0666", "0400", ""] {
            runRefused(
                { $0.systemFiles = [RunSystemFile(path: "/etc/x", mode: mode, data: [])] },
                "\(mode)")
        }
        runRefused({ $0.systemFiles = [fine, fine] }, "the same path twice")
        runRefused(
            {
                $0.systemFiles = (0..<17).map {
                    RunSystemFile(path: "/etc/\($0)", mode: "0600", data: [])
                }
            },
            "seventeen files")
    }

    @Test func systemFilesHoldTheirLimitInAll() throws {
        let quarter = GuestLimits.systemFilesBytes / 4
        func files(_ extra: Int) -> [RunSystemFile] {
            (0..<4).map {
                RunSystemFile(
                    path: "/etc/f\($0)", mode: "0600",
                    data: Array(repeating: 0x41, count: quarter + ($0 == 3 ? extra : 0)))
            }
        }
        var run = GuestFixtures.configureRun
        run.systemFiles = files(0)
        let wire = String(decoding: try run.asMessage.payload(), as: UTF8.self)
        #expect(try HostControlMessage.decode(payload: Array(wire.utf8)) == .configureRun(run))
        runRefused({ $0.systemFiles = files(1) }, "the limit and one byte")
        // The reader refuses it too.
        let last = base64(quarter)
        let range = try #require(wire.range(of: last, options: .backwards))
        hostDecodeRefused(
            wire.replacingCharacters(in: range, with: base64(quarter + 1)),
            "the limit and one byte")
        // One file alone over the whole limit, refused before its base64 is decoded.
        run.systemFiles = [RunSystemFile(path: "/etc/x", mode: "0600", data: Array("x".utf8))]
        let one = String(decoding: try run.asMessage.payload(), as: UTF8.self)
        hostDecodeRefused(
            one.replacingOccurrences(
                of: #""data":"eA==""#,
                with: "\"data\":\"\(base64(GuestLimits.systemFilesBytes + 3))\""),
            "one file over the limit")
    }

    /// Protocol 16 (lean context): 16 files and 32 KiB in all are accepted; a 17th
    /// file or one byte more is refused by the writer and the reader. The numbers are written
    /// out so a change of a limit fails here.
    @Test func protocol13SystemFilesHold16FilesAnd32KiB() throws {
        func files(_ count: Int, extra: Int) -> [RunSystemFile] {
            (0..<count).map {
                RunSystemFile(
                    path: "/etc/claude-code/.claude/agents/a\($0).md", mode: "0644",
                    data: Array(repeating: 0x41, count: 2_048 + ($0 == count - 1 ? extra : 0)))
            }
        }
        var run = GuestFixtures.configureRun
        run.systemFiles = files(16, extra: 0)
        let wire = String(decoding: try run.asMessage.payload(), as: UTF8.self)
        #expect(try HostControlMessage.decode(payload: Array(wire.utf8)) == .configureRun(run))
        runRefused({ $0.systemFiles = files(16, extra: 1) }, "32 KiB and one byte")
        runRefused({ $0.systemFiles = files(17, extra: 0) }, "seventeen files")
        let last = base64(2_048)
        let range = try #require(wire.range(of: last, options: .backwards))
        hostDecodeRefused(
            wire.replacingCharacters(in: range, with: base64(2_049)), "32 KiB and one byte")
    }

    // MARK: Security: context entries

    @Test func contextEntriesAreRelativeWithAPlainId() {
        func with(_ change: (inout RunContextFile) -> Void) -> [RunContextFile] {
            var file = GuestFixtures.claudeMD
            change(&file)
            return [file]
        }
        for id in ["", "A", "a_b", "a.b", "a/b", "é", String(repeating: "a", count: 33)] {
            runRefused({ $0.contextFiles = with { $0.id = id } }, "id \(id)")
        }
        for path in [
            "", "/etc/shadow", "a/../../b", "..", "./a", "a//b", "a/", "a\u{0}b",
            String(repeating: "p", count: 513),
        ] {
            runRefused({ $0.contextFiles = with { $0.path = path } }, "path \(path)")
        }
        runRefused(
            { $0.contextFiles = [GuestFixtures.claudeMD, GuestFixtures.claudeMD] }, "an id twice")
        let seventeen = (0..<17).map {
            RunContextFile(id: "e\($0)", base: .home, path: "a", folder: false)
        }
        runRefused({ $0.contextFiles = seventeen }, "seventeen entries")
        var run = GuestFixtures.configureRun
        run.contextFiles = Array(seventeen.prefix(16))
        #expect(throws: Never.self) { try run.asMessage.payload() }
    }

    @Test func aContextBaseIsHomeOrWorkspace() throws {
        var run = GuestFixtures.configureRun
        run.contextFiles = [GuestFixtures.claudeMD]
        let wire = String(decoding: try run.asMessage.payload(), as: UTF8.self)
        for base in ["root", "", "Home", "/"] {
            hostDecodeRefused(
                wire.replacingOccurrences(of: #""base":"workspace""#, with: "\"base\":\"\(base)\""),
                "base \(base)")
        }
    }

    @Test func contextRequestsKeepTheirLimits() {
        hostRefused(.contextList(ContextList(request: -1, entry: "a")), "a negative request")
        hostRefused(
            .contextList(ContextList(request: GuestLimits.maxSafeInteger + 1, entry: "a")),
            "a request over 2^53")
        hostRefused(.contextList(ContextList(request: 1, entry: "a/b")), "an entry path")
        hostRefused(.contextRead(ContextRead(request: 1, entry: "a", index: 64)), "index 64")
        hostRefused(.contextRead(ContextRead(request: 1, entry: "a", index: -1)), "index -1")
        hostRefused(.contextRead(ContextRead(request: 1, entry: "..", index: 0)), "entry ..")
    }

    // MARK: Security: the guest's answers

    @Test func aListingFromTheGuestIsChecked() {
        let ok = ContextStatus.ok
        func listed(_ status: ContextStatus, _ files: [ContextListedFile]) -> GuestControlMessage {
            .contextListed(ContextListed(request: 1, status: status, files: files))
        }
        guestRefused(listed(.failed, [ContextListedFile(name: "a", size: 0)]), "files when failed")
        guestRefused(
            listed(ok, (0..<65).map { ContextListedFile(name: "f\($0)", size: 0) }), "65 files")
        for name in ["/a", "a/../b", "..", "a//b", "a\u{0}b", String(repeating: "n", count: 513)] {
            guestRefused(listed(ok, [ContextListedFile(name: name, size: 0)]), "name \(name)")
        }
        guestRefused(listed(ok, [ContextListedFile(name: "a", size: -1)]), "a negative size")
        guestRefused(
            listed(
                ok, [ContextListedFile(name: "a", size: 0), ContextListedFile(name: "a", size: 1)]),
            "a name twice")
        // On decode.
        guestDecodeRefused(
            #"{"files":[],"request":1,"status":"error","type":"contextListed"}"#,
            "an unknown status")
        guestDecodeRefused(
            #"{"files":[{"name":"a","size":-1}],"request":1,"status":"ok","type":"contextListed"}"#,
            "a negative size")
        guestDecodeRefused(
            #"{"files":[{"name":"a","size":1}],"request":1,"status":"refused","type":"contextListed"}"#,
            "files when refused")
        guestDecodeRefused(
            #"{"files":[{"name":"../a","size":1}],"request":1,"status":"ok","type":"contextListed"}"#,
            "a name that climbs out")
    }

    /// Names are compared by bytes, as the guest does. Two names that are
    /// canonically equal but differ in bytes (NFC and NFD) are two files, so the listing the
    /// guest sends decodes and keeps both. With a `Set<String>` the decode throws and the
    /// control channel closes.
    @Test func canonicallyEqualNamesThatDifferInBytesAreTwoFiles() throws {
        let nfc = "\u{E9}.md"
        let nfd = "e\u{301}.md"
        #expect(nfc == nfd, "Swift compares them canonically; the check must not")
        let json =
            #"{"files":[{"name":"\#(nfc)","size":1},{"name":"\#(nfd)","size":2}],"#
            + #""request":1,"status":"ok","type":"contextListed"}"#
        let decoded = try GuestControlMessage.decode(payload: Array(json.utf8))
        guard case .contextListed(let listed) = decoded else {
            Issue.record("not a listing")
            return
        }
        #expect(listed.files.map { Array($0.name.utf8) } == [Array(nfc.utf8), Array(nfd.utf8)])
        // The writer keeps both too, and the same rule holds for system file paths.
        let message = GuestControlMessage.contextListed(listed)
        #expect(throws: Never.self) { try message.payload() }
        var run = GuestFixtures.configureRun
        run.systemFiles = [
            RunSystemFile(path: "/etc/\(nfc)", mode: "0644", data: []),
            RunSystemFile(path: "/etc/\(nfd)", mode: "0644", data: []),
        ]
        #expect(throws: Never.self) { try run.asMessage.payload() }
        // The same bytes twice are still refused.
        guestRefused(
            .contextListed(
                ContextListed(
                    request: 1, status: .ok,
                    files: [
                        ContextListedFile(name: nfd, size: 0),
                        ContextListedFile(name: nfd, size: 1),
                    ])),
            "the same bytes twice")
    }

    @Test func fileDataFromTheGuestIsChecked() {
        func data(_ status: ContextStatus, size: Int, _ bytes: [UInt8], truncated: Bool = false)
            -> GuestControlMessage
        {
            .contextData(
                ContextData(
                    request: 1, status: status, size: size, data: bytes, truncated: truncated))
        }
        guestRefused(data(.refused, size: 0, [0x41]), "data when refused")
        guestRefused(data(.notFound, size: 1, []), "a size when not found")
        guestRefused(data(.failed, size: 0, [], truncated: true), "truncated when failed")
        guestRefused(data(.ok, size: -1, []), "a negative size")
        guestRefused(data(.ok, size: 1, [0x41, 0x42]), "more data than the size")
        guestRefused(data(.ok, size: 3, [0x41, 0x42]), "short data, not truncated")
        guestRefused(data(.ok, size: 2, [0x41, 0x42], truncated: true), "whole data, truncated")
        guestDecodeRefused(
            #"{"data":"","request":1,"size":0,"status":"partial","truncated":false,"type":"contextData"}"#,
            "an unknown status")
        guestDecodeRefused(
            #"{"data":"QQ==","request":1,"size":1,"status":"refused","truncated":false,"type":"contextData"}"#,
            "data when refused")
        guestDecodeRefused(
            #"{"data":"","request":1,"size":-1,"status":"ok","truncated":false,"type":"contextData"}"#,
            "a negative size")
    }

    @Test func fileDataHolds256KiB() throws {
        let limit = GuestLimits.contextDataBytes
        let full = GuestControlMessage.contextData(
            ContextData(
                request: 1, status: .ok, size: limit * 4,
                data: Array(repeating: 0x61, count: limit),
                truncated: true))
        let wire = try full.payload()
        #expect(wire.count <= Frame.maxPayloadLength - GuestLimits.messageRoom)
        #expect(try GuestControlMessage.decode(payload: wire) == full)
        guestRefused(
            .contextData(
                ContextData(
                    request: 1, status: .ok, size: limit + 1,
                    data: Array(repeating: 0x61, count: limit + 1), truncated: false)),
            "256 KiB and one byte")
        let text = String(decoding: wire, as: UTF8.self)
        let old = Data(repeating: 0x61, count: limit).base64EncodedString()
        for count in [limit + 1, limit + 3] {
            let more = Data(repeating: 0x61, count: count).base64EncodedString()
            guestDecodeRefused(text.replacingOccurrences(of: old, with: more), "\(count) bytes")
        }
    }

    /// R22-1: systemFiles and contextFiles at their limits on top of the worst case of
    /// `theWorstCaseConfigureRunFitsInOneFrame` leave `messageRoom` free (with systemFilesBytes
    /// at 16 KiB they did not: 990,799 bytes). The new fields alone fit with room too.
    @Test func theProtocol6FieldsAtTheirLimits() throws {
        let quote = "\""
        var run = GuestFixtures.configureRun
        try addProtocol6Fields(&run)
        var wire = try run.asMessage.payload()
        #expect(
            wire.count <= Frame.maxPayloadLength - GuestLimits.messageRoom, "\(wire.count) bytes")
        #expect(try HostControlMessage.decode(payload: wire) == run.asMessage)
        // Every other field at its limit as well.
        run.agentForm = Array(repeating: 0xFF, count: GuestLimits.agentFormBytes)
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
        run.vmLocalFolders = (0..<GuestLimits.vmLocalFolders).map {
            String(format: "%03d", $0) + String(repeating: quote, count: 509)
        }
        run.homeFiles = (0..<GuestLimits.homeFiles).map {
            RunHomeFile(
                path: String(format: "%02d", $0) + String(repeating: quote, count: 510),
                mode: "0600",
                data: Array(
                    repeating: 0xFF, count: GuestLimits.homeFilesBytes / GuestLimits.homeFiles))
        }
        wire = try run.asMessage.payload()
        #expect(
            wire.count <= Frame.maxPayloadLength - GuestLimits.messageRoom, "\(wire.count) bytes")
        #expect(try HostControlMessage.decode(payload: wire) == run.asMessage)
        #expect(throws: AviaryError.self) {
            try Frame(type: 1, payload: Array(repeating: 0x20, count: Frame.maxPayloadLength + 1))
        }
    }

    private func addProtocol6Fields(_ run: inout ConfigureRun) throws {
        let quote = "\""
        run.systemFiles = (0..<GuestLimits.systemFiles).map {
            RunSystemFile(
                path: "/etc/" + String(format: "%02d", $0)
                    + String(repeating: quote, count: GuestLimits.systemFilePathBytes - 7),
                mode: "0600",
                data: Array(
                    repeating: 0xFF, count: GuestLimits.systemFilesBytes / GuestLimits.systemFiles))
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
    }
}
