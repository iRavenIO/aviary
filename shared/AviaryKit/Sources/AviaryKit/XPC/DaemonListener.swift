import Foundation

/// An exported object that is told when its connection ends (the client quit, crashed or was
/// cut). It may be called on any thread, more than once.
public protocol ConnectionLifecycleObserver: AnyObject, Sendable {
    func connectionEnded()
}

/// The daemon's end of the XPC connection: wraps `NSXPCListener`, applies a `PeerPolicy`, and
/// gives each accepted connection its own exported object from a factory.
///
/// Concurrency: `NSXPCListener` is not `Sendable`. It is created in `init`, never replaced, and
/// only touched through its own thread-safe methods, so the class is `@unchecked Sendable` and
/// holds no other mutable state.
public final class DaemonListener: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    public enum Target: Sendable, Equatable {
        /// A Mach service declared in the LaunchAgent (spec 14.1) or registered for a test.
        case machService(String)
        /// An anonymous listener; clients reach it through `endpoint` (unit tests, R3).
        case anonymous
    }

    /// Gives the exported object for one new connection.
    public typealias Exporter = @Sendable () -> any AviaryDaemonProtocol

    private let listener: NSXPCListener
    private let policy: PeerPolicy
    private let exporter: Exporter

    /// Refuses a signed policy whose requirement is empty (a Release build without a team
    /// identifier, R4).
    public init(
        target: Target, policy: PeerPolicy, exporter: @escaping Exporter
    ) throws(AviaryError) {
        if case .signed(let requirement) = policy, requirement.isEmpty {
            throw AviaryError(
                .internal,
                message:
                    "This build has no code signing requirement, so the daemon will not listen.")
        }
        switch target {
        case .machService(let name): listener = NSXPCListener(machServiceName: name)
        case .anonymous: listener = NSXPCListener.anonymous()
        }
        self.policy = policy
        self.exporter = exporter
        super.init()
        policy.apply(to: listener)
        listener.delegate = self
    }

    /// The endpoint a client in the same process connects to.
    public var endpoint: NSXPCListenerEndpoint { listener.endpoint }

    public func resume() { listener.resume() }

    public func invalidate() { listener.invalidate() }

    public func listener(
        _ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection
    ) -> Bool {
        guard policy.accepts(peerUserId: newConnection.effectiveUserIdentifier) else {
            return false
        }
        newConnection.exportedInterface = XPCInterface.daemon()
        let exported = exporter()
        newConnection.exportedObject = exported
        // M1: an object that wants to know when its client goes away is told.
        if let observer = exported as? any ConnectionLifecycleObserver {
            newConnection.invalidationHandler = { [weak observer] in observer?.connectionEnded() }
            newConnection.interruptionHandler = { [weak observer] in observer?.connectionEnded() }
        }
        newConnection.resume()
        return true
    }
}
