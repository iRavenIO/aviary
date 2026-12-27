import Foundation
import Testing

@testable import AviaryKit

/// The vsock wire format: frames, the M1 control and event
/// messages, the protocol number of B13 and the ports of A1. The fixtures in
/// `tests/fixtures/vsock/` are the contract with the Go side.
@Suite struct GuestFrameTests {
    // MARK: Frames

    @Test func frameRoundTrip() throws {
        let frame = try Frame(type: 0x01, payload: Array("hello".utf8))
        let bytes = frame.encoded()
        #expect(bytes == [0, 0, 0, 5, 1] + Array("hello".utf8))
        #expect(try FrameDecoder.decodeAll(bytes) == [frame])
    }

    @Test func lengthIsBigEndian() throws {
        let frame = try Frame(type: 0x01, payload: [UInt8](repeating: 0x20, count: 0x01_0203))
        #expect(Array(frame.encoded().prefix(5)) == [0x00, 0x01, 0x02, 0x03, 0x01])
    }

    @Test func emptyPayloadFrame() throws {
        let frames = try FrameDecoder.decodeAll([0, 0, 0, 0, 1, 0, 0, 0, 0, 1])
        #expect(frames.count == 2)
        #expect(frames.allSatisfy { $0.payload.isEmpty && $0.type == 0x01 })
    }

    @Test func oneMebibytePayloadIsAccepted() throws {
        let payload = [UInt8](repeating: 0x61, count: Frame.maxPayloadLength)
        let frame = try Frame(type: 0x01, payload: payload)
        let decoded = try FrameDecoder.decodeAll(frame.encoded())
        #expect(decoded.count == 1)
        #expect(decoded.first?.payload.count == 1_048_576)
    }

    @Test func oneMebibytePlusOneIsRefused() {
        let payload = [UInt8](repeating: 0x61, count: Frame.maxPayloadLength + 1)
        #expect(throws: AviaryError.self) { try Frame(type: 0x01, payload: payload) }

        // The decoder refuses the length as soon as the header is complete.
        var decoder = FrameDecoder()
        var input: ArraySlice<UInt8> = [0x00, 0x10, 0x00, 0x01, 0x01]
        #expect(throws: AviaryError.self) { try decoder.next(from: &input) }
    }

    @Test func hugeLengthIsRefusedBeforeAnyPayload() {
        var decoder = FrameDecoder()
        var input: ArraySlice<UInt8> = [0xFF, 0xFF, 0xFF, 0xFF, 0x01]
        #expect(throws: AviaryError.self) { try decoder.next(from: &input) }
        #expect(decoder.bufferedByteCount <= Frame.headerLength)
    }

    @Test func lowerLimitIsHonoured() throws {
        var decoder = FrameDecoder(maxPayloadLength: 4)
        var input: ArraySlice<UInt8> = [0, 0, 0, 4, 1, 1, 2, 3, 4, 0, 0, 0, 5, 1]
        let first = try decoder.next(from: &input)
        #expect(first?.payload == [1, 2, 3, 4])
        #expect(throws: AviaryError.self) { try decoder.next(from: &input) }
    }

