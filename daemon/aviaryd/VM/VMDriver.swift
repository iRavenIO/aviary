import AviaryKit
import AviaryTelemetry
import Dispatch
import Foundation
import Synchronization
import Virtualization

/// Why a VM stopped, as its driver saw it.
public enum VMDriverStop: Sendable, Equatable, Hashable {
    /// The guest powered off by itself, for example after the `poweroff` message.
    case guestStopped
    /// The framework stopped the VM because of an error.
    case error(String)
    /// The host called the framework's `stop()`.
    case forced
}

/// One VM, as the VM manager drives it. The real form wraps the framework's VM object; tests
/// use a fake, so every state change, failure path and cleanup runs without a VM.
///
/// The driver calls the `onStop` closure its factory was given once the VM has stopped, for
/// every reason, `stop()` included.
public protocol VMDriver: AnyObject, Sendable {
    /// Opens connections to the guest's vsock ports (amendment A1).
    var connector: any GuestConnector { get }
    /// Starts the VM. Returns when the framework says it runs.
    func start() async throws(AviaryError)
    /// The framework's `stop()`: the VM ends at once, as if its power were cut.
    func stop() async throws(AviaryError)
    /// Pauses the VM's processors.
    func pause() async throws(AviaryError)
    /// Resumes a paused VM.
    func resume() async throws(AviaryError)
}

/// Makes one driver per VM.
public protocol VMDriverFactory: Sendable {
    /// A driver for `configuration`. The VM does not run yet. `onStop` is called once, when
    /// the VM has stopped.
    func makeDriver(
        for configuration: LinuxVMConfiguration,
        onStop: @escaping @Sendable (VMDriverStop) -> Void
    ) throws(AviaryError) -> any VMDriver
}

/// The real factory: `VZVirtualMachine`, each on its own serial queue.
public struct VirtualizationDriverFactory: VMDriverFactory {
    public init() {}

    public func makeDriver(
        for configuration: LinuxVMConfiguration,
        onStop: @escaping @Sendable (VMDriverStop) -> Void
    ) throws(AviaryError) -> any VMDriver {
        try VirtualizationVMDriver(configuration: configuration.configuration, onStop: onStop)
    }
}

/// The framework's VM object behind the `VMDriver` protocol.
///
/// The framework wants every call on the VM's queue, so the object is touched only there. The
/// queue is the driver's own, so a slow VM never blocks a Swift concurrency thread.
public final class VirtualizationVMDriver: NSObject, VMDriver, VZVirtualMachineDelegate,
    @unchecked Sendable
{
    // @unchecked: `machine` is used only on `queue`, which the framework requires anyway. The
    // stop report is guarded by a mutex.
    private let queue: DispatchQueue
    private let machine: VZVirtualMachine
    private let onStop: @Sendable (VMDriverStop) -> Void
    private let reported = Mutex(false)
    public let connector: any GuestConnector

    /// Creates the VM object on a new serial queue. The VM does not run yet.
    public init(
        configuration: VZVirtualMachineConfiguration,
        onStop: @escaping @Sendable (VMDriverStop) -> Void
    ) throws(AviaryError) {
        let queue = DispatchQueue(label: "aviary.vm.driver")
        let machine = queue.sync { VZVirtualMachine(configuration: configuration, queue: queue) }
        let device = queue.sync { machine.socketDevices.first as? VZVirtioSocketDevice }
        guard let device else {
            throw AviaryError(.internal, message: "The VM has no virtio socket device.")
        }
        self.queue = queue
        self.machine = machine
        self.onStop = onStop
        self.connector = VirtioSocketConnector(device: device, queue: queue)
        super.init()
        queue.sync { machine.delegate = self }
    }

    public func start() async throws(AviaryError) {
        let result = await withCheckedContinuation {
            (continuation: CheckedContinuation<Result<Void, AviaryError>, Never>) in
            queue.async {
                self.machine.start { outcome in
                    switch outcome {
                    case .success:
                        continuation.resume(returning: .success(()))
                    case .failure(let error):
                        continuation.resume(
                            returning: .failure(Self.failure("start", error)))
                    }
                }
            }
        }
        try result.get()
    }

    public func stop() async throws(AviaryError) {
        try await run("stop") { machine, done in machine.stop(completionHandler: done) }
        report(.forced)
    }

    public func pause() async throws(AviaryError) {
        try await run("pause") { machine, done in
            machine.pause { outcome in
                if case .failure(let error) = outcome { done(error) } else { done(nil) }
            }
        }
    }

    public func resume() async throws(AviaryError) {
        try await run("resume") { machine, done in
            machine.resume { outcome in
                if case .failure(let error) = outcome { done(error) } else { done(nil) }
            }
        }
    }

    // MARK: VZVirtualMachineDelegate

    public func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        report(.guestStopped)
    }

    public func virtualMachine(
        _ virtualMachine: VZVirtualMachine, didStopWithError error: any Error
    ) {
        report(.error(error.localizedDescription))
    }

    // MARK: Helpers

    private func report(_ stop: VMDriverStop) {
        let first = reported.withLock { (done: inout Bool) -> Bool in
            defer { done = true }
            return !done
        }
        if first { onStop(stop) }
    }

    private func run(
        _ action: String,
        _ body: @escaping (VZVirtualMachine, @escaping (Error?) -> Void) -> Void
    ) async throws(AviaryError) {
        let result = await withCheckedContinuation {
            (continuation: CheckedContinuation<Result<Void, AviaryError>, Never>) in
            queue.async {
                body(self.machine) { error in
                    if let error {
                        continuation.resume(returning: .failure(Self.failure(action, error)))
                    } else {
                        continuation.resume(returning: .success(()))
                    }
                }
            }
        }
        try result.get()
    }

    private static func failure(_ action: String, _ error: any Error) -> AviaryError {
        AviaryError(
            .internal, message: "The VM could not \(action): \(error.localizedDescription)")
    }
}
