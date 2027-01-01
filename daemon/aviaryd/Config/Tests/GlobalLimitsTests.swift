import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// The eight number keys. At their defaults they equal the values
/// the code had before; out of range is refused by the schema.
@Suite struct GlobalLimitsTests {
    @Test func theBuiltInDefaultsGiveTodaysValues() throws {
        let tree = BuiltInDefaults.tree(physicalMemory: 16 << 30)
        let standard = GlobalLimits.standard
        #expect(tree["log"]?["sealPolicy"]?.string == standard.sealPolicy.rawValue)
        #expect(tree["log"]?["heartbeatSeconds"]?.int == 60)
        #expect(tree["vm"]?["standbyIdleSeconds"]?.int == 60)
        #expect(tree["vm"]?["freeSpacePauseGB"]?.int == 2)
        #expect(tree["vm"]?["freeSpaceStartGB"]?.int == 5)
        #expect(tree["access"]?["answerTimeoutSeconds"]?.int == 120)
        #expect(tree["desktop"]?["idleMinutes"]?.int == 30)
        #expect(tree["app"]?["unlockMinutes"]?.int == ActionLockState.defaultMinutes)
        #expect(tree["images"]?["sessionIdleMinutes"]?.int == 120)
        #expect(standard.heartbeatSeconds == 60 && standard.standbyIdleSeconds == 60)
        #expect(standard.freeSpacePauseGB == 2 && standard.freeSpaceStartGB == 5)
        #expect(standard.answerTimeoutSeconds == 120 && standard.desktopIdleMinutes == 30)
        #expect(standard.imageSessionIdleMinutes == 120)
        #expect(GlobalLimits(ConfigGlobal()) == standard)
    }

    @Test func aValueOutOfRangeIsHeldToTheRangeAndStartNeverFallsBelowPause() {
        let low = GlobalLimits(
            heartbeatSeconds: 1, standbyIdleSeconds: 1, freeSpacePauseGB: 0, freeSpaceStartGB: 0,
            answerTimeoutSeconds: 1, desktopIdleMinutes: 1, imageSessionIdleMinutes: 1)
        #expect(low.heartbeatSeconds == 15 && low.standbyIdleSeconds == 30)
        #expect(low.freeSpacePauseGB == 2 && low.freeSpaceStartGB == 5)
        #expect(low.answerTimeoutSeconds == 30 && low.desktopIdleMinutes == 5)
        #expect(low.imageSessionIdleMinutes == 15)
        let crossed = GlobalLimits(freeSpacePauseGB: 50, freeSpaceStartGB: 10)
        #expect(crossed.freeSpaceStartGB == 50)
    }

    /// The access answer wait stays at or below 120 s,
    /// under the guest's 125 s, so the host never keeps a dialog open after the agent was told
    /// no. The schema refuses a longer wait and the limits hold it to 120.
    @Test func theAnswerWaitNeverOutlastsTheGuest() throws {
        #expect(GlobalLimits(answerTimeoutSeconds: 600).answerTimeoutSeconds == 120)
        #expect(GlobalLimits(answerTimeoutSeconds: 120).answerTimeoutSeconds == 120)
        for (seconds, refused) in [(120, false), (121, true), (600, true)] {
            let file = try NodeBuilder.json(
                #"{"access": {"answerTimeoutSeconds": \#(seconds)}}"#, file: "/test/config.yaml")
            var context = SchemaCheckContext(kind: .global)
            SchemaChecks.checkFile(&context, file, kind: .global)
            let onKey = context.diagnostics.filter {
                $0.keyPath == "access.answerTimeoutSeconds"
            }
            #expect(onKey.isEmpty == !refused, "\(seconds) s")
        }
    }
}
