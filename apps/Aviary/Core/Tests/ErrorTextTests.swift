import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

@Suite struct ErrorTextTests {
    private enum Plain: Error { case broke }
    private struct Worded: LocalizedError { var errorDescription: String? { "The disk is full." } }

    /// A system error reads as the system's sentence, not as its debug form.
    @Test func systemErrorsAreSentences() {
        let denied = NSError(
            domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError,
            userInfo: [NSFilePathErrorKey: "/tmp/x"])
        let text = ErrorText.plain(denied)
        #expect(!text.contains("Error Domain"))
        #expect(!text.contains("Code="))
        #expect(text == denied.localizedDescription)
        #expect(ErrorText.plain(Worded()) == "The disk is full.")
        #expect(ErrorText.plain(Plain.broke) == "Unexpected error: broke")
    }
}