    @Test func byteByByteDelivery() throws {
        let frames = [
            try Frame(type: 0x01, payload: Array(#"{"type":"ready"}"#.utf8)),
            try Frame(type: 0x01, payload: []),
            try Frame(type: 0x01, payload: [UInt8](repeating: 0x7A, count: 300)),
        ]
        let bytes = frames.flatMap { $0.encoded() }
        var decoder = FrameDecoder()
        var received: [Frame] = []
        for byte in bytes {
            var input: ArraySlice<UInt8> = [byte]
            while let frame = try decoder.next(from: &input) {
                received.append(frame)
            }
            #expect(input.isEmpty)
            #expect(decoder.bufferedByteCount <= Frame.headerLength + 300)
        }
        try decoder.finish()
        #expect(received == frames)
    }

    @Test func decoderHoldsAtMostOneFrame() throws {
        let first = try Frame(type: 0x01, payload: [1, 2, 3])
        let second = try Frame(type: 0x01, payload: [4, 5])
        var input = (first.encoded() + second.encoded())[...]
        var decoder = FrameDecoder()
        #expect(try decoder.next(from: &input) == first)
        // The second frame is still in the caller's input, not in the decoder.
        #expect(Array(input) == second.encoded())
        #expect(decoder.bufferedByteCount == 0)
        #expect(try decoder.next(from: &input) == second)
        #expect(input.isEmpty)
        #expect(try decoder.next(from: &input) == nil)
    }

    @Test func shortFramesAreErrors() throws {
        for bytes: [UInt8] in [[0], [0, 0, 0], [0, 0, 0, 3, 1], [0, 0, 0, 3, 1, 9, 9]] {
            var decoder = FrameDecoder()
            var input = bytes[...]
            #expect(try decoder.next(from: &input) == nil)
            #expect(decoder.hasPartialFrame)
            #expect(throws: AviaryError.self) { try decoder.finish() }
            #expect(throws: AviaryError.self) { try FrameDecoder.decodeAll(bytes) }
        }
    }

    @Test func errorsAreSticky() throws {
        var decoder = FrameDecoder()
        var bad: ArraySlice<UInt8> = [0, 0, 0, 0, 0x09]
        #expect(throws: AviaryError.self) { try decoder.next(from: &bad) }
        var good = try Frame(type: 0x01, payload: []).encoded()[...]
        #expect(throws: AviaryError.self) { try decoder.next(from: &good) }
        #expect(throws: AviaryError.self) { try decoder.finish() }
    }

    @Test func unknownFrameTypeIsRefused() throws {
        for type: UInt8 in [0x00, 0x02, 0x05, 0xFF] {
            let bytes = [0, 0, 0, 0, type]
            #expect(throws: AviaryError.self) { try FrameDecoder.decodeAll(bytes) }
            // A frame of another type that reaches a message decoder is refused there too.
            let frame = try Frame(type: type, payload: Array(#"{"type":"ready"}"#.utf8))
            #expect(throws: AviaryError.self) { try GuestControlMessage.decode(frame: frame) }
        }
        // A decoder built for other types accepts them (the terminal channel).
        #expect(try FrameDecoder.decodeAll([0, 0, 0, 0, 0x05], allowedTypes: [0x05]).count == 1)
    }

    // MARK: Messages

    @Test func unknownMessageTypeAndFieldAreRefused() {
        let cases = [
            #"{"type":"reboot"}"#,
            #"{"type":"heartbeat","sequence":1,"time":2,"extra":3}"#,
            #"{"type":"ready","x":null}"#,
            #"{"type":"configureRun","runId":"run_1"}"#,
        ]
        for text in cases {
            #expect(throws: AviaryError.self) {
                try GuestControlMessage.decode(payload: Array(text.utf8))
            }
            #expect(throws: AviaryError.self) {
                try HostControlMessage.decode(payload: Array(text.utf8))
            }
        }
    }

    @Test(arguments: [
        "agentExited", "flushed", "sensorState", "configureRun", "startAgent", "signal", "flush",
        "collectState",
    ])
    func runVMMessagesAreRefusedInM1(type: String) {
        let payload = Array(#"{"type":"\#(type)"}"#.utf8)
        #expect(throws: AviaryError.self) { try GuestControlMessage.decode(payload: payload) }
        #expect(throws: AviaryError.self) { try HostControlMessage.decode(payload: payload) }
    }

    @Test func anyValidJSONIsRead() throws {
        let text = " {\r\n \"time\" : 7 ,\t\"type\":\"heartbeat\", \"sequence\":-0 }\n"
        let message = try GuestControlMessage.decode(payload: Array(text.utf8))
        #expect(message == .heartbeat(GuestHeartbeat(sequence: 0, time: 7)))
        #expect(
            String(decoding: try message.payload(), as: UTF8.self)
                == #"{"sequence":0,"time":7,"type":"heartbeat"}"#)
    }

    @Test func escapesAreRead() throws {
        let text = #"{"type":"status","state":"idle"}"#
        #expect(
            try GuestControlMessage.decode(payload: Array(text.utf8))
                == .status(GuestStatus(state: "idle")))
        let pair = #"{"type":"cleanImage","projectPath":"/a🐦\/b"}"#
        #expect(
            try HostControlMessage.decode(payload: Array(pair.utf8))
                == .cleanImage(CleanImage(projectPath: "/a\u{1F426}/b")))
    }

    @Test func nestingLimit() throws {
        // The object is depth 1, so seven lists inside it reach the limit of 8.
        func nested(_ lists: Int) -> [UInt8] {
            let open = String(repeating: "[", count: lists)
            let close = String(repeating: "]", count: lists)
            return Array(#"{"type":"ready","x":\#(open)\#(close)}"#.utf8)
        }
        var deepest = WireJSONParser(nested(7), context: "test")
        _ = try deepest.parseDocument()
        var tooDeep = WireJSONParser(nested(8), context: "test")
        #expect(throws: AviaryError.self) { try tooDeep.parseDocument() }
    }

    @Test func valueCountLimit() {
        let many = "[" + Array(repeating: "0", count: GuestLimits.jsonValues).joined(separator: ",")
        var parser = WireJSONParser(Array((many + "]").utf8), context: "test")
        #expect(throws: AviaryError.self) { try parser.parseDocument() }
    }

    @Test func encodingRefusesInvalidValues() {
        let guest: [GuestControlMessage] = [
            .hello(
                GuestHello(protocolNumber: 0, guestVersion: "1", os: "x", bootTime: 0, imageId: "")),
            .hello(
                GuestHello(protocolNumber: 1, guestVersion: "", os: "x", bootTime: 0, imageId: "")),
            .status(GuestStatus(state: "")),
            .heartbeat(GuestHeartbeat(sequence: -1, time: 0)),
            .heartbeat(GuestHeartbeat(sequence: GuestLimits.maxSafeInteger + 1, time: 0)),
            .stepResult(StepResult(index: 0, exitCode: 300, durationMs: 0)),
            .stepResult(StepResult(index: 0, exitCode: 0, durationMs: 0, lastEventSequence: -1)),
            .stepResult(
                StepResult(
                    index: 0, exitCode: 0, durationMs: 0,
                    lastEventSequence: GuestLimits.maxSafeInteger + 1)),
            .manifest(
                GuestManifest(
                    packages: [], runtimeVersions: [],
                    setuidFiles: [ManifestSetuidFile(path: "x", mode: "4755")])),
            .manifest(
                GuestManifest(
                    packages: [], runtimeVersions: [],
                    setuidFiles: [ManifestSetuidFile(path: "/x", mode: "0755")])),
            .manifest(
                GuestManifest(
                    packages: [ManifestPackage(name: "a", version: "1", architecture: "")],
                    runtimeVersions: [], setuidFiles: [])),
        ]
        for message in guest {
            #expect(throws: AviaryError.self) { try message.payload() }
        }
        let host: [HostControlMessage] = [
            .configureBuild(ConfigureBuild(buildId: "", caCertificate: "", environment: [:])),
            .configureBuild(
                ConfigureBuild(buildId: "b", caCertificate: "", environment: ["A=B": "c"])),
            .provisionStep(ProvisionStep(index: 0, name: "n", script: "s", timeoutMs: 0)),
            .cleanImage(CleanImage(projectPath: "relative")),
        ]
        for message in host {
            #expect(throws: AviaryError.self) { try message.payload() }
        }
        let event = GuestEventMessage(
            sequence: 0, body: .stepOutput(StepOutput(index: 0, stream: .stdout, data: [1])))
        #expect(throws: AviaryError.self) { try event.payload() }
        #expect(throws: AviaryError.self) { try EventAcknowledgement(sequence: -1).payload() }
    }

    @Test func scriptLengthLimit() throws {
        func step(_ length: Int) -> HostControlMessage {
            .provisionStep(
                ProvisionStep(
                    index: 0, name: "n", script: String(repeating: "x", count: length),
                    timeoutMs: 1_800_000))
        }
        let longest = step(GuestLimits.scriptBytes)
        #expect(try HostControlMessage.decode(frame: longest.frame()) == longest)
        #expect(throws: AviaryError.self) { try step(GuestLimits.scriptBytes + 1).payload() }
    }

    @Test func stepOutputLimit() throws {
        func event(_ count: Int) -> GuestEventMessage {
            GuestEventMessage(
                sequence: 1,
                body: .stepOutput(
                    StepOutput(
                        index: 0, stream: .stderr, data: [UInt8](repeating: 0xFF, count: count))))
        }
        let largest = event(GuestLimits.stepOutputBytes)
        #expect(try GuestEventMessage.decode(frame: largest.frame()) == largest)
        #expect(throws: AviaryError.self) { try event(GuestLimits.stepOutputBytes + 1).payload() }
        #expect(throws: AviaryError.self) { try event(0).payload() }
    }

    @Test func environmentLimit() throws {
        func build(_ count: Int) -> HostControlMessage {
            var environment: [String: String] = [:]
            for i in 0..<count { environment["V\(i)"] = "x" }
            return .configureBuild(
                ConfigureBuild(buildId: "build_1", caCertificate: "", environment: environment))
        }
        let full = build(GuestLimits.environmentEntries)
        #expect(try HostControlMessage.decode(frame: full.frame()) == full)
        #expect(throws: AviaryError.self) {
            try build(GuestLimits.environmentEntries + 1).payload()
        }
    }

    @Test func largeManifestFitsInAFrame() throws {
        let packages = (0..<GuestLimits.packages).map {
            ManifestPackage(name: "package-\($0)", version: "1.2.3-4ubuntu5", architecture: "arm64")
        }
        let message = GuestControlMessage.manifest(
            GuestManifest(
                packages: packages, runtimeVersions: [],
                setuidFiles: [ManifestSetuidFile(path: "/usr/bin/su", mode: "4755")]))
        #expect(try GuestControlMessage.decode(frame: message.frame()) == message)
    }

    /// R22-1: the largest valid message of each type, with every field at its limit and made of
    /// the characters that grow most under the JSON escapes, fits in one frame with
    /// `GuestLimits.messageRoom` to spare.
    @Test func everyValidMessageFitsAFrameWithRoom() throws {
        let control = "\u{1}"  // 6 bytes as \u0001
        let quote = "\""  // 2 bytes as \"
        func text(_ character: String, _ count: Int) -> String {
            String(repeating: character, count: count)
        }
        func name(_ index: Int, _ length: Int) -> String {
            let head = "V\(index)_"
            return head + text("X", length - head.utf8.count)
        }
        let largest = GuestLimits.manifestFieldBytes
        let manifest = GuestManifest(
            packages: (0..<GuestLimits.packages).map { _ in
                ManifestPackage(
                    name: text(quote, largest), version: text(quote, largest),
                    architecture: text("a", GuestLimits.architectureBytes))
            },
            runtimeVersions: (0..<GuestLimits.runtimeVersions).map { _ in
                ManifestEntry(name: text(quote, largest), version: text(quote, largest))
            },
            setuidFiles: (0..<GuestLimits.setuidFiles).map { _ in
                ManifestSetuidFile(
                    path: "/" + text(control, GuestLimits.setuidPathBytes - 1), mode: "6755")
            })
        let top = GuestLimits.maxSafeInteger
        let guest: [GuestControlMessage] = [
            .hello(
                GuestHello(
                    protocolNumber: GuestLimits.protocolNumber.upperBound,
                    guestVersion: text(quote, GuestLimits.versionBytes),
                    os: text(quote, GuestLimits.osBytes), bootTime: EpochMicroseconds(top),
                    imageId: text("i", GuestLimits.identifierBytes),
                    guestInstanceId: text("g", GuestLimits.identifierBytes), nextAnswer: top)),
            .ready,
            .status(GuestStatus(state: text("s", GuestLimits.stateBytes))),
            .heartbeat(GuestHeartbeat(sequence: top, time: EpochMicroseconds(top))),
            .stepResult(
                StepResult(
                    index: GuestLimits.stepIndex.upperBound, exitCode: -1, durationMs: top,
                    lastEventSequence: top)),
            .manifest(manifest),
        ]
        var environment: [String: String] = [:]
        for index in 0..<GuestLimits.environmentEntries {
            environment[name(index, GuestLimits.environmentNameBytes)] = text(
                control, GuestLimits.environmentValueBytes)
        }
        let host: [HostControlMessage] = [
            .configureBuild(
                ConfigureBuild(
                    buildId: text("b", GuestLimits.identifierBytes),
                    caCertificate: text(control, GuestLimits.caCertificateBytes),
                    environment: environment)),
            .provisionStep(
                ProvisionStep(
                    index: GuestLimits.stepIndex.upperBound,
                    name: text(quote, GuestLimits.stepNameBytes),
                    script: text(control, GuestLimits.scriptBytes),
                    timeoutMs: GuestLimits.timeoutMs.upperBound)),
            .collectManifest,
            .cleanImage(CleanImage(projectPath: "/" + text(control, GuestLimits.pathBytes - 1))),
            .poweroff,
        ]
        let room = Frame.maxPayloadLength - GuestLimits.messageRoom
        for message in guest {
            let payload = try message.payload()
            #expect(payload.count <= room, "\(message.typeName) is \(payload.count) bytes")
            // The hello carries the highest protocol number, which only such a host accepts.
            let decoded = try GuestControlMessage.decode(
                frame: message.frame(), protocolCurrent: GuestLimits.protocolNumber.upperBound)
            #expect(decoded == message)
        }
        for message in host {
            let payload = try message.payload()
            #expect(payload.count <= room, "\(message.typeName) is \(payload.count) bytes")
            #expect(try HostControlMessage.decode(frame: message.frame()) == message)
        }
        let event = GuestEventMessage(
            sequence: top,
            body: .stepOutput(
                StepOutput(
                    index: GuestLimits.stepIndex.upperBound, stream: .stderr,
                    data: [UInt8](repeating: 0xFF, count: GuestLimits.stepOutputBytes))))
        #expect(try event.payload().count <= room)
        #expect(try EventAcknowledgement(sequence: top).payload().count <= room)
    }

    /// R22-1: one entry or one byte beyond each list and field limit the worst case counts on is
    /// refused before it is framed.
    @Test func theLimitsTheWorstCaseCountsOnAreEnforced() {
        func manifest(
            packages: Int = 1, name: Int = 1, architecture: Int = 1, runtimes: Int = 0,
            setuidFiles: Int = 0, path: Int = 2
        ) -> GuestControlMessage {
            .manifest(
                GuestManifest(
                    packages: (0..<packages).map { _ in
                        ManifestPackage(
                            name: String(repeating: "n", count: name), version: "1",
                            architecture: String(repeating: "a", count: architecture))
                    },
                    runtimeVersions: (0..<runtimes).map { _ in
                        ManifestEntry(name: "node", version: "22")
                    },
                    setuidFiles: (0..<setuidFiles).map { _ in
                        ManifestSetuidFile(
                            path: "/" + String(repeating: "p", count: path - 1), mode: "4755")
                    }))
        }
        let refused = [
            manifest(packages: GuestLimits.packages + 1),
            manifest(name: GuestLimits.manifestFieldBytes + 1),
            manifest(architecture: GuestLimits.architectureBytes + 1),
            manifest(runtimes: GuestLimits.runtimeVersions + 1),
            manifest(setuidFiles: GuestLimits.setuidFiles + 1),
            manifest(setuidFiles: 1, path: GuestLimits.setuidPathBytes + 1),
        ]
        for message in refused {
            #expect(throws: AviaryError.self) { try message.frame() }
        }
        let accepted = [
            manifest(packages: GuestLimits.packages),
            manifest(name: GuestLimits.manifestFieldBytes),
            manifest(architecture: GuestLimits.architectureBytes),
            manifest(setuidFiles: GuestLimits.setuidFiles, path: GuestLimits.setuidPathBytes),
        ]
        for message in accepted {
            #expect(throws: Never.self) { try message.frame() }
        }
        func build(name: Int = 1, value: Int = 0, ca: Int = 0) -> HostControlMessage {
            .configureBuild(
                ConfigureBuild(
                    buildId: "b", caCertificate: String(repeating: "c", count: ca),
                    environment: [
                        String(repeating: "N", count: name): String(repeating: "v", count: value)
                    ]))
        }
        #expect(throws: AviaryError.self) {
            try build(name: GuestLimits.environmentNameBytes + 1).frame()
        }
        #expect(throws: AviaryError.self) {
            try build(value: GuestLimits.environmentValueBytes + 1).frame()
        }
        #expect(throws: AviaryError.self) {
            try build(ca: GuestLimits.caCertificateBytes + 1).frame()
        }
        #expect(throws: Never.self) {
            try build(
                name: GuestLimits.environmentNameBytes, value: GuestLimits.environmentValueBytes,
                ca: GuestLimits.caCertificateBytes
            ).frame()
        }
    }

    // MARK: Protocol number and ports

    /// R22-5: the protocol number of a hello is read before its fields are checked.
    @Test func theHelloProtocolNumberIsReadBeforeItsFields() throws {
        func hello(_ number: String, extra: String = "") -> [UInt8] {
            Array(
                ("{\"bootTime\":1,\"guestInstanceId\":\"g\",\"guestVersion\":\"1\","
                    + "\"imageId\":\"\",\"nextAnswer\":1,\"os\":\"x\",\"protocolNumber\":\(number),"
                    + "\(extra)\"type\":\"hello\"}").utf8)
        }
        func number(_ payload: [UInt8]) -> Int? {
            GuestControlMessage.helloProtocolNumber(payload: payload)
        }
        #expect(number(hello("7", extra: "\"a\":1,")) == 7)
        #expect(number(hello("0")) == nil)
        #expect(number(hello("\"1\"")) == nil)
        #expect(number(Array("{\"type\":\"ready\"}".utf8)) == nil)
        #expect(number(Array("{".utf8)) == nil)

        // An older guest with a hello of another form gets the rebuild message.
        #expect(throws: AviaryError(.invalidState, message: GuestProtocol.olderGuestMessage)) {
            try GuestControlMessage.decode(
                payload: hello("3", extra: "\"old\":1,"), protocolCurrent: 5)
        }
        // The previous protocol is read with the current form.
        let previous = try GuestControlMessage.decode(payload: hello("4"), protocolCurrent: 5)
        guard case .hello(let accepted) = previous else {
            Issue.record("not a hello")
            return
        }
        #expect(accepted.protocolNumber == 4)
        // A number out of range is a schema refusal, not an older guest.
        do throws(AviaryError) {
            _ = try GuestControlMessage.decode(payload: hello("0"))
            Issue.record("protocol 0 was taken")
        } catch {
            #expect(error.message != GuestProtocol.olderGuestMessage)
        }
    }

    @Test func protocolNumbers() throws {
        #expect(GuestProtocol.current == 19)
        #expect(GuestProtocol.firstLargeSystemFilesProtocol == 16)
        #expect(GuestProtocol.firstSiftProtocol == 15)
        #expect(GuestProtocol.firstContainersOffProtocol == 14)
        #expect(GuestProtocol.firstBrowserProtocol == 13)
        #expect(GuestProtocol.firstDirectProtocol == 11)
        #expect(GuestProtocol.firstVolumesProtocol == 4)
        #expect(GuestProtocol.firstPortForwardProtocol == 5)
        #expect(GuestProtocol.firstSystemFilesProtocol == 6)
        #expect(GuestProtocol.firstContextFilesProtocol == 6)
        #expect(GuestProtocol.firstImageSessionProtocol == 7)
        // Protocol 8 added permissionMode and protocol 9 the access
        // requests, protocol 10 the container frames; guests of protocol 6 to 9 are
        // still accepted (`oldestAccepted`), 5 and 13 are not.
        #expect(GuestProtocol.oldestAccepted == 6)
        #expect(GuestProtocol.firstPermissionModeProtocol == 8)
        #expect(GuestProtocol.firstAccessRequestProtocol == 9)
        #expect(GuestProtocol.accepts(13))
        #expect(GuestProtocol.accepts(12))
        #expect(GuestProtocol.accepts(11))
        #expect(GuestProtocol.accepts(10))
        #expect(GuestProtocol.accepts(9))
        #expect(GuestProtocol.accepts(8))
        #expect(GuestProtocol.accepts(7))
        #expect(GuestProtocol.accepts(6))
        #expect(!GuestProtocol.accepts(5))
        #expect(GuestProtocol.accepts(14))
        #expect(GuestProtocol.accepts(15))
        #expect(GuestProtocol.accepts(16))
        #expect(GuestProtocol.accepts(17))
        #expect(GuestProtocol.accepts(18))
        #expect(GuestProtocol.accepts(19))
        #expect(!GuestProtocol.accepts(20))
        #expect(GuestProtocol.firstAgentFormProtocol == 19)
        #expect(GuestProtocol.firstKeptDiskProtocol == 18)
        try GuestProtocol.check(14)
        try GuestProtocol.check(13)
        try GuestProtocol.check(12)
        try GuestProtocol.check(11)
        try GuestProtocol.check(10)
        try GuestProtocol.check(9)
        try GuestProtocol.check(8)
        try GuestProtocol.check(7)
        try GuestProtocol.check(6)
        #expect(throws: AviaryError(.invalidState, message: GuestProtocol.olderGuestMessage)) {
            try GuestProtocol.check(5)
        }
        #expect(throws: AviaryError(.invalidState, message: GuestProtocol.newerGuestMessage)) {
            try GuestProtocol.check(20)
        }
        // The systemFiles limits a guest takes (lean context): none before
        // protocol 6, 4 entries and 8 KiB up to protocol 15, 16 entries and 32 KiB from 16; home files 224 KiB.
        #expect(GuestLimits.systemFiles == 16)
        #expect(GuestLimits.systemFilesBytes == 32_768)
        #expect(GuestLimits.homeFilesBytes == 229_376)
        for (number, entries, bytes) in [
            (5, 0, 0), (6, 4, 8_192), (12, 4, 8_192), (13, 4, 8_192), (15, 4, 8_192),
            (16, 16, 32_768), (17, 16, 32_768),
        ] {
            #expect(GuestLimits.systemFiles(forProtocol: number) == entries, "\(number)")
            #expect(GuestLimits.systemFilesBytes(forProtocol: number) == bytes, "\(number)")
        }
        // With a later current number, the previous one is still accepted and older ones are not.
        try GuestProtocol.check(6, current: 7)
        try GuestProtocol.check(7, current: 7)
        #expect(throws: AviaryError(.invalidState, message: GuestProtocol.olderGuestMessage)) {
            try GuestProtocol.check(4, current: 6)
        }
        #expect(throws: AviaryError(.invalidState, message: GuestProtocol.newerGuestMessage)) {
            try GuestProtocol.check(7, current: 6)
        }
    }

    @Test func ports() {
        #expect(GuestPort.control.rawValue == 1020)
        #expect(GuestPort.terminal.rawValue == 1021)
        #expect(GuestPort.events.rawValue == 1022)
        #expect(GuestPort.bulk.rawValue == 1023)
        #expect(GuestPort.shell.rawValue == 1019)
        // Every guest port, the shell port included, is below 1024.
        #expect(GuestPort.allCases.allSatisfy { $0.rawValue < GuestPort.firstUnprivilegedPort })
    }

    @Test func errorMessagesDoNotEchoLongPeerText() {
        let long = String(repeating: "A", count: 10_000)
        do {
            _ = try GuestControlMessage.decode(payload: Array(#"{"type":"\#(long)"}"#.utf8))
            Issue.record("an unknown type was accepted")
        } catch {
            #expect(error.message.count < 300)
        }
    }

    // MARK: Fixtures

    @Test func fixturesAreFound() {
        // The Go side pins the same count (fixtures_test.go).
        #expect(GuestFixtures.cases.count == 561)
        #expect(GuestFixtures.cases.contains { $0.expect == .refuseFrame })
        #expect(GuestFixtures.cases.contains { $0.expect == .refuseMessage })
    }

    @Test func everyFixtureFileIsUsedAndEveryCaseHasItsFiles() throws {
        let files = try FileManager.default.contentsOfDirectory(atPath: GuestFixtures.folder.path)
        let used = Set(GuestFixtures.cases.map(\.file))
        let stems = Set(
            files.filter { $0.hasSuffix(".hex") || $0.hasSuffix(".json") }
                .filter { $0 != "cases.json" && $0 != "limits.json" }
                .map { ($0 as NSString).deletingPathExtension })
        #expect(stems == used)
        for testCase in GuestFixtures.cases {
            #expect(files.contains(testCase.file + ".hex"), "\(testCase.name)")
            // Terminal frames are binary: they have a hex file and no JSON file.
            let needsJSON = testCase.expect != .refuseFrame && testCase.channel != "terminal"
            #expect(files.contains(testCase.file + ".json") == needsJSON, "\(testCase.name)")
        }
        #expect(Set(GuestFixtures.cases.map(\.name)).count == GuestFixtures.cases.count)
    }

    @Test func everyValueCaseHasAnExpectedValue() {
        let valueCases = Set(GuestFixtures.cases.filter { $0.expect == .value }.map(\.name))
        #expect(valueCases == Set(GuestFixtures.expected.keys))
    }

    @Test(arguments: GuestFixtures.cases)
    func fixture(_ testCase: GuestFixtures.Case) throws {
        let bytes = try GuestFixtures.hex(testCase.file)
        if testCase.channel == "terminal" {
            try GuestFixtures.checkTerminal(testCase, bytes)
            return
        }
        switch testCase.expect {
        case .refuseFrame:
            #expect(throws: AviaryError.self) {
                try FrameDecoder.decodeAll(bytes, allowedTypes: MessageFrameType.allowed)
            }
        case .refuseMessage:
            let frames = try FrameDecoder.decodeAll(bytes)
            #expect(frames.count == 1)
            let frame = try #require(frames.first)
            #expect(frame.payload == (try GuestFixtures.json(testCase.file)))
            #expect(throws: AviaryError.self) { try GuestFixtures.decode(frame, testCase) }
        case .value:
            let frames = try FrameDecoder.decodeAll(bytes)
            #expect(frames.count == 1)
            let frame = try #require(frames.first)
            let json = try GuestFixtures.json(testCase.file)
            #expect(frame.payload == json)
            let value = try GuestFixtures.decode(frame, testCase)
            #expect(value == GuestFixtures.expected[testCase.name])
            let expected = try #require(GuestFixtures.expected[testCase.name])
            #expect(try expected.payload() == json, "encodes to the fixture's bytes")
            #expect(try expected.frame().encoded() == bytes, "frames to the fixture's bytes")
        }
    }

    @Test func limitsMatchTheSharedFixture() throws {
        let data = try Data(contentsOf: GuestFixtures.folder.appending(path: "limits.json"))
        let limits = try JSONDecoder().decode([String: Int].self, from: data)
        let swift: [String: Int] = [
            "frameMaxPayload": Frame.maxPayloadLength,
            "frameHeader": Frame.headerLength,
            "messageRoom": GuestLimits.messageRoom,
            "messageFrameType": Int(MessageFrameType.json),
            "maxSafeInteger": GuestLimits.maxSafeInteger,
            "jsonDepth": GuestLimits.jsonDepth,
            "jsonValues": GuestLimits.jsonValues,
            "protocolNumberMin": GuestLimits.protocolNumber.lowerBound,
            "protocolNumberMax": GuestLimits.protocolNumber.upperBound,
            "protocolCurrent": GuestProtocol.current,
            "sshAgentMessageBytes": GuestLimits.sshAgentMessageBytes,
            "identifierBytes": GuestLimits.identifierBytes,
            "versionBytes": GuestLimits.versionBytes,
            "osBytes": GuestLimits.osBytes,
            "stateBytes": GuestLimits.stateBytes,
            "stepIndexMax": GuestLimits.stepIndex.upperBound,
            "stepNameBytes": GuestLimits.stepNameBytes,
            "scriptBytes": GuestLimits.scriptBytes,
            "timeoutMsMin": GuestLimits.timeoutMs.lowerBound,
            "timeoutMsMax": GuestLimits.timeoutMs.upperBound,
            "exitCodeMin": GuestLimits.exitCode.lowerBound,
            "exitCodeMax": GuestLimits.exitCode.upperBound,
            "caCertificateBytes": GuestLimits.caCertificateBytes,
            "environmentEntries": GuestLimits.environmentEntries,
            "environmentNameBytes": GuestLimits.environmentNameBytes,
            "environmentValueBytes": GuestLimits.environmentValueBytes,
            "pathBytes": GuestLimits.pathBytes,
            "packages": GuestLimits.packages,
            "runtimeVersions": GuestLimits.runtimeVersions,
            "manifestFieldBytes": GuestLimits.manifestFieldBytes,
            "architectureBytes": GuestLimits.architectureBytes,
            "setuidFiles": GuestLimits.setuidFiles,
            "setuidPathBytes": GuestLimits.setuidPathBytes,
            "setuidModeDigits": GuestLimits.setuidModeDigits,
            "stepOutputBytes": GuestLimits.stepOutputBytes,
            "userNameBytes": GuestLimits.userNameBytes,
            "userIdMin": GuestLimits.userId.lowerBound,
            "userIdMax": GuestLimits.userId.upperBound,
            "argvEntries": GuestLimits.argvEntries,
            "argumentBytes": GuestLimits.argumentBytes,
            "vmLocalFolders": GuestLimits.vmLocalFolders,
            "protectedPaths": ConfigureRun.maxProtectedPaths,
            "protectedPathBytes": ConfigureRun.protectedPathBytes,
            "sessionFoundFiles": GuestLimits.sessionFoundFiles,
            "sessionFoundFileBytes": GuestLimits.sessionFoundFileBytes,
            "privilegeFaultBytes": GuestLimits.privilegeFaultBytes,
            "sessionIdleSecondsMin": GuestLimits.sessionIdleSeconds.lowerBound,
            "sessionIdleSecondsMax": GuestLimits.sessionIdleSeconds.upperBound,
            "relativePathBytes": GuestLimits.relativePathBytes,
            "homeFiles": GuestLimits.homeFiles,
            "homeFilesBytes": GuestLimits.homeFilesBytes,
            "homeFileModeDigits": GuestLimits.homeFileModeDigits,
            "termBytes": GuestLimits.termBytes,
            "terminalDimensionMin": GuestLimits.terminalDimension.lowerBound,
            "terminalDimensionMax": GuestLimits.terminalDimension.upperBound,
            "agentExitCodeMax": GuestLimits.agentExitCode.upperBound,
            "agentSignalMax": GuestLimits.agentSignal.upperBound,
            "terminalPayloadBytes": GuestLimits.terminalPayloadBytes,
            "frozenMax": GuestLimits.frozen.upperBound,
            "portControl": Int(GuestPort.control.rawValue),
            "portTerminal": Int(GuestPort.terminal.rawValue),
            "portEvents": Int(GuestPort.events.rawValue),
            "portBulk": Int(GuestPort.bulk.rawValue),
            "portShell": Int(GuestPort.shell.rawValue),
            "portForward": Int(GuestPort.forward.rawValue),
            "forwardPorts": ConfigureRun.maxForwardPorts,
            "forwardOpenPayload": PortForwardFrame.openPayload,
            "systemFiles": GuestLimits.systemFiles,
            "systemFilesBytes": GuestLimits.systemFilesBytes,
            "agentFormBytes": GuestLimits.agentFormBytes,
            "systemFilePathBytes": GuestLimits.systemFilePathBytes,
            "contextFiles": GuestLimits.contextFiles,
            "contextIdBytes": GuestLimits.contextIdBytes,
            "contextListFiles": GuestLimits.contextListFiles,
            "contextIndexMax": GuestLimits.contextIndex.upperBound,
            "contextDataBytes": GuestLimits.contextDataBytes,
        ]
        #expect(limits == swift)
        #expect(GuestLimits.stepIndex.lowerBound == 0)
        #expect(GuestLimits.frozen.lowerBound == 0)
    }
}

