import CryptoKit
import Foundation

/// Names of the daemon's Mach service (plan ruling R3).
public enum ServiceName {
    /// The Release name, declared in the LaunchAgent's `MachServices`.
    public static let release = "com.iraven.aviary.daemon"

    /// The name for a Debug root: `<release>.dev.<8 hex of SHA-256 of the root's absolute path
    /// in UTF-8>`. The path is used as given; the caller passes the absolute path.
    public static func debug(root: String) -> String {
        let digest = SHA256.hash(data: Data(root.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return release + ".dev." + String(hex.prefix(8))
    }
}
