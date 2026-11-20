import Testing

@testable import AviaryVM

@Suite struct AviaryVMTests {
    @Test func placeholderName() {
        #expect(AviaryVMPlaceholder.name == "AviaryVM")
    }
}