/// The fixtures of `tests/fixtures/vsock/`: `cases.json` lists every case; `<file>.hex` is the
/// framed bytes as lowercase hex on one line; `<file>.json` is the payload, byte for byte.
enum GuestFixtures {
    static let folder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // the file
        .deletingLastPathComponent()  // AviaryKitTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // AviaryKit
        .deletingLastPathComponent()  // shared
        .appending(path: "tests/fixtures/vsock")

    enum Expectation: String, Decodable, Sendable {
        case value, refuseFrame, refuseMessage
    }

    struct Case: Decodable, Sendable, CustomTestStringConvertible {
        let name: String
        let file: String
        let channel: String
        let direction: String
        let expect: Expectation
        let reason: String

        var testDescription: String { name }
    }

    private struct Index: Decodable {
        let cases: [Case]
    }

    static let cases: [Case] = {
        guard let data = try? Data(contentsOf: folder.appending(path: "cases.json")),
            let index = try? JSONDecoder().decode(Index.self, from: data)
        else { return [] }
        return index.cases
    }()

    static func hex(_ file: String) throws -> [UInt8] {
        let text = try String(contentsOf: folder.appending(path: file + ".hex"), encoding: .utf8)
        guard text.hasSuffix("\n") else { throw FixtureError.format(file) }
        let digits = Array(text.dropLast().utf8)
        guard digits.count % 2 == 0 else { throw FixtureError.format(file) }
        var bytes: [UInt8] = []
        var i = 0
        while i < digits.count {
            guard let high = nibble(digits[i]), let low = nibble(digits[i + 1]) else {
                throw FixtureError.format(file)
            }
            bytes.append(high << 4 | low)
            i += 2
        }
        return bytes
    }

