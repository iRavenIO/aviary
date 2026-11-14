import Foundation

/// The Mach service of the daemon, declared in the LaunchAgent's `MachServices` (spec 14.1).
// Spec is silent: the name; the plan fixes `com.iraven.aviary.daemon`.
public let machServiceName = "com.iraven.aviary.daemon"

public enum XPCInterface {
    /// The interface of `AviaryDaemonProtocol`, for both ends of a connection.
    public static func daemon() -> NSXPCInterface {
        NSXPCInterface(with: AviaryDaemonProtocol.self)
    }
}
