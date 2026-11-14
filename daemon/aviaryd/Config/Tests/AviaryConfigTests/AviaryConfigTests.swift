import Testing

@testable import AviaryConfig

@Suite struct AviaryConfigTests {
    @Test func placeholderName() {
        #expect(AviaryConfigPlaceholder.name == "AviaryConfig")
    }
}