    private static func nibble(_ digit: UInt8) -> UInt8? {
        switch digit {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): digit - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): digit - UInt8(ascii: "a") + 10
        default: nil
        }
    }

    static func json(_ file: String) throws -> [UInt8] {
        [UInt8](try Data(contentsOf: folder.appending(path: file + ".json")))
    }

    enum FixtureError: Error {
        case format(String)
        case channel(String)
    }

    /// One decoded message of any channel and direction.
    enum Message: Equatable {
        case guest(GuestControlMessage)
        case host(HostControlMessage)
        case event(GuestEventMessage)
        case ack(EventAcknowledgement)
        case terminal(TerminalFrame, TerminalDirection)

        func payload() throws -> [UInt8] {
            switch self {
            case .terminal(let m, let d): try m.frame(direction: d).payload
            case .guest(let m): try m.payload()
            case .host(let m): try m.payload()
            case .event(let m): try m.payload()
            case .ack(let m): try m.payload()
            }
        }

        func frame() throws -> Frame {
            switch self {
            case .terminal(let m, let d): try m.frame(direction: d)
            case .guest(let m): try m.frame()
            case .host(let m): try m.frame()
            case .event(let m): try m.frame()
            case .ack(let m): try m.frame()
            }
        }
    }

    static func decode(_ frame: Frame, _ testCase: Case) throws -> Message {
        switch (testCase.channel, testCase.direction) {
        // The shared wire fixtures keep a hello of protocol 1, which the Go guest's tests read
        // too; which numbers the host accepts is tested in `protocolNumbers`.
        case ("control", "guestToHost"):
            .guest(try GuestControlMessage.decode(frame: frame, protocolCurrent: 2))
        case ("control", "hostToGuest"): .host(try HostControlMessage.decode(frame: frame))
        case ("events", "guestToHost"): .event(try GuestEventMessage.decode(frame: frame))
        case ("events", "hostToGuest"): .ack(try EventAcknowledgement.decode(frame: frame))
        default: throw FixtureError.channel(testCase.name)
        }
    }

    static let ulid = "01JD6Z8K2Q3W4E5R6T7Y8V9X0P"
    static let time: EpochMicroseconds = 1_763_625_684_000_000

    static let hello = GuestHello(
        protocolNumber: 1, guestVersion: "0.1.0+0123456789ab", os: "Ubuntu 24.04.3 LTS",
        bootTime: 1_763_625_600_000_000, imageId: "img_" + ulid,
        guestInstanceId: "9f86d081884c7d659a2feaa0c55ad015", nextAnswer: 1)
    static let manifestPackages = [
        ManifestPackage(name: "bash", version: "5.2.21-2ubuntu4", architecture: "arm64"),
        ManifestPackage(name: "nodejs", version: "22.11.0", architecture: "arm64"),
        ManifestPackage(name: "tzdata", version: "2024a-3ubuntu1.1", architecture: "all"),
    ]

    static let expected: [String: Message] = {
        var noImage = hello
        noImage.imageId = ""
        return [
            "hello": .guest(.hello(hello)),
            "hello-no-image": .guest(.hello(noImage)),
            "ready": .guest(.ready),
            "status": .guest(.status(GuestStatus(state: "idle"))),
            "heartbeat": .guest(.heartbeat(GuestHeartbeat(sequence: 42, time: time))),
            "heartbeat-max": .guest(
                .heartbeat(GuestHeartbeat(sequence: GuestLimits.maxSafeInteger, time: time))),
            "step-result": .guest(
                .stepResult(
                    StepResult(index: 0, exitCode: 0, durationMs: 15234, lastEventSequence: 17))),
            "step-result-failed": .guest(
                .stepResult(
                    StepResult(index: 2, exitCode: 1, durationMs: 812, lastEventSequence: 40))),
            "step-result-killed": .guest(
                .stepResult(
                    StepResult(
                        index: 3, exitCode: -1, durationMs: 1_800_000,
                        lastEventSequence: GuestLimits.maxSafeInteger))),
            "step-result-no-output": .guest(
                .stepResult(
                    StepResult(index: 4, exitCode: 0, durationMs: 15234, lastEventSequence: 0))),
            "manifest": .guest(
                .manifest(
                    GuestManifest(
                        packages: manifestPackages,
                        runtimeVersions: [ManifestEntry(name: "node", version: "22.11.0")],
                        setuidFiles: [
                            ManifestSetuidFile(path: "/usr/bin/chage", mode: "2755"),
                            ManifestSetuidFile(path: "/usr/bin/passwd", mode: "4755"),
                            ManifestSetuidFile(path: "/usr/bin/su", mode: "4755"),
                        ]))),
            "manifest-setuid-and-setgid": .guest(
                .manifest(
                    GuestManifest(
                        packages: manifestPackages,
                        runtimeVersions: [ManifestEntry(name: "node", version: "22.11.0")],
                        setuidFiles: [ManifestSetuidFile(path: "/usr/lib/demo", mode: "6750")]))),
            "manifest-empty": .guest(
                .manifest(GuestManifest(packages: [], runtimeVersions: [], setuidFiles: []))),
            "configure-build": .host(
                .configureBuild(
                    ConfigureBuild(
                        buildId: "build_" + ulid, caCertificate: "",
                        environment: ["DEBIAN_FRONTEND": "noninteractive", "LANG": "C.UTF-8"]))),
            "configure-build-ca": .host(
                .configureBuild(
                    ConfigureBuild(
                        buildId: "build_" + ulid,
                        caCertificate:
                            "-----BEGIN CERTIFICATE-----\nMIIBszCCAVmgAwIBAgIUQ0E=\n"
                            + "-----END CERTIFICATE-----\n",
                        environment: [:]))),
            "provision-step": .host(
                .provisionStep(
                    ProvisionStep(
                        index: 0, name: "image.packages.apt",
                        script: "apt-get install -y --no-install-recommends jq ripgrep\n",
                        timeoutMs: 1_800_000))),
            "provision-step-escapes": .host(
                .provisionStep(
                    ProvisionStep(
                        index: 1, name: "image.steps[0] caf\u{E9}",
                        script:
                            "printf '%s\\n' \"caf\u{E9} \u{1F426}\" /tmp\t\u{01}\u{7F}\r\nexit 0\n",
                        timeoutMs: 60000))),
            "collect-manifest": .host(.collectManifest),
            "clean-image": .host(.cleanImage(CleanImage(projectPath: "/Users/dev/Code/demo"))),
            "clean-image-base": .host(.cleanImage(CleanImage(projectPath: ""))),
            "poweroff": .host(.poweroff),
            "step-output": .event(
                GuestEventMessage(
                    sequence: 1,
                    body: .stepOutput(
                        StepOutput(
                            index: 0, stream: .stdout,
                            data: Array("Reading package lists...\n".utf8))))),
            "step-output-stderr": .event(
                GuestEventMessage(
                    sequence: 2,
                    body: .stepOutput(
                        StepOutput(
                            index: 0, stream: .stderr,
                            data: [0x00, 0xFF, 0x1B, 0x5B, 0x33, 0x31, 0x6D, 0x0A])))),
            "ack": .ack(EventAcknowledgement(sequence: 64)),
            "ack-zero": .ack(EventAcknowledgement(sequence: 0)),
        ].merging(runExpected) { $1 }.merging(contextExpected) { $1 }
            .merging(directExpected) { $1 }
            .merging([
                "sift-report": .guest(
                    .siftReport(
                        GuestSiftReport(
                            rule: "go-test", calls: 3, bytesIn: 3000, bytesOut: 120,
                            linesLeftOut: 85))),
                "ssh-agent-request": .guest(
                    .sshAgentRequest(GuestSSHAgentRequest(id: 7, message: [11]))),
                "ssh-agent-reply": .host(
                    .sshAgentReply(GuestSSHAgentReply(id: 7, message: [12, 0, 0, 0, 0]))),
                "ssh-agent-reply-failure": .host(.sshAgentReply(GuestSSHAgentReply(id: 7))),
                "configure-run-ssh-agent": GuestFixtures.run { $0.sshAgent = true },
                "configure-run-agent-form": GuestFixtures.run {
                    let parts: [String] = [
                        #"{"hooks":{"beforeTool":"PreToolUse","commandRules":{"env":"CODEX_HOME""#,
                        #","envPaths":["rules"],"home":[".codex/rules"],"project":[".codex/rules"#,
                        #""],"system":["/etc/codex/rules","/etc/codex/requirements.toml"]},"neve"#,
                        #"rAsks":"bypassPermissions","payload":{"cwd":"cwd","event":"hook_event_"#,
                        #"name","input":"tool_input","mode":"permission_mode","tool":"tool_name""#,
                        #"},"tools":{"shell":"Bash"}}}"#,
                    ]
                    let form = Data(parts.joined().utf8)
                    $0.agentForm = Array(form) + [0x0A]
                },
                "configure-run-agent-form-4096-bytes": GuestFixtures.run {
                    $0.agentForm = Array(repeating: 0x20, count: GuestLimits.agentFormBytes)
                },
            ]) { $1 }
    }()
}

