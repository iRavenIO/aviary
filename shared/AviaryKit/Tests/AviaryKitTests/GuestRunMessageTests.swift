import Foundation
import Testing

@testable import AviaryKit

/// The run-VM messages and the terminal frames of M2a (plan section 3). The fixtures of
/// `tests/fixtures/vsock/` carry one case for each refusal; the tests here add the refusals
/// a fixture would make too large and the checks of what the code writes.
extension GuestFixtures {
    static let runId = "run_" + ulid

    static let configureRun = ConfigureRun(
        runId: runId, mountPath: "/Users/dev/projects/demo",
        guestUser: RunGuestUser(name: "agent", uid: 1000, gid: 1000, home: "/home/agent"),
        workingFolder: "/Users/dev/projects/demo/packages/app",
        environment: ["LANG": "en_US.UTF-8", "TERM": "xterm-256color"],
        argv: ["claude", "--version"], caCertificate: "",
        vmLocalFolders: ["node_modules", "packages/app/node_modules"],
        homeFiles: [
            RunHomeFile(
                path: ".claude.json", mode: "0600", data: Array("{\"theme\":\"dark\"}\n".utf8)),
            RunHomeFile(path: ".config/aviary/empty", mode: "0644", data: []),
        ])

    static func run(_ change: (inout ConfigureRun) -> Void) -> Message {
        var run = configureRun
        change(&run)
        return .host(.configureRun(run))
    }

    /// configure-run-minimal with these persist entries.
    static func persist(_ entries: [String]) -> Message {
        run {
            $0.workingFolder = $0.mountPath
            $0.environment = [:]
            $0.argv = ["/bin/bash"]
            $0.vmLocalFolders = []
            $0.homeFiles = []
            $0.persist = entries
        }
    }

    static func start(_ change: (inout StartAgent) -> Void = { _ in }) -> Message {
        var start = StartAgent(
            columns: 80, rows: 24, term: "xterm-256color", stdin: .tty, stdout: .tty,
            stderr: .tty)
        change(&start)
        return .host(.startAgent(start))
    }

    static func toGuest(_ frame: TerminalFrame) -> Message { .terminal(frame, .toGuest) }
    static func fromGuest(_ frame: TerminalFrame) -> Message { .terminal(frame, .fromGuest) }

