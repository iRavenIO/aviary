import Foundation
import Testing

@testable import AviaryKit

/// The actor of a record (`docs/record-contract.md`).
@Suite struct EventActorTests {
    private static let device = "0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10"
    private static let id = "0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a11"

    private static func event(_ actor: EventActor?, trust: Trust = .host) -> Event {
        Event(
            runId: RunID(rawValue: "run_01HZ0000000000000000000000")!, id: 1,
            ts: 1_766_000_000_000_000, kind: .lifecycle, source: .hostVM, trust: trust,
            summary: "Run started", status: .ok, actor: actor)
    }

    private static func bytes(_ actor: EventActor?, trust: Trust = .host) throws -> Data {
        try CanonicalEvent.bytes(
            of: event(actor, trust: trust), deviceId: device, eventId: id, prevHash: nil,
            blobDigests: [:])
    }

    /// The example of the contract, byte for byte and with its hash.
    @Test func anActorIsWrittenAndRead() throws {
        let made = try Self.bytes(.macPerson(uid: 501))
        #expect(
            String(decoding: made, as: UTF8.self)
                == #"{"actor":{"id":"uid:501","kind":"person","vouched_by":"mac"},"device_id":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10","event_id":"0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a11","kind":"lifecycle","origin":"host.vm","outcome":"ok","run_id":"run_01HZ0000000000000000000000","schema":"aviary-event/v1","seq":1,"summary":"Run started","trust":"host","ts":1766000000000000}"#
        )
        #expect(
            CanonicalEvent.hash(made)
                == "sha384:ed6c3d879422d1b19e67f0e612921f7f669b11cdd9d0624922ea41e3f63a6a90"
                + "2a735e1fc3136162f045bec3e391f972")
        #expect(EventActor.stored(in: made) == .macPerson(uid: 501))
        #expect(CanonicalEvent.mismatch(of: Self.event(.macPerson(uid: 501)), in: made) == nil)
        #expect(CanonicalEvent.mismatch(of: Self.event(.macSystem), in: made) == "actor")
        // A record without one is what it always was, and a reader makes nobody up.
        let without = try Self.bytes(nil)
        #expect(!String(decoding: without, as: UTF8.self).contains("actor"))
        #expect(EventActor.stored(in: without) == nil)
    }

    /// An id is refused, never cut: an act whose author cannot be written must not happen.
    @Test func anActorThatBreaksTheLimitsIsRefused() throws {
        for id in ["", "a\nb", "a\u{7F}", String(repeating: "a", count: 513)] {
            #expect(EventActor(kind: .person, id: id, vouchedBy: .mac) == nil)
            #expect(EventActor(kind: .system, vouchedBy: .odin, voucherId: id) == nil)
        }
        // 512 bytes, not 512 characters.
        #expect(
            EventActor(
                kind: .key, id: String(repeating: "\u{E9}", count: 256), vouchedBy: .mac) != nil)
        #expect(
            EventActor(
                kind: .key, id: String(repeating: "\u{E9}", count: 257), vouchedBy: .mac) == nil)
        #expect(EventActor(kind: .person, vouchedBy: .mac) == nil)
        #expect(EventActor(kind: .system, id: "x", vouchedBy: .mac) == nil)
        #expect(EventActor(kind: .system, vouchedBy: .odin) == nil)
        #expect(EventActor(kind: .system, vouchedBy: .mac, voucherId: "o") == nil)
        #expect(EventActor(kind: .system, vouchedBy: .odin, voucherId: "o") != nil)
        // Only what the host saw has an actor.
        #expect(throws: CanonicalEvent.Failure.actorNotFromHost) {
            try Self.bytes(.macSystem, trust: .agent)
        }
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(
                EventActor.self, from: Data(#"{"kind":"person","vouchedBy":"mac"}"#.utf8))
        }
    }

    @Test func aReaderSaysWhatItKnowsAndNoMore() {
        func text(_ actor: JSONValue?, trust: String = "host") -> String {
            var record: [String: JSONValue] = ["trust": .string(trust)]
            record["actor"] = actor
            return EventActor.reading(of: record).text
        }
        let person: JSONValue = .object([
            "kind": .string("person"), "id": .string("a\u{202E}b\u{85}"),
            "vouched_by": .string("mac"),
        ])
        #expect(text(nil) == "not recorded")
        #expect(text(person) == #"a\u{202E}b\u{85}, says this Mac"#)
        // The word of the guest about an actor is not read.
        #expect(text(person, trust: "agent") == "not recorded")
        for strange: JSONValue in [
            .string("me"), .object([:]),
            .object(["kind": .string("robot"), "vouched_by": .string("mac")]),
            .object(["kind": .string("system"), "vouched_by": .string("other")]),
            .object([
                "kind": .string("system"), "vouched_by": .string("mac"), "more": .bool(true),
            ]),
            .object(["kind": .string("person"), "vouched_by": .string("mac")]),
        ] {
            #expect(text(strange) == "not known to this version")
        }
    }
}