/// The image session messages of protocol 7. The golden JSON is
/// the same text the Go tests of `guest/linux/internal/proto/control_test.go` expect.
@Suite struct GuestSessionMessageTests {
    private static let ca = "-----BEGIN CERTIFICATE-----\nx\n-----END CERTIFICATE-----\n"

    private func text(_ message: some GuestWireMessage) throws -> String {
        String(decoding: try message.payload(), as: UTF8.self)
    }

    private func host(_ json: String) throws -> HostControlMessage {
        try HostControlMessage.decode(payload: Array(json.utf8))
    }

    private func guest(_ json: String) throws -> GuestControlMessage {
        try GuestControlMessage.decode(payload: Array(json.utf8))
    }

    private func cleaned(_ files: [String], _ fault: String = "") -> String {
        let list = files.map { "\"\($0)\"" }.joined(separator: ",")
        return
            "{\"foundFiles\":[\(list)],\"privilegeFault\":\"\(fault)\",\"type\":\"sessionCleaned\"}"
    }

    @Test func configureSessionMatchesTheGoFieldNames() throws {
        let message = HostControlMessage.configureSession(
            ConfigureSession(
                mountPath: "/Users/someone/project", caCertificate: Self.ca, idleSeconds: 7200))
        let golden =
            "{\"caCertificate\":\"-----BEGIN CERTIFICATE-----\\nx\\n-----END CERTIFICATE-----\\n\","
            + "\"idleSeconds\":7200,\"mountPath\":\"/Users/someone/project\","
            + "\"type\":\"configureSession\"}"
        #expect(try text(message) == golden)
        #expect(try host(golden) == message)
    }

