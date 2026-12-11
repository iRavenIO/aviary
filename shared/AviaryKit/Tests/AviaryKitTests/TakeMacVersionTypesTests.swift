import Foundation
import Testing

@testable import AviaryKit

// The form of the `takeMacVersion` request (next version plan, E6).
@Suite struct TakeMacVersionTypesTests {
    private func violation(_ path: String) -> AviaryError? {
        TakeMacVersionRequest(runId: "run-1", path: path).violation
    }

    @Test func anAbsolutePathIsSound() {
        #expect(violation("/Users/me/project/a.txt") == nil)
    }

    @Test func aRelativeEmptyOrDotDotPathIsRefused() {
        #expect(violation("a.txt") != nil)
        #expect(violation("") != nil)
        #expect(violation("/Users/me/../other/a.txt") != nil)
        #expect(violation("/Users/me/project/..") != nil)
    }

    @Test func aControlCharacterOrALongPathIsRefused() {
        #expect(violation("/Users/me/a\u{0}b") != nil)
        #expect(violation("/Users/me/a\nb") != nil)
        #expect(violation("/" + String(repeating: "a", count: 3000)) != nil)
    }

    @Test func aNameThatMerelyContainsDotsIsSound() {
        #expect(violation("/Users/me/project/..a/b..c") == nil)
    }
}
