import Testing

@testable import AviaryStorage

@Suite struct AviaryStorageTests {
    @Test func placeholderName() {
        #expect(AviaryStoragePlaceholder.name == "AviaryStorage")
    }
}
