import Foundation

/// The Mach service of the daemon, declared in the LaunchAgent's `MachServices` (spec 14.1).
// Spec is silent: the name; the plan fixes `com.iraven.aviary.daemon`.
public let machServiceName = ServiceName.release

public enum XPCInterface {
    /// The interface of `AviaryDaemonProtocol`, for both ends of a connection.
    public static func daemon() -> NSXPCInterface {
        let interface = NSXPCInterface(with: AviaryDaemonProtocol.self)
        // The progress sink travels as a proxy argument (index 1 of `startRun`).
        interface.setInterface(
            NSXPCInterface(with: RunProgressSink.self),
            for: #selector(AviaryDaemonProtocol.startRun(request:progress:reply:)),
            argumentIndex: 1,
            ofReply: false)
        // `importFiles` takes an array of file handles (index 1, ruling I2). Nothing else may
        // be decoded there.
        interface.setClasses(
            NSSet(array: [NSArray.self, FileHandle.self]) as? Set<AnyHashable> ?? [],
            for: #selector(AviaryDaemonProtocol.importFiles(request:files:reply:)),
            argumentIndex: 1,
            ofReply: false)
        return interface
    }
}