    static let runExpected: [String: Message] = [
        "agent-exited": .guest(.agentExited(AgentExited(code: 0, signal: 0))),
        "agent-exited-signal": .guest(.agentExited(AgentExited(code: 0, signal: 9))),
        "agent-exited-max": .guest(.agentExited(AgentExited(code: 255, signal: 64))),
        "configure-run": .host(.configureRun(configureRun)),
        "configure-run-minimal": run {
            $0.workingFolder = $0.mountPath
            $0.environment = [:]
            $0.argv = ["/bin/bash"]
            $0.vmLocalFolders = []
            $0.homeFiles = []
        },
        "configure-run-empty-later-argument": run { $0.argv = ["sh", "-c", ""] },
        "configure-run-with-ca": run {
            $0.caCertificate =
                "-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n"
        },
        "configure-run-mount-path-max": run {
            let path = "/" + String(repeating: "a", count: 4095)
            $0.mountPath = path
            $0.workingFolder = path
            $0.argv = ["x"]
            $0.environment = [:]
            $0.vmLocalFolders = []
            $0.homeFiles = []
        },
        "configure-run-user-max-ids": run {
            $0.guestUser.uid = 65534
            $0.guestUser.gid = 65534
        },
        "configure-run-env-value-max": run {
            $0.environment = ["A": String(repeating: "x", count: 2048)]
        },
        "configure-run-env-64-entries": run {
            $0.environment = Dictionary(uniqueKeysWithValues: (0..<64).map { ("V\($0)", "1") })
        },
        "configure-run-argv-64-entries": run { $0.argv = Array(repeating: "a", count: 64) },
        "configure-run-argv-max": run { $0.argv = [String(repeating: "a", count: 1024)] },
        "configure-run-argv-newline": run { $0.argv = ["claude", "a\nb"] },
        "configure-run-local-folders-max-length": run {
            $0.vmLocalFolders = [String(repeating: "a", count: 512)]
        },
        "configure-run-local-folders-64-entries": run {
            $0.vmLocalFolders = (0..<64).map { "d\($0)" }
        },
        "configure-run-home-files-16-files": run {
            $0.homeFiles = (0..<16).map { RunHomeFile(path: "f\($0)", mode: "0600", data: []) }
        },
        "configure-run-home-files-65536-bytes": run {
            $0.homeFiles = [
                RunHomeFile(path: "a", mode: "0600", data: Array(repeating: 0x7A, count: 65536))
            ]
        },
        "configure-run-persist-one": persist(["~/.claude"]),
        "configure-run-persist-two": persist(["~/.claude", "~/.config/aviary"]),
        "configure-run-persist-eight": persist((0..<8).map { "~/d\($0)" }),
        "configure-run-persist-long-max": persist(["~/" + String(repeating: "a", count: 512)]),
        "configure-run-persist-unicode": persist(["~/caf\u{E9}"]),
        "configure-run-persist-sibling-prefix": persist(["~/a", "~/ab"]),
        "start-agent": start(),
        "start-agent-pipes": start {
            $0.stdin = .pipe
            $0.stdout = .pipe
            $0.stderr = .pipe
        },
        "start-agent-mixed": start { $0.stdout = .pipe },
        "start-agent-max": start {
            $0.columns = 65535
            $0.rows = 65535
            $0.term = String(repeating: "x", count: 64)
        },
        "start-agent-min": start {
            $0.columns = 1
            $0.rows = 1
            $0.term = "a"
        },
        "signal-term": .host(.signal(.term)),
        "signal-int": .host(.signal(.int)),
        "signal-hup": .host(.signal(.hup)),
        "signal-quit": .host(.signal(.quit)),
        "signal-kill": .host(.signal(.kill)),
        "flush": .host(.flush(Flush(token: "ck_01"))),
        "flush-token-max": .host(.flush(Flush(token: String(repeating: "a", count: 128)))),
        "flushed": .guest(.flushed(Flushed(token: "ck_01", frozen: 3, synced: true))),
        "flushed-not-synced": .guest(.flushed(Flushed(token: "ck_01", frozen: 0, synced: false))),
        "flushed-frozen-max": .guest(
            .flushed(
                Flushed(
                    token: String(repeating: "a", count: 128), frozen: 4_194_304, synced: true))),
        "terminal-data-to-guest": toGuest(.data(Array("hello\r\n".utf8))),
        "terminal-data-from-guest": fromGuest(.data(Array("$ ".utf8))),
        "terminal-data-empty": toGuest(.data([])),
        "terminal-data-binary": fromGuest(.data((0...255).map { UInt8($0) })),
        "terminal-data-max": toGuest(.data(Array(repeating: 0x61, count: 65536))),
        "terminal-resize": toGuest(.resize(rows: 24, columns: 80)),
        "terminal-resize-max": toGuest(.resize(rows: 65535, columns: 65535)),
        "terminal-resize-min": toGuest(.resize(rows: 1, columns: 1)),
        "terminal-signal-hup": toGuest(.signal(.hup)),
        "terminal-signal-int": toGuest(.signal(.int)),
        "terminal-signal-quit": toGuest(.signal(.quit)),
        "terminal-signal-term": toGuest(.signal(.term)),
        "terminal-exit": fromGuest(.exit(code: 0, signal: 0)),
        "terminal-exit-code": fromGuest(.exit(code: 3, signal: 0)),
        "terminal-exit-signal": fromGuest(.exit(code: 0, signal: 9)),
        "terminal-exit-max": fromGuest(.exit(code: 255, signal: 64)),
        "terminal-end-of-input": toGuest(.endOfInput),
        "terminal-stderr": fromGuest(.stderr(Array("oops\n".utf8))),
        "terminal-stderr-empty": fromGuest(.stderr([])),
        "terminal-stderr-max": fromGuest(.stderr(Array(repeating: 0x62, count: 65536))),
    ]