    @Test func sessionCleanedMatchesTheGoFieldNames() throws {
        let golden = cleaned(["/home/agent/.npmrc", "/root/.ssh/id_ed25519"])
        let message = GuestControlMessage.sessionCleaned(
            SessionCleaned(
                foundFiles: ["/home/agent/.npmrc", "/root/.ssh/id_ed25519"], privilegeFault: nil))
        #expect(try text(message) == golden)
        #expect(try guest(golden) == message)
        let fault = GuestControlMessage.sessionCleaned(
            SessionCleaned(foundFiles: [], privilegeFault: "agent is in group sudo"))
        #expect(try guest(text(fault)) == fault)
    }

    @Test func oversizedFoundFilesAreRefusedOnDecode() throws {
        let full = (0..<GuestLimits.sessionFoundFiles).map { "/home/u\($0)/.netrc" }
        #expect(try guest(cleaned(full)) != .ready)
        #expect(throws: AviaryError.self) { try guest(cleaned(full + ["/root/.netrc"])) }
        let long = "/" + String(repeating: "a", count: GuestLimits.sessionFoundFileBytes)
        #expect(throws: AviaryError.self) { try guest(cleaned([long])) }
        let edge = "/" + String(repeating: "a", count: GuestLimits.sessionFoundFileBytes - 1)
        #expect(try guest(cleaned([edge])) != .ready)
        let longFault = String(repeating: "f", count: GuestLimits.privilegeFaultBytes + 1)
        #expect(throws: AviaryError.self) { try guest(cleaned([], longFault)) }
    }

