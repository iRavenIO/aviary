import Foundation
import Testing

@testable import AviaryKit

/// Review tests of plan task 22 (independent review of the vsock protocol).
///
/// A test named after a finding (R22-n) failed before that finding was fixed. Every other test
/// here only strengthens coverage.
@Suite struct GuestProtocolReviewTests {
    // MARK: Frames

    /// The length is checked on the 5 header bytes alone, for every length the field can hold,
    /// before a payload byte is taken, and the decoder refuses every later call.
    @Test(arguments: [UInt32(Frame.maxPayloadLength + 1), 0x7FFF_FFFF, 0x8000_0000, 0xFFFF_FFFF])
    func lengthIsCheckedBeforeAnyPayload(length: UInt32) {
        let header: [UInt8] = [
            UInt8(truncatingIfNeeded: length >> 24), UInt8(truncatingIfNeeded: length >> 16),
            UInt8(truncatingIfNeeded: length >> 8), UInt8(truncatingIfNeeded: length),
            MessageFrameType.json,
        ]
        var decoder = FrameDecoder()
        var input = (header + [0x78, 0x78])[...]
        #expect(throws: AviaryError.self) { _ = try decoder.next(from: &input) }
        // The two payload bytes were never taken.
        #expect(input.count == 2)
        #expect(decoder.bufferedByteCount <= Frame.headerLength)
        var empty: ArraySlice<UInt8> = [0, 0, 0, 0, MessageFrameType.json][...]
        #expect(throws: AviaryError.self) { _ = try decoder.next(from: &empty) }
    }

    /// A refused type is caught on the header too.
    @Test func typeIsCheckedBeforeAnyPayload() {
        var decoder = FrameDecoder()
        var input = ([0, 0, 0x10, 0, 0x02] + [UInt8](repeating: 0x78, count: 16))[...]
        #expect(throws: AviaryError.self) { _ = try decoder.next(from: &input) }
        #expect(input.count == 16)
    }

    // MARK: Ports (amendment A1)

    @Test func everyGuestPortIsPrivileged() {
        // Ruling J1 adds the shell port 1019 and ruling M1 the forward port 1018, below 1024
        // like the others, and the SSH gate 1017 (protocol 12).
        let ports = GuestPort.allCases.map(\.rawValue)
        #expect(Set(ports).count == 7)
        #expect(ports.allSatisfy { $0 < GuestPort.firstUnprivilegedPort })
        #expect(GuestPort.firstUnprivilegedPort == 1024)
        #expect(Set(ports) == [1017, 1018, 1019, 1020, 1021, 1022, 1023])
        #expect(GuestProtocol.firstShellProtocol == 3)
    }

    // MARK: R22-1

    /// R22-1: every message that passes `validate()` must fit in one frame. The limits of
    /// `GuestLimits` once allowed a manifest far larger than 1 MiB, so a valid manifest could not
    /// be sent.
    @Test func r22_1_validManifestFitsAFrame() throws {
        var packages: [ManifestPackage] = []
        for index in 0..<GuestLimits.packages {
            packages.append(
                ManifestPackage(
                    name: "lib" + String(repeating: "x", count: 12) + "-dev-\(index)",
                    version: "1.2.3-4ubuntu5.6~24.04.1", architecture: "arm64"))
        }
        let message = GuestControlMessage.manifest(
            GuestManifest(packages: packages, runtimeVersions: [], setuidFiles: []))
        try message.validate()
        _ = try message.frame()
    }

    /// R22-1, host to guest: a `provisionStep` whose script is within `scriptBytes` but made of
    /// control characters grows sixfold under the JSON escapes and cannot be framed.
    @Test func r22_1_validScriptFitsAFrame() throws {
        let script = String(repeating: "\u{1}", count: GuestLimits.scriptBytes)
        let message = HostControlMessage.provisionStep(
            ProvisionStep(index: 0, name: "step", script: script, timeoutMs: 1_000))
        try message.validate()
        _ = try message.frame()
    }

