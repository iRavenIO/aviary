import AviaryKit
import AviaryStorage
import Foundation
import GRDB
import Testing

@testable import AviaryGateway

/// The `ssh-stream` record of `av-proxy`.
@Suite struct SSHStreamTests {
    private static let vm: VMID = "vm-001"

    private static func refused(_ body: String) -> Bool {
        do {
            _ = try GatewayWire.decodeRecord(
                Array("{\"version\":1,\"type\":\"ssh-stream\",\"body\":\(body)}".utf8))
            return false
        } catch {
            return true
        }
    }

    @Test func theRecordDecodes() throws {
        let body = #"{"id":7,"name":"git.example.com","open":true}"#
        let message = try GatewayWire.decodeRecord(
            Array(#"{"version":1,"type":"ssh-stream","body":\#(body)}"#.utf8))
        #expect(message == .sshStream(.init(id: 7, name: "git.example.com", open: true)))
        #expect(message.typeName == "ssh-stream")
    }

    /// Security negative test: the decoder refuses what the Go one refuses.
    @Test func badRecordsAreRefused() {
        let long = String(repeating: "a.", count: 127) + "aa"
        for body in [
            #"{"id":1,"name":"a.example","open":true,"port":22}"#,
            #"{"id":1,"name":"a.example"}"#,
            #"{"name":"a.example","open":true}"#,
            #"{"id":1,"open":true}"#,
            #"{"id":0,"name":"a.example","open":true}"#,
            #"{"id":-1,"name":"a.example","open":true}"#,
            #"{"id":9007199254740992,"name":"a.example","open":true}"#,
            #"{"id":1,"name":"","open":true}"#,
            #"{"id":1,"name":"\#(long)","open":true}"#,
            #"{"id":1,"name":"192.0.2.1","open":true}"#,
            #"{"id":1,"name":"2001:db8::1","open":true}"#,
            #"{"id":1,"name":"*.example.com","open":true}"#,
            #"{"id":1,"name":"a.example","open":1}"#,
        ] {
            #expect(Self.refused(body), "\(body)")
        }
    }

    /// Security negative test: only `av-proxy` may send the type.
    @Test func onlyTheProxySendsIt() {
        #expect(GatewayHelper.proxy.recordTypes.contains("ssh-stream"))
        #expect(!GatewayHelper.netstack.recordTypes.contains("ssh-stream"))
        #expect(!GatewayHelper.injector.recordTypes.contains("ssh-stream"))
    }

    private static func send(
        _ sink: RecordSink, _ id: UInt64, _ name: String, open: Bool,
        from helper: GatewayHelper = .proxy, vm: VMID = vm
    ) {
        sink.receive(
            vm: vm,
            record: GatewayRecord(
                helper: helper, message: .sshStream(.init(id: id, name: name, open: open))))
    }

    @Test func aSessionRecordIsDecodedStrictly() throws {
        func decode(_ body: String) throws -> GatewayRecordMessage {
            try GatewayWire.decodeRecord(
                Array(#"{"version":1,"type":"ssh-session","body":\#(body)}"#.utf8))
        }
        let good = #"{"id":7,"name":"git.example.com","hostKey":"aw==","signature":"cw=="}"#
        #expect(
            try decode(good)
                == .sshSession(
                    .init(id: 7, name: "git.example.com", hostKey: [0x6B], signature: [0x73])))
        let long = Data(count: GatewaySSHSession.maxSignatureBytes + 1).base64EncodedString()
        for bad in [
            good.replacingOccurrences(of: "7", with: "0"),
            good.replacingOccurrences(of: "git.example.com", with: "192.0.2.1"),
            good.replacingOccurrences(of: "aw==", with: ""),
            good.replacingOccurrences(of: "aw==", with: "a w="),
            good.replacingOccurrences(of: "cw==", with: long),
            #"{"id":7,"name":"git.example.com","hostKey":"aw=="}"#,
        ] {
            #expect(throws: GatewayWireError.self) { try decode(bad) }
        }
        #expect(GatewayHelper.proxy.recordTypes.contains("ssh-session"))
        #expect(!GatewayHelper.injector.recordTypes.contains("ssh-session"))
        #expect(!GatewayHelper.netstack.recordTypes.contains("ssh-session"))
    }

    @Test func theSinkKeepsAProofOnlyWithItsOpenStream() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-ssh-proof-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let database = try AviaryDatabase(folder: DataFolder.open(home: home))
        let sink = RecordSink(database: database, log: { _ in })
        let run = RecordSinkTests.runA
        sink.bind(vm: Self.vm, run: run)
        func prove(
            _ id: UInt64, _ name: String, _ key: UInt8, from helper: GatewayHelper = .proxy
        ) {
            sink.receive(
                vm: Self.vm,
                record: GatewayRecord(
                    helper: helper,
                    message: .sshSession(
                        .init(id: id, name: name, hostKey: [key], signature: [key]))))
        }
        func keys() -> [[UInt8]] { sink.openSSHSessions(run: run).map(\.hostKey) }

        // No stream, another host, another helper.
        prove(1, "a.example", 1)
        Self.send(sink, 1, "a.example", open: true)
        prove(1, "b.example", 2)
        prove(1, "a.example", 3, from: .injector)
        #expect(keys() == [])
        // The first proof counts.
        prove(1, "a.example", 4)
        prove(1, "a.example", 5)
        #expect(keys() == [[4]])
        #expect(sink.openSSHSessions(run: RecordSinkTests.runB) == [])
        // It goes with the stream, and with the binding.
        Self.send(sink, 1, "a.example", open: false)
        #expect(keys() == [])
        Self.send(sink, 2, "a.example", open: true)
        prove(2, "a.example", 6)
        await sink.unbind(vm: Self.vm)
        sink.bind(vm: Self.vm, run: run)
        #expect(keys() == [])
        await sink.flush()
    }

    @Test func theSinkKeepsTheOpenHostsOfARun() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-ssh-sink-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let database = try AviaryDatabase(folder: DataFolder.open(home: home))
        let sink = RecordSink(database: database, log: { _ in })
        let run = RecordSinkTests.runA
        let other = RecordSinkTests.runB

        // Before a VM is bound nothing is kept.
        Self.send(sink, 1, "early.example", open: true)
        sink.bind(vm: Self.vm, run: run)
        #expect(sink.openSSHHosts(run: run) == [])

        Self.send(sink, 1, "b.example", open: true)
        Self.send(sink, 2, "a.example", open: true)
        Self.send(sink, 3, "b.example", open: true)
        // A second open of an id changes nothing.
        Self.send(sink, 2, "evil.example", open: true)
        #expect(sink.openSSHHosts(run: run) == ["a.example", "b.example"])
        #expect(sink.openSSHHosts(run: other) == [])
        // The end of an unknown id, and records of other helpers, do nothing.
        Self.send(sink, 9, "a.example", open: false)
        Self.send(sink, 4, "c.example", open: true, from: .injector)
        Self.send(sink, 2, "a.example", open: false, from: .netstack)
        #expect(sink.openSSHHosts(run: run) == ["a.example", "b.example"])
        Self.send(sink, 1, "b.example", open: false)
        #expect(sink.openSSHHosts(run: run) == ["a.example", "b.example"])
        Self.send(sink, 3, "b.example", open: false)
        Self.send(sink, 2, "a.example", open: false)
        #expect(sink.openSSHHosts(run: run) == [])

        // At most 512 are kept.
        for n in 1...UInt64(RecordSink.maxSSHStreamsPerVM + 1) {
            Self.send(sink, n, "h\(n).example", open: true)
        }
        #expect(sink.openSSHHosts(run: run).count == 512)
        #expect(!sink.openSSHHosts(run: run).contains("h513.example"))

        // Unbinding clears them, also for the next bind.
        await sink.unbind(vm: Self.vm)
        #expect(sink.openSSHHosts(run: run) == [])
        sink.bind(vm: Self.vm, run: run)
        #expect(sink.openSSHHosts(run: run) == [])
        await sink.flush()
        let rows = try await database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM events") ?? -1
        }
        #expect(rows == 0)
        try await database.close()
    }

    /// A channel that ends owes the end of each stream it left open, once.
    @Test func aDoneChannelEndsItsOpenStreams() {
        var streams = OpenSSHStreams()
        streams.note(.record(.sshStream(.init(id: 2, name: "b.example", open: true))))
        streams.note(.record(.sshStream(.init(id: 1, name: "a.example", open: true))))
        streams.note(.record(.sshStream(.init(id: 2, name: "b.example", open: false))))
        streams.note(.closed)
        #expect(streams.ends == [.init(id: 1, name: "a.example", open: false)])
    }
}
