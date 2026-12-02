import AviaryKit
import Foundation

/// Where secrets live: the login Keychain in the product, memory in tests (spec 7.7, B13).
/// Calls are synchronous and may block briefly. Errors never carry a secret.
public protocol SecretStore: Sendable {
    /// The secret of `slot`, or nil when no item exists.
    func read(slot: SlotName) throws -> Secret?
    /// Creates or replaces the item of `slot`.
    func write(slot: SlotName, secret: Secret) throws
    /// Deletes the item of `slot`. Returns false when there was none.
    @discardableResult func delete(slot: SlotName) throws -> Bool
    /// The slots that hold an item, read without reading any secret (ruling G19, A-5).
    func storedSlots() throws -> [SlotName]
}

/// An in-memory `SecretStore` for tests, with a switch per operation to make it fail.
public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    /// Which operation fails next, for the consistency tests.
    public struct Failures: Sendable, Equatable {
        public var read = false
        public var write = false
        public var delete = false
        public var list = false
        public init(
            read: Bool = false, write: Bool = false, delete: Bool = false, list: Bool = false
        ) {
            self.read = read
            self.write = write
            self.delete = delete
            self.list = list
        }
    }

    private let lock = NSLock()
    private var items: [SlotName: Secret] = [:]
    private var failuresValue = Failures()

    public init() {}

    public var failures: Failures {
        get { lock.withLock { failuresValue } }
        set { lock.withLock { failuresValue = newValue } }
    }

    /// The slots that hold an item.
    public var slots: Set<SlotName> { lock.withLock { Set(items.keys) } }

    public func read(slot: SlotName) throws -> Secret? {
        try lock.withLock {
            if failuresValue.read { throw Self.failure("read") }
            return items[slot]
        }
    }

    public func write(slot: SlotName, secret: Secret) throws {
        try lock.withLock {
            if failuresValue.write { throw Self.failure("write") }
            items[slot] = secret
        }
    }

    @discardableResult public func delete(slot: SlotName) throws -> Bool {
        try lock.withLock {
            if failuresValue.delete { throw Self.failure("delete") }
            return items.removeValue(forKey: slot) != nil
        }
    }

    public func storedSlots() throws -> [SlotName] {
        try lock.withLock {
            if failuresValue.list { throw Self.failure("list") }
            return items.keys.sorted { $0.rawValue < $1.rawValue }
        }
    }

    private static func failure(_ operation: String) -> AviaryError {
        AviaryError(.internal, message: "The test secret store refused the \(operation).")
    }
}