    @Test func badSessionCleanedIsRefused() throws {
        for json in [
            cleaned(["home/agent/.npmrc"]),
            cleaned(["/home/../root/.netrc"]),
            cleaned([], "two\\nlines"),
            "{\"type\":\"sessionCleaned\",\"foundFiles\":[]}",
            "{\"type\":\"sessionCleaned\",\"privilegeFault\":\"\"}",
            "{\"type\":\"sessionCleaned\",\"foundFiles\":[],\"privilegeFault\":\"\",\"x\":1}",
            "{\"type\":\"sessionCleaned\",\"foundFiles\":\"/a\",\"privilegeFault\":\"\"}",
        ] {
            #expect(throws: AviaryError.self, "\(json)") { try guest(json) }
        }
        // nil is "" on the wire; an empty text would give two forms of one answer.
        let empty = GuestControlMessage.sessionCleaned(
            SessionCleaned(foundFiles: [], privilegeFault: ""))
        #expect(throws: AviaryError.self) { try empty.payload() }
    }

    @Test func badConfigureSessionIsRefused() throws {
        let start = "{\"type\":\"configureSession\",\"mountPath\":"
        for json in [
            start + "\"/p\",\"caCertificate\":\"\"}",
            start + "\"/p\",\"caCertificate\":\"\",\"idleSeconds\":7200,\"argv\":[]}",
            start + "\"/p\",\"caCertificate\":\"\",\"idleSeconds\":\"7200\"}",
            start + "\"/p\",\"caCertificate\":\"\",\"idleSeconds\":59}",
            start + "\"/p\",\"caCertificate\":\"\",\"idleSeconds\":86401}",
            start + "\"p\",\"caCertificate\":\"\",\"idleSeconds\":7200}",
            start + "\"/\",\"caCertificate\":\"\",\"idleSeconds\":7200}",
            start + "\"/a/../b\",\"caCertificate\":\"\",\"idleSeconds\":7200}",
            start + "\"/root/project\",\"caCertificate\":\"\",\"idleSeconds\":7200}",
            start + "\"/etc\",\"caCertificate\":\"\",\"idleSeconds\":7200}",
            start + "\"/mnt\",\"caCertificate\":\"\",\"idleSeconds\":7200}",
            start + "\"/p\",\"caCertificate\":\"a\\u0000b\",\"idleSeconds\":7200}",
        ] {
            #expect(throws: AviaryError.self, "\(json)") { try host(json) }
        }
        for idle in [60, 86_400] {
            let ok = HostControlMessage.configureSession(
                ConfigureSession(mountPath: "/p", caCertificate: "", idleSeconds: idle))
            #expect(try host(text(ok)) == ok)
        }
        let root = HostControlMessage.configureSession(
            ConfigureSession(mountPath: "/root", caCertificate: "", idleSeconds: 7200))
        #expect(throws: AviaryError.self) { try root.payload() }
    }
}

/// The access request frames of guest protocol 9. The field
/// names and limits match `guest/linux/internal/proto/control.go` and `limits.go`.
@Suite struct GuestAccessMessageTests {
    private func request(
        id: String = "req-1", kind: String = "host", target: String = "api.example.com",
        port: Int = 443, reason: String = "fetch the docs"
    ) -> String {
        "{\"id\":\"\(id)\",\"kind\":\"\(kind)\",\"port\":\(port),\"reason\":\"\(reason)\","
            + "\"target\":\"\(target)\",\"type\":\"accessRequest\"}"
    }

    private func guest(_ json: String) throws -> GuestControlMessage {
        try GuestControlMessage.decode(payload: Array(json.utf8))
    }

    private func host(_ json: String) throws -> HostControlMessage {
        try HostControlMessage.decode(payload: Array(json.utf8))
    }

    @Test func accessRequestRoundTripsWithTheGoFieldNames() throws {
        let message = GuestControlMessage.accessRequest(
            GuestAccessRequest(
                id: "req-1", kind: .host, target: "api.example.com", port: 443,
                reason: "fetch the docs"))
        let golden = request()
        #expect(String(decoding: try message.payload(), as: UTF8.self) == golden)
        #expect(try guest(golden) == message)
        let frame = try message.frame()
        #expect(try GuestControlMessage.decode(frame: frame) == message)
        // No port and no reason is 0 and "".
        let bare = GuestControlMessage.accessRequest(
            GuestAccessRequest(id: "a", kind: .folder, target: "/data", port: 0, reason: ""))
        #expect(try guest(String(decoding: try bare.payload(), as: UTF8.self)) == bare)
    }

    @Test func accessAnswerRoundTripsWithTheGoFieldNames() throws {
        for allowed in [true, false] {
            let message = HostControlMessage.accessAnswer(
                GuestAccessAnswer(id: "req-1", allowed: allowed))
            let golden = "{\"allowed\":\(allowed),\"id\":\"req-1\",\"type\":\"accessAnswer\"}"
            #expect(String(decoding: try message.payload(), as: UTF8.self) == golden)
            #expect(try host(golden) == message)
        }
    }

    /// A root request decodes, and an allowed answer may carry its grant as an
    /// optional field; an answer without it keeps the protocol 9 form.
    @Test func aRootRequestAndTheGrantRoundTrip() throws {
        let root = GuestControlMessage.accessRequest(
            GuestAccessRequest(
                id: "r-1", kind: .root, target: "root", port: 0, reason: "apt-get install -y jq"))
        #expect(try guest(String(decoding: try root.payload(), as: UTF8.self)) == root)
        for grant in GuestAccessGrant.allCases {
            let message = HostControlMessage.accessAnswer(
                GuestAccessAnswer(id: "r-1", allowed: true, grant: grant))
            let golden =
                "{\"allowed\":true,\"grant\":\"\(grant.rawValue)\",\"id\":\"r-1\","
                + "\"type\":\"accessAnswer\"}"
            #expect(String(decoding: try message.payload(), as: UTF8.self) == golden)
            #expect(try host(golden) == message)
        }
    }

    /// Security negative test: a grant is never sent on a deny, and an unknown grant is refused.
    @Test func aBadGrantIsRefused() throws {
        let denied = HostControlMessage.accessAnswer(
            GuestAccessAnswer(id: "r-1", allowed: false, grant: .session))
        #expect(throws: AviaryError.self) { try denied.payload() }
        for json in [
            "{\"type\":\"accessAnswer\",\"id\":\"a\",\"allowed\":true,\"grant\":\"forever\"}",
            "{\"type\":\"accessAnswer\",\"id\":\"a\",\"allowed\":true,\"grant\":1}",
            "{\"type\":\"accessAnswer\",\"id\":\"a\",\"allowed\":false,\"grant\":\"once\"}",
        ] {
            #expect(throws: AviaryError.self, "\(json)") { try host(json) }
        }
    }

    /// `fullRoot` is an optional member of a root request, sent only
    /// when true, and the same bytes as the guest's encoder.
    @Test func theFullRootFlagRoundTrips() throws {
        let golden =
            "{\"fullRoot\":true,\"id\":\"r-1\",\"kind\":\"root\",\"port\":0,"
            + "\"reason\":\"/usr/bin/bash build.sh\",\"target\":\"root\",\"type\":\"accessRequest\"}"
        let message = GuestControlMessage.accessRequest(
            GuestAccessRequest(
                id: "r-1", kind: .root, target: "root", port: 0, reason: "/usr/bin/bash build.sh",
                fullRoot: true))
        #expect(String(decoding: try message.payload(), as: UTF8.self) == golden)
        #expect(try guest(golden) == message)
        let plain = GuestControlMessage.accessRequest(
            GuestAccessRequest(id: "r-1", kind: .root, target: "root", port: 0, reason: "x"))
        #expect(!String(decoding: try plain.payload(), as: UTF8.self).contains("fullRoot"))
    }

