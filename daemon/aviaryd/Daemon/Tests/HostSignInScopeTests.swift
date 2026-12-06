import AviaryCredentials
import Foundation
import Testing

@testable import aviaryd

// First-test fixes F11b (C63): the daemon passes the preview root to `KeychainScope` and picks
// the reader of the sign-in of this Mac from `readsHostSignIn`. No test reads the Keychain, the
// real `~/.aviary` or `~/.aviary-preview`: only the reader's type is checked, and the one scope
// that qualifies gets an injected resolver.

@Suite("Host sign-in scope")
struct HostSignInScopeTests {
    /// Security negative test: a test daemon on a temporary root still refuses.
    @Test func aTemporaryRootStillRefuses() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("serve-\(UUID().uuidString)/.aviary-preview").path
        let scope = KeychainScope(
            root: root, realRoot: realConfigRoot(), previewRoot: realPreviewRoot())
        #expect(!scope.readsHostSignIn)
        #expect(LiveServeServices.hostKeychainReader(for: scope) is RefusingHostKeychainReader)
    }

    /// Security negative test: a root that only standardises to the preview root refuses.
    @Test func aDotDotPathToThePreviewRootRefuses() {
        let preview = realPreviewRoot()
        let parent = (preview as NSString).deletingLastPathComponent
        let root = parent + "/x/../.aviary-preview"
        let scope = KeychainScope(
            root: root, realRoot: realConfigRoot(), previewRoot: preview, resolve: { $0 })
        #expect(LiveServeServices.hostKeychainReader(for: scope) is RefusingHostKeychainReader)
    }

    @Test func theExactPreviewRootReads() {
        let preview = realPreviewRoot()
        #expect(preview.hasSuffix("/.aviary-preview"))
        #expect(
            preview == (realConfigRoot() as NSString).deletingLastPathComponent
                + "/.aviary-preview")
        let scope = KeychainScope(
            root: preview, realRoot: realConfigRoot(), previewRoot: preview, resolve: { $0 })
        #expect(scope.readsHostSignIn)
        #expect(LiveServeServices.hostKeychainReader(for: scope) is SecurityHostKeychainReader)
    }

    @Test func theRealRootReads() {
        #expect(
            LiveServeServices.hostKeychainReader(for: .real) is SecurityHostKeychainReader)
    }
}