    /// Checks one case of the terminal channel against its bytes.
    static func checkTerminal(_ testCase: Case, _ bytes: [UInt8]) throws {
        let direction: TerminalDirection =
            testCase.direction == "hostToGuest" ? .toGuest : .fromGuest
        func frames() throws -> [Frame] {
            var decoder = TerminalFrame.makeDecoder()
            var input = bytes[...]
            var result: [Frame] = []
            while let frame = try decoder.next(from: &input) { result.append(frame) }
            try decoder.finish()
            return result
        }
        switch testCase.expect {
        case .refuseFrame:
            #expect(throws: AviaryError.self, "\(testCase.name)") { try frames() }
        case .refuseMessage:
            let list = try frames()
            #expect(list.count == 1, "\(testCase.name)")
            let frame = try #require(list.first)
            #expect(throws: AviaryError.self, "\(testCase.name)") {
                try TerminalFrame.decode(frame: frame, direction: direction)
            }
        case .value:
            let list = try frames()
            #expect(list.count == 1, "\(testCase.name)")
            let frame = try #require(list.first)
            let value = try TerminalFrame.decode(frame: frame, direction: direction)
            let expected = try #require(expected[testCase.name])
            #expect(Message.terminal(value, direction) == expected, "\(testCase.name)")
            #expect(
                try expected.frame().encoded() == bytes, "\(testCase.name) encodes to the bytes")
        }
    }
}

@Suite struct GuestRunMessageTests {
    // MARK: Helpers

    private func payload(_ message: HostControlMessage) throws -> [UInt8] {
        try message.payload()
    }

    /// The canonical JSON of the base `configureRun`, as text, to change before decoding.
    private func baseJSON() throws -> String {
        String(decoding: try GuestFixtures.configureRun.asMessage.payload(), as: UTF8.self)
    }

