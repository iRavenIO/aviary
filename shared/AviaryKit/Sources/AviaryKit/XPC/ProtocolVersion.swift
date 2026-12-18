import Foundation

/// The version of the XPC protocol between the app, the CLI and the daemon (spec 14.1).
///
/// Both ends compare versions in `hello`. A difference is not negotiated: the app shows
/// `ProtocolVersion.mismatchMessage` and the person restarts Aviary.
public enum ProtocolVersion {
    /// The version this build speaks. Raise it on any change of a method or an envelope.
    // 45: `openSSH` and `StartRunRequest.ssh` (desktop SSH plan, D3b).
    public static let current = 45

    /// The text of spec 14.1, in Aviary's name (ADR 0001).
    public static let mismatchMessage = "Restart Aviary to finish updating"

    /// The error for two sides on different versions.
    public static var mismatchError: AviaryError {
        AviaryError(.invalidState, message: mismatchMessage)
    }

    /// Throws `mismatchError` unless both sides speak the same version.
    public static func check(client: Int, daemon: Int) throws {
        guard client == daemon else { throw mismatchError }
    }
}
