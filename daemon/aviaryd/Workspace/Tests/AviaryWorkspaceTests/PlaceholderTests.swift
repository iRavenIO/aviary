import Testing

@testable import AviaryWorkspace

@Suite struct AviaryWorkspacePlaceholderTests {
    @Test func placeholderName() {
        #expect(AviaryWorkspacePlaceholder.name == "AviaryWorkspace")
    }
}
