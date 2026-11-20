import Testing

@testable import aviary_integration

// The runner's own checks (plan task 20), the same list `aviary-integration --self-test` runs.
// Each check uses fake free-space and load sources or a dry run, so none boots a VM.

@Suite struct SelfTestTests {
    /// One test per check, named by the check.
    @Test(arguments: SelfTest.cases.map(\.name))
    func check(_ name: String) async throws {
        let item = try #require(SelfTest.cases.first { $0.name == name })
        try await item.body()
    }

    /// The names are unique, so each name above picks its own check, and the list is not empty.
    @Test func everyCheckHasItsOwnName() {
        #expect(SelfTest.cases.count >= 33)
        #expect(Set(SelfTest.cases.map(\.name)).count == SelfTest.cases.count)
    }
}