    /// R22-1, host to guest: a `configureBuild` whose environment is within its limits (then 256
    /// entries of up to 32 KiB) could not be framed. The value length follows the limit, which
    /// R22-1 lowered below the 8 KiB this test first used.
    @Test func r22_1_validEnvironmentFitsAFrame() throws {
        var environment: [String: String] = [:]
        for index in 0..<GuestLimits.environmentEntries {
            environment["VAR_\(index)"] = String(
                repeating: "v", count: GuestLimits.environmentValueBytes)
        }
        let message = HostControlMessage.configureBuild(
            ConfigureBuild(buildId: "b", caCertificate: "", environment: environment))
        try message.validate()
        _ = try message.frame()
    }

    // MARK: R22-5

    /// R22-5 (B13): the host must learn a guest's protocol number from its hello even when that
    /// protocol changed the hello. The strict schema once refused the hello first, so a newer
    /// guest was refused as a broken one, not told to update.
    @Test func r22_5_newerGuestHelloIsReportedAsNewer() {
        let payload = Array(
            ("{\"bootTime\":1,\"guestVersion\":\"2.0.0\",\"imageId\":\"\",\"os\":\"Ubuntu\","
                + "\"protocolNumber\":\(GuestProtocol.current + 1),\"sessionId\":\"s1\","
                + "\"type\":\"hello\"}").utf8)
        do throws(AviaryError) {
            _ = try GuestControlMessage.decode(payload: payload)
            Issue.record("a hello with an unknown field was taken")
        } catch {
            #expect(error.message == GuestProtocol.newerGuestMessage)
        }
    }

    // MARK: Sequences and integers

    @Test func eventAndAckSequenceBounds() throws {
        func event(_ sequence: String) -> [UInt8] {
            Array(
                ("{\"data\":\"eA==\",\"index\":0,\"sequence\":\(sequence),"
                    + "\"stream\":\"stdout\",\"type\":\"stepOutput\"}").utf8)
        }
        #expect(throws: AviaryError.self) { try GuestEventMessage.decode(payload: event("0")) }
        #expect(throws: AviaryError.self) { try GuestEventMessage.decode(payload: event("-1")) }
        #expect(throws: AviaryError.self) {
            try GuestEventMessage.decode(payload: event("9007199254740992"))
        }
        #expect(throws: AviaryError.self) { try GuestEventMessage.decode(payload: event("1.0")) }
        let top = try GuestEventMessage.decode(payload: event("9007199254740991"))
        #expect(top.sequence == GuestLimits.maxSafeInteger)

        func ack(_ sequence: String) -> [UInt8] {
            Array("{\"sequence\":\(sequence),\"type\":\"ack\"}".utf8)
        }
        #expect(try EventAcknowledgement.decode(payload: ack("0")).sequence == 0)
        #expect(try EventAcknowledgement.decode(payload: ack("-0")).sequence == 0)
        #expect(throws: AviaryError.self) { try EventAcknowledgement.decode(payload: ack("-1")) }
        #expect(throws: AviaryError.self) {
            try EventAcknowledgement.decode(payload: ack("99999999999999999999999"))
        }
    }

    /// Swift compares member names by canonical equivalence and Go by bytes. The Kelvin sign
    /// U+212A is canonically equivalent to "K". Both sides must refuse an environment with both
    /// spellings, so the two readers cannot disagree on its value.
    @Test func canonicallyEquivalentNamesAreRefused() {
        let escaped = Array(
            ("{\"buildId\":\"b\",\"caCertificate\":\"\",\"environment\":{\"K\":\"a\","
                + "\"\\u212a\":\"b\"},\"type\":\"configureBuild\"}").utf8)
        let raw = Array(
            ("{\"buildId\":\"b\",\"caCertificate\":\"\",\"environment\":{\"K\":\"a\","
                + "\"\u{212A}\":\"b\"},\"type\":\"configureBuild\"}").utf8)
        #expect(throws: AviaryError.self) { try HostControlMessage.decode(payload: escaped) }
        #expect(throws: AviaryError.self) { try HostControlMessage.decode(payload: raw) }
    }
}