    private func decodeRefused(_ json: String, _ comment: Comment? = nil) {
        #expect(throws: AviaryError.self, comment) {
            try HostControlMessage.decode(payload: Array(json.utf8))
        }
    }

    private func runRefused(_ change: (inout ConfigureRun) -> Void, _ comment: Comment) {
        var run = GuestFixtures.configureRun
        change(&run)
        // The writer refuses it...
        #expect(throws: AviaryError.self, comment) { try run.asMessage.payload() }
    }

    // MARK: Security: paths

    @Test func theMountPathCannotEscapeOrBeTheRoot() {
        for path in ["/", "/a/../b", "/a/./b", "/a//b", "/a/", "a/b", "", "/a\u{0}b", "/a\nb"] {
            runRefused(
                {
                    $0.mountPath = path
                    $0.workingFolder = path
                }, "mountPath \(path.debugDescription)")
        }
    }

    @Test func theWorkingFolderStaysInsideTheMountPath() {
        let mount = "/Users/dev/projects/demo"
        for folder in [
            "/Users/dev/projects", "/Users/dev/projects/demonstration",
            "/Users/dev/projects/demo/../other", "/Users/dev/other", "/", "relative",
            "/Users/dev/projects/demo/a/../../x",
        ] {
            runRefused(
                {
                    $0.mountPath = mount
                    $0.workingFolder = folder
                }, "\(folder)")
        }
        // The mount path itself and a folder below it are fine.
        var run = GuestFixtures.configureRun
        run.workingFolder = mount
        #expect(throws: Never.self) { try run.asMessage.payload() }
    }

    @Test func aPathRefusedOnTheWireIsRefusedWhenRead() throws {
        let base = try baseJSON()
        let mount = "/Users/dev/projects/demo"
        for (from, to) in [
            ("\"mountPath\":\"\(mount)\"", "\"mountPath\":\"/\""),
            ("\"mountPath\":\"\(mount)\"", "\"mountPath\":\"/Users/../etc\""),
            ("\"workingFolder\":\"\(mount)/packages/app\"", "\"workingFolder\":\"/etc\""),
            ("\"workingFolder\":\"\(mount)/packages/app\"", "\"workingFolder\":\"\(mount)x\""),
            ("\"home\":\"/home/agent\"", "\"home\":\"/\""),
            ("\"home\":\"/home/agent\"", "\"home\":\"/home/../root\""),
            ("\"node_modules\"", "\"../node_modules\""),
            ("\"node_modules\"", "\"/node_modules\""),
            ("\".claude.json\"", "\"../../etc/cron.d/x\""),
            ("\".claude.json\"", "\"/etc/passwd\""),
        ] {
            #expect(base.contains(from), "\(from) is in the base message")
            decodeRefused(base.replacingOccurrences(of: from, with: to), "\(to)")
        }
        // The base message itself is valid.
        #expect(throws: Never.self) {
            try HostControlMessage.decode(payload: Array(base.utf8))
        }
    }

    // MARK: Security: the user and the home files

    @Test func rootIsNotARunUser() {
        runRefused({ $0.guestUser.uid = 0 }, "uid 0")
        runRefused({ $0.guestUser.gid = 0 }, "gid 0")
        runRefused(
            {
                $0.guestUser.name = "root"
                $0.guestUser.uid = 0
                $0.guestUser.gid = 0
            }, "root")
        runRefused({ $0.guestUser.uid = 65535 }, "uid 65535, the no-user id")
        runRefused({ $0.guestUser.name = "a:b" }, "a colon in the name")
        runRefused({ $0.guestUser.name = "agent\n0" }, "a line break in the name")
    }

    @Test func aHomeFileCarriesNoSpecialBitsAndCannotLeaveTheHome() {
        func file(_ path: String = "a", _ mode: String = "0600") -> RunHomeFile {
            RunHomeFile(path: path, mode: mode, data: [1])
        }
        for mode in ["4755", "2755", "1777", "6755", "0800", "600", "00600", "", "0 00"] {
            runRefused({ $0.homeFiles = [file("a", mode)] }, "mode \(mode)")
        }
        // The last two hide a `/` from a split by character: a combining mark follows it.
        let hidden = ["a//\u{301}", "../\u{301}b"]
        let plain = ["../a", "a/../../b", "/etc/passwd", "", "a/", "./a", "a//b", "a\u{0}b"]
        for path in plain + hidden {
            runRefused({ $0.homeFiles = [file(path)] }, "path \(path.debugDescription)")
        }
        runRefused({ $0.homeFiles = [file("a"), file("a")] }, "the same path twice")
    }

    @Test func theHomeFilesTogetherAreLimited() throws {
        let half = Array(repeating: UInt8(0x41), count: GuestLimits.homeFilesBytes / 2)
        var run = GuestFixtures.configureRun
        run.homeFiles = [
            RunHomeFile(path: "a", mode: "0600", data: half),
            RunHomeFile(path: "b", mode: "0600", data: half),
        ]
        // Exactly 256 KiB passes and round-trips.
        let wire = try run.asMessage.payload()
        #expect(try HostControlMessage.decode(payload: wire) == run.asMessage)
        // One byte more is refused on write and on read.
        run.homeFiles[1].data.append(0x41)
        #expect(throws: AviaryError.self) { try run.asMessage.payload() }
        let over = String(decoding: wire, as: UTF8.self).replacingOccurrences(
            of: "\"data\":\"\(Data(half).base64EncodedString())\",\"mode\":\"0600\",\"path\":\"b\"",
            with:
                "\"data\":\"\(Data(half + [0x41]).base64EncodedString())\",\"mode\":\"0600\",\"path\":\"b\""
        )
        #expect(over != String(decoding: wire, as: UTF8.self), "the test changed the message")
        decodeRefused(over, "256 KiB plus one byte")
    }

    @Test func homeFileDataMustBeCanonicalBase64() throws {
        let base = try baseJSON()
        let good = Data("{\"theme\":\"dark\"}\n".utf8).base64EncodedString()
        #expect(base.contains(good))
        for bad in [
            String(good.dropLast()), good + "\n", good.replacingOccurrences(of: "=", with: ""),
            " " + good, "QR==", "_-8=", "####",
        ] {
            decodeRefused(base.replacingOccurrences(of: good, with: bad), "\(bad.debugDescription)")
        }
    }

    // MARK: Security: strict schema and size

    @Test func theWorstCaseConfigureRunFitsInOneFrame() throws {
        var run = GuestFixtures.configureRun
        // Every limit at its maximum, with the characters that cost the most JSON bytes.
        let quote = "\""  // two bytes in JSON; a control character would take six, but is refused
        run.mountPath = "/" + String(repeating: "a", count: 4095)
        run.workingFolder = run.mountPath
        run.guestUser.home = "/" + String(repeating: quote, count: 4095)
        run.environment = Dictionary(
            uniqueKeysWithValues: (0..<GuestLimits.environmentEntries).map {
                (
                    String(repeating: "A", count: 126) + String(format: "%02d", $0),
                    String(repeating: quote, count: GuestLimits.environmentValueBytes)
                )
            })
        run.argv = Array(
            // An argument may hold a line break, two bytes in JSON like the quote.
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
        let wire = try run.asMessage.payload()
        #expect(
            wire.count <= Frame.maxPayloadLength - GuestLimits.messageRoom, "\(wire.count) bytes")
        #expect(try HostControlMessage.decode(payload: wire) == run.asMessage)
        _ = try run.asMessage.frame()
    }

    @Test func aRunMessageNeedsEveryFieldAndTakesNoOther() throws {
        let base = try baseJSON()
        let object = try #require(
            JSONSerialization.jsonObject(with: Data(base.utf8)) as? [String: Any])
        for key in object.keys where key != "type" {
            var copy = object
            copy[key] = nil
            let data = try JSONSerialization.data(withJSONObject: copy)
            decodeRefused(String(decoding: data, as: UTF8.self), "without \(key)")
        }
        var extra = object
        extra["extra"] = 1
        decodeRefused(
            String(decoding: try JSONSerialization.data(withJSONObject: extra), as: UTF8.self),
            "an unknown field")
        // Inside the nested objects too.
        decodeRefused(
            base.replacingOccurrences(of: "\"gid\":1000", with: "\"gid\":1000,\"shell\":\"sh\""),
            "an unknown field in guestUser")
        decodeRefused(
            base.replacingOccurrences(
                of: "\"mode\":\"0600\"", with: "\"mode\":\"0600\",\"owner\":0"),
            "an unknown field in a home file")
    }

    @Test func aRunMessageSentTheWrongWayIsRefused() throws {
        let configure = try GuestFixtures.configureRun.asMessage.payload()
        #expect(throws: AviaryError.self) { try GuestControlMessage.decode(payload: configure) }
        let exited = try GuestControlMessage.agentExited(AgentExited(code: 0, signal: 0)).payload()
        #expect(throws: AviaryError.self) { try HostControlMessage.decode(payload: exited) }
        for json in [
            #"{"name":"TERM","type":"signal"}"#,
            #"{"columns":1,"rows":1,"stderr":"tty","stdin":"tty","stdout":"tty","term":"a","type":"startAgent"}"#,
        ] {
            #expect(throws: AviaryError.self) {
                try GuestControlMessage.decode(payload: Array(json.utf8))
            }
        }
    }

    @Test func theLaterRunMessagesStayRefused() {
        for json in [
            #"{"token":"t","type":"flushed"}"#, #"{"type":"collectState"}"#,
            #"{"errors":0,"loadedRules":0,"type":"sensorState"}"#,
        ] {
            #expect(throws: AviaryError.self) {
                try GuestControlMessage.decode(payload: Array(json.utf8))
            }
            #expect(throws: AviaryError.self) {
                try HostControlMessage.decode(payload: Array(json.utf8))
            }
        }
    }

    /// `flush` and `flushed` (M4, plan ruling H3): what the writer refuses, the direction rule,
    /// and the refusals of the reader beyond the fixtures.
    @Test func flushAndFlushedAreStrict() throws {
        let long = String(repeating: "a", count: GuestLimits.identifierBytes + 1)
        for message in [
            HostControlMessage.flush(Flush(token: long)), .flush(Flush(token: "")),
            .flush(Flush(token: "a/b")), .flush(Flush(token: "ck\u{0}")),
        ] {
            #expect(throws: AviaryError.self, "\(message)") { try message.payload() }
        }
        for message in [
            GuestControlMessage.flushed(Flushed(token: long, frozen: 0, synced: true)),
            .flushed(Flushed(token: "t", frozen: -1, synced: true)),
            .flushed(Flushed(token: "t", frozen: 4_194_305, synced: true)),
            .flushed(Flushed(token: "", frozen: 0, synced: true)),
        ] {
            #expect(throws: AviaryError.self, "\(message)") { try message.payload() }
        }

        let flushed = GuestControlMessage.flushed(Flushed(token: "t", frozen: 2, synced: false))
        let bytes = try flushed.payload()
        #expect(bytes == Array(#"{"frozen":2,"synced":false,"token":"t","type":"flushed"}"#.utf8))
        #expect(try GuestControlMessage.decode(payload: bytes) == flushed)
        #expect(throws: AviaryError.self) { try HostControlMessage.decode(payload: bytes) }
        let flush = try HostControlMessage.flush(Flush(token: "t")).payload()
        #expect(flush == Array(#"{"token":"t","type":"flush"}"#.utf8))
        #expect(throws: AviaryError.self) { try GuestControlMessage.decode(payload: flush) }

        for json in [
            #"{"frozen":1e300,"synced":true,"token":"t","type":"flushed"}"#,
            #"{"frozen":2.5,"synced":true,"token":"t","type":"flushed"}"#,
            #"{"frozen":2,"synced":"false","token":"t","type":"flushed"}"#,
            #"{"frozen":2,"synced":true,"token":"t","type":"flushed","frozen":3}"#,
            #"{"frozen":2,"synced":true,"thawed":true,"token":"t","type":"flushed"}"#,
        ] {
            #expect(throws: AviaryError.self, "\(json)") {
                try GuestControlMessage.decode(payload: Array(json.utf8))
            }
        }
        decodeRefused(#"{"token":"\#(long)","type":"flush"}"#, "a 129-byte token")
        decodeRefused(#"{"token":"t","type":"flush","pid":1}"#, "an unknown field")
        decodeRefused(#"{"token":["t"],"type":"flush"}"#, "a token as a list")
    }

    @Test func aSignalIsOneOfFiveNames() {
        for name in ["USR1", "term", "SIGTERM", "", "15", "TERM ", "KILL\u{0}"] {
            decodeRefused(#"{"name":"\#(name)","type":"signal"}"#, "\(name.debugDescription)")
        }
        #expect(RunSignal.allCases.map(\.number) == [15, 2, 1, 3, 9])
    }

    // MARK: Terminal frames

    @Test func aTerminalFrameThatTravelsTheWrongWayIsRefused() throws {
        let frames: [TerminalFrame] = [
            .resize(rows: 1, columns: 1), .signal(.term), .endOfInput,
            .exit(code: 0, signal: 0), .stderr([1]),
        ]
        for frame in frames {
            let allowedToGuest = frame.isAllowed(.toGuest)
            let wrong: TerminalDirection = allowedToGuest ? .fromGuest : .toGuest
            // Writing it the wrong way is refused...
            #expect(throws: AviaryError.self, "\(frame) written") {
                try frame.frame(direction: wrong)
            }
            // ...and so is reading it.
            let wire = try frame.frame(direction: allowedToGuest ? .toGuest : .fromGuest)
            #expect(throws: AviaryError.self, "\(frame) read") {
                try TerminalFrame.decode(frame: wire, direction: wrong)
            }
        }
        // Data goes both ways.
        for direction in [TerminalDirection.toGuest, .fromGuest] {
            let wire = try TerminalFrame.data([1]).frame(direction: direction)
            #expect(try TerminalFrame.decode(frame: wire, direction: direction) == .data([1]))
        }
    }

    @Test func aTerminalFrameOfTheWrongLengthOrValueIsRefused() throws {
        func refuse(_ type: UInt8, _ payload: [UInt8], _ direction: TerminalDirection) throws {
            let frame = try Frame(type: type, payload: payload)
            #expect(throws: AviaryError.self, "type \(type) payload \(payload.count)") {
                try TerminalFrame.decode(frame: frame, direction: direction)
            }
        }
        for count in [0, 1, 2, 3, 5, 8] {
            try refuse(0x02, Array(repeating: 1, count: count), .toGuest)
        }
        try refuse(0x02, [0, 0, 0, 1], .toGuest)
        try refuse(0x02, [0, 1, 0, 0], .toGuest)
        for number: UInt8 in [0, 4, 9, 10, 14, 16, 255] { try refuse(0x03, [number], .toGuest) }
        for count in [0, 2] { try refuse(0x03, Array(repeating: 15, count: count), .toGuest) }
        for count in [0, 1, 7, 9, 16] {
            try refuse(0x04, Array(repeating: 0, count: count), .fromGuest)
        }
        try refuse(0x04, [0, 0, 1, 0, 0, 0, 0, 0], .fromGuest)
        try refuse(0x04, [0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0], .fromGuest)
        try refuse(0x04, [0, 0, 0, 0, 0, 0, 0, 65], .fromGuest)
        try refuse(0x05, [0], .toGuest)
        for type: UInt8 in [0x00, 0x07, 0x08, 0x7F, 0xFF] { try refuse(type, [], .toGuest) }
        // Values out of range cannot be written either.
        #expect(throws: AviaryError.self) {
            try TerminalFrame.resize(rows: 0, columns: 1).frame(direction: .toGuest)
        }
        #expect(throws: AviaryError.self) {
            try TerminalFrame.resize(rows: 1, columns: 65536).frame(direction: .toGuest)
        }
        #expect(throws: AviaryError.self) {
            try TerminalFrame.signal(.kill).frame(direction: .toGuest)
        }
        #expect(throws: AviaryError.self) {
            try TerminalFrame.exit(code: 256, signal: 0).frame(direction: .fromGuest)
        }
        #expect(throws: AviaryError.self) {
            try TerminalFrame.exit(code: 0, signal: -1).frame(direction: .fromGuest)
        }
        let big = [UInt8](repeating: 0, count: GuestLimits.terminalPayloadBytes + 1)
        #expect(throws: AviaryError.self) { try TerminalFrame.data(big).frame(direction: .toGuest) }
        #expect(throws: AviaryError.self) {
            try TerminalFrame.stderr(big).frame(direction: .fromGuest)
        }
        try refuse(0x01, big, .toGuest)
    }

    @Test func theTerminalDecoderRefusesWhatIsNotATerminalFrame() throws {
        // A length over 64 KiB is refused at the header, before any payload is read.
        var decoder = TerminalFrame.makeDecoder()
        var input = ArraySlice<UInt8>([0, 1, 0, 1, 0x01])
        #expect(throws: AviaryError.self) { try decoder.next(from: &input) }
        // A type outside 0x01 to 0x06 is refused, and the decoder stays failed.
        decoder = TerminalFrame.makeDecoder()
        input = [0, 0, 0, 0, 0x07, 0, 0, 0, 0, 0x01]
        #expect(throws: AviaryError.self) { try decoder.next(from: &input) }
        #expect(throws: AviaryError.self) { try decoder.next(from: &input) }
        // The control channel's decoder does not read a terminal frame.
        #expect(throws: AviaryError.self) {
            try FrameDecoder.decodeAll(
                try TerminalFrame.endOfInput.frame(direction: .toGuest).encoded())
        }
        // And the terminal decoder does not read JSON as a message: type 0x01 is data.
        let json = try Frame(type: 0x01, payload: Array(#"{"type":"poweroff"}"#.utf8))
        #expect(try TerminalFrame.decode(frame: json, direction: .toGuest) == .data(json.payload))
    }

    @Test func signalNumbersAreLinuxNumbers() {
        #expect(RunSignal(number: 15) == .term)
        #expect(RunSignal(number: 2) == .int)
        #expect(RunSignal(number: 1) == .hup)
        #expect(RunSignal(number: 3) == .quit)
        #expect(RunSignal(number: 9) == .kill)
        #expect(RunSignal(number: 0) == nil)
        #expect(TerminalFrame.signal(.term).type == 0x03)
    }
}

extension ConfigureRun {
    var asMessage: HostControlMessage { .configureRun(self) }
}
