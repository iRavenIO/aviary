import Testing

@testable import AviaryKit

/// Guest protocol 14: `containersOff` in `configureRun`.
@Suite struct GuestContainersOffTests {
    private func run(_ off: Bool) -> ConfigureRun {
        var run = GuestFixtures.configureRun
        run.containersOff = off
        return run
    }

    @Test func writtenOnlyWhenSet() throws {
        let without = try run(false).asMessage.payload()
        #expect(!String(decoding: without, as: UTF8.self).contains("containersOff"))
        #expect(try HostControlMessage.decode(payload: without) == run(false).asMessage)
        let with = try run(true).asMessage.payload()
        #expect(String(decoding: with, as: UTF8.self).contains("\"containersOff\":true"))
        #expect(try HostControlMessage.decode(payload: with) == run(true).asMessage)
    }

    /// Negative: false or another kind is refused, so each meaning has one form.
    @Test func readerRefusals() throws {
        let text = String(decoding: try run(true).asMessage.payload(), as: UTF8.self)
        let good = "\"containersOff\":true"
        for replacement in ["false", "\"true\"", "1", "null"] {
            let changed = text.replacingOccurrences(
                of: good, with: "\"containersOff\":\(replacement)")
            #expect(changed != text)
            #expect(throws: AviaryError.self, "\(replacement)") {
                try HostControlMessage.decode(payload: Array(changed.utf8))
            }
        }
    }
}
