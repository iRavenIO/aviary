import XCTest

@testable import AviaryKit

/// The only test that names the XPC protocol number. A new protocol changes
/// `ProtocolVersion.current` and this one line.
final class ProtocolVersionTests: XCTestCase {
    func testTheCurrentProtocolNumber() {
        XCTAssertEqual(ProtocolVersion.current, 44)
    }
}
