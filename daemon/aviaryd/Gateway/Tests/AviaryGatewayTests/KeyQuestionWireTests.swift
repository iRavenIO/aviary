import AviaryCredentials
import AviaryKit
import AviaryStorage
import Foundation
import Synchronization
import Testing

@testable import AviaryGateway

/// The `key-question` record of av-injector and the `key-answer` message to it.
@Suite struct KeyQuestionWireTests {
    private static let good =
        #"{"ts":5,"id":7,"slot":"github","host":"api.github.com","method":"GET","path":"/user"}"#

    private static func decode(_ body: String) throws -> GatewayRecordMessage {
        try GatewayWire.decodeRecord(
            Array("{\"version\":1,\"type\":\"key-question\",\"body\":\(body)}".utf8))
    }

    @Test func aQuestionDecodesAndAWrongOneIsRefused() throws {
        #expect(
            try Self.decode(Self.good)
                == .keyQuestion(
                    .init(
                        ts: 5, id: 7, slot: "github", host: "api.github.com", method: "GET",
                        path: "/user")))
        let long = "/" + String(repeating: "a", count: GatewayKeyQuestion.maxPathBytes)
        for (from, to) in [
            (#""id":7"#, #""id":0"#), ("api.github.com", "a b"), ("GET", ""), ("GET", "G T"),
            ("/user", ""), ("/user", "/ü"), ("/user", long), (#""slot":"github","#, ""),
            (#""ts":5"#, #""ts":5,"more":1"#),
        ] {
            let bad = Self.good.replacingOccurrences(of: from, with: to)
            #expect(throws: GatewayWireError.self) { try Self.decode(bad) }
        }
    }

    @Test func onlyTheInjectorMaySendIt() {
        #expect(
            GatewayHelper.allCases.filter { $0.recordTypes.contains("key-question") }
                == [.injector])
        #expect(
            GatewayHelper.allCases.filter { $0.recordTypes.contains("key-use") } == [.injector])
    }

    @Test func aUseDecodesAndAWrongOneIsRefused() throws {
        func decode(_ body: String) throws -> GatewayRecordMessage {
            try GatewayWire.decodeRecord(
                Array("{\"version\":1,\"type\":\"key-use\",\"body\":\(body)}".utf8))
        }
        let good = #"{"ts":5,"slot":"github","host":"github.com"}"#
        #expect(try decode(good) == .keyUse(.init(ts: 5, slot: "github", host: "github.com")))
        for (from, to) in [
            ("github.com", "a b"), (#""ts":5,"#, ""), (#""ts":5"#, #""ts":5,"x":1"#),
        ] {
            let bad = good.replacingOccurrences(of: from, with: to)
            #expect(throws: GatewayWireError.self) { try decode(bad) }
        }
    }

    @Test func anAnswerHasTheExactForm() throws {
        for answer in [GatewayKeyAnswer.once, .run, .refuse] {
            let frame = try GatewayWire.frame(.keyAnswer(id: 7, answer: answer))
            #expect(
                String(decoding: frame.bytes.dropFirst(4), as: UTF8.self)
                    == #"{"version":1,"type":"key-answer","body":{"id":7,"answer":"\#(answer.rawValue)"}}"#
            )
        }
        #expect(throws: GatewayWireError.self) {
            try GatewayWire.frame(.keyAnswer(id: 0, answer: .once))
        }
    }

    /// Security negative test: only av-injector of a bound VM asks.
    @Test func onlyTheInjectorOfABoundRunAsks() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-key-question-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let database = try AviaryDatabase(folder: DataFolder.open(home: home))
        let sink = RecordSink(database: database, log: { _ in })
        let asked = Mutex<[RunID]>([])
        sink.setKeyQuestions { run, _ in asked.withLock { $0.append(run) } }
        let question = try Self.decode(Self.good)
        let vm: VMID = "vm-001"
        sink.receive(vm: vm, record: GatewayRecord(helper: .injector, message: question))
        sink.bind(vm: vm, run: RecordSinkTests.runA)
        sink.receive(vm: vm, record: GatewayRecord(helper: .proxy, message: question))
        #expect(asked.withLock { $0 }.isEmpty)
        sink.receive(vm: vm, record: GatewayRecord(helper: .injector, message: question))
        #expect(asked.withLock { $0 } == [RecordSinkTests.runA])
        try await database.close()
    }
}