    /// Security negative test: `fullRoot` on another kind, or not a boolean, is refused.
    @Test func aBadFullRootFlagIsRefused() throws {
        for json in [
            "{\"type\":\"accessRequest\",\"id\":\"a\",\"kind\":\"host\",\"target\":\"example.com\","
                + "\"port\":0,\"reason\":\"\",\"fullRoot\":true}",
            "{\"type\":\"accessRequest\",\"id\":\"a\",\"kind\":\"root\",\"target\":\"root\","
                + "\"port\":0,\"reason\":\"\",\"fullRoot\":\"yes\"}",
        ] {
            #expect(throws: AviaryError.self, "\(json)") { try guest(json) }
        }
    }

    /// Security negative test: the guest is run by the agent. A frame over a limit or with a
    /// field the schema does not take is refused on decode.
    @Test func aBadOrOversizedAccessRequestIsRefused() throws {
        let longTarget = String(repeating: "a", count: GuestLimits.accessTargetBytes + 1)
        let longReason = String(repeating: "r", count: GuestLimits.accessReasonBytes + 1)
        let longId = String(repeating: "i", count: GuestLimits.identifierBytes + 1)
        for json in [
            request(target: longTarget),
            request(reason: longReason),
            request(id: longId),
            request(id: ""),
            request(id: "a b"),
            request(id: "../x"),
            request(kind: "url"),
            request(target: ""),
            request(target: "a\\nb"),
            request(target: "a\\u0000b"),
            request(reason: "two\\nlines"),
            request(port: -1),
            request(port: 65_536),
            "{\"type\":\"accessRequest\",\"id\":\"a\",\"kind\":\"host\",\"target\":\"x\"}",
            String(request().dropLast()) + ",\"extra\":1}",
        ] {
            #expect(throws: AviaryError.self, "\(json)") { try guest(json) }
        }
        // The edges are taken.
        let edgeTarget = String(repeating: "a", count: GuestLimits.accessTargetBytes)
        let edgeReason = String(repeating: "r", count: GuestLimits.accessReasonBytes)
        #expect(try guest(request(target: edgeTarget, port: 65_535, reason: edgeReason)) != .ready)
        // An answer with a bad id is not sent either.
        let bad = HostControlMessage.accessAnswer(GuestAccessAnswer(id: "a/b", allowed: true))
        #expect(throws: AviaryError.self) { try bad.payload() }
        #expect(throws: AviaryError.self) {
            try host("{\"type\":\"accessAnswer\",\"id\":\"a\",\"allowed\":1}")
        }
    }
}

/// The container frames of guest protocol 10.
@Suite struct GuestContainerMessageTests {
    static let id = "0123456789abcdef"
    /// The same text as `goldenContainers` in `guest/linux/internal/proto/containers_test.go`.
    static let golden =
        "{\"containers\":[{\"exitCode\":0,\"id\":\"0123456789abcdef\",\"image\":\"nginx\","
        + "\"name\":\"web\",\"ports\":\"8080->80/tcp\",\"project\":\"app\","
        + "\"startedAt\":1700000000,\"state\":\"running\"}],\"type\":\"containers\"}"

    private func guest(_ json: String) throws -> GuestControlMessage {
        try GuestControlMessage.decode(payload: Array(json.utf8))
    }

    private func host(_ json: String) throws -> HostControlMessage {
        try HostControlMessage.decode(payload: Array(json.utf8))
    }

    private func row(_ id: String = id) -> GuestContainerRow {
        GuestContainerRow(
            id: id, name: "web", image: "nginx", ports: "8080->80/tcp", project: "app",
            state: .running, exitCode: 0, startedAt: 1_700_000_000)
    }

    @Test func protocolTen() {
        #expect(GuestProtocol.current >= 10)
        #expect(GuestProtocol.firstContainersProtocol == 10)
    }

    @Test func containerFramesRoundTripWithTheGoFieldNames() throws {
        let list = GuestControlMessage.containers([row()])
        #expect(String(decoding: try list.payload(), as: UTF8.self) == Self.golden)
        #expect(try guest(Self.golden) == list)
        let log = GuestControlMessage.containerLog(
            GuestContainerLog(id: Self.id, sequence: 2, data: [0, 0xFF, 0x1B, 0x0A]))
        #expect(try guest(String(decoding: try log.payload(), as: UTF8.self)) == log)
        let action = HostControlMessage.containerAction(
            GuestContainerAction(id: Self.id, action: .stop))
        #expect(
            String(decoding: try action.payload(), as: UTF8.self)
                == "{\"action\":\"stop\",\"id\":\"\(Self.id)\",\"type\":\"containerAction\"}")
        for message: HostControlMessage in [
            action, .containerWatch(true),
            .containerLogWatch(GuestContainerLogWatch(id: Self.id, on: false)),
        ] {
            #expect(try host(String(decoding: try message.payload(), as: UTF8.self)) == message)
        }
    }

    /// Security negative tests of K4: an over-long list, a bad state word, an id with `/`, a
    /// log chunk over the limit, a dirty text. The guest's frames are the agent's data.
    @Test func badContainerFramesAreRefused() throws {
        let one = String(Self.golden.dropFirst("{\"containers\":[".count).prefix { $0 != "]" })
        let many = Array(repeating: one, count: GuestLimits.containerRows + 1)
            .joined(separator: ",")
        let long = String(repeating: "a", count: GuestLimits.containerTextBytes + 1)
        let bigLog = Data(repeating: 1, count: GuestLimits.containerLogBytes + 1)
            .base64EncodedString()
        for json in [
            "{\"type\":\"containers\",\"containers\":[\(many)]}",
            Self.golden.replacingOccurrences(of: "\"running\"", with: "\"paused\""),
            Self.golden.replacingOccurrences(of: Self.id, with: "0123/56789abcdef"),
            Self.golden.replacingOccurrences(of: Self.id, with: "../../containers"),
            Self.golden.replacingOccurrences(of: Self.id, with: "0123456789ABCDEF"),
            Self.golden.replacingOccurrences(of: Self.id, with: "0123456789a"),
            Self.golden.replacingOccurrences(of: "\"web\"", with: "\"\(long)\""),
            Self.golden.replacingOccurrences(of: "\"web\"", with: "\"a\\u001bb\""),
            Self.golden.replacingOccurrences(of: "\"web\"", with: "\"a\\nb\""),
            Self.golden.replacingOccurrences(of: "\"exitCode\":0", with: "\"exitCode\":256"),
            Self.golden.replacingOccurrences(of: ":1700000000", with: ":-1"),
            Self.golden.replacingOccurrences(of: "\"state\"", with: "\"pid\":1,\"state\""),
            "{\"type\":\"containerLog\",\"id\":\"\(Self.id)\",\"sequence\":0,\"data\":\"\(bigLog)\"}",
            "{\"type\":\"containerLog\",\"id\":\"\(Self.id)\",\"sequence\":0,\"data\":\"\"}",
            "{\"type\":\"containerLog\",\"id\":\"a/b\",\"sequence\":0,\"data\":\"aGk=\"}",
            "{\"type\":\"containers\",\"containers\":[\(one),\(one)]}",
        ] {
            #expect(throws: AviaryError.self, "\(json.prefix(200))") { try guest(json) }
        }
        for json in [
            "{\"type\":\"containerAction\",\"id\":\"\(Self.id)/../x\",\"action\":\"stop\"}",
            "{\"type\":\"containerAction\",\"id\":\"\(Self.id)\",\"action\":\"kill\"}",
            "{\"type\":\"containerLogWatch\",\"id\":\"x\",\"on\":true}",
            "{\"type\":\"containerWatch\",\"on\":1}",
        ] {
            #expect(throws: AviaryError.self, "\(json)") { try host(json) }
        }
        // Nothing over a limit is sent either.
        let full = GuestControlMessage.containers(
            Array(repeating: row(), count: GuestLimits.containerRows + 1))
        #expect(throws: AviaryError.self) { try full.payload() }
        let log = GuestControlMessage.containerLog(
            GuestContainerLog(
                id: Self.id, sequence: 0,
                data: Array(repeating: 0, count: GuestLimits.containerLogBytes + 1)))
        #expect(throws: AviaryError.self) { try log.payload() }
        // The edges are taken.
        let edge = GuestControlMessage.containerLog(
            GuestContainerLog(
                id: String(repeating: "f", count: 64), sequence: 0,
                data: Array(repeating: 0, count: GuestLimits.containerLogBytes)))
        #expect(try guest(String(decoding: try edge.payload(), as: UTF8.self)) == edge)
    }
}
