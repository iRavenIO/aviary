import Testing

@testable import AviaryAppCore

@Suite struct AviaryAppCoreTests {
    @Test func moduleNamesItsPlan() {
        #expect(AviaryAppCore.plan.hasSuffix("m6-plan.md"))
    }
}
