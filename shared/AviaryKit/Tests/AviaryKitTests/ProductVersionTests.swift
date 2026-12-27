import Foundation
import Testing

@testable import AviaryKit

@Suite struct ProductVersionTests {
    @Test func aProgramHasTheVersionOfItsApp() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let contents = root.appending(path: "Aviary.app/Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist = ["CFBundleShortVersionString": "1.2.3"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appending(path: "Info.plist"))
        for place in ["MacOS/aviaryd", "Helpers/aviary"] {
            #expect(ProductVersion.of(executable: contents.appending(path: place)) == "1.2.3")
        }
        #expect(ProductVersion.of(executable: root.appending(path: "bin/aviary")) == "0.0.0")
        #expect(ProductVersion.of(executable: nil) == "0.0.0")
    }
}
