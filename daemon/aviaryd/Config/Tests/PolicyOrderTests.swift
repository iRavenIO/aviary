import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// `tests/fixtures/policy-vectors/orders.json` is written by hand: for each key with an order a pair
/// of values and the stricter one, and what holds when nothing is written (see
/// `docs/policy-contract.md`). The
/// key table comes from the schemas, so an order that is turned there fails here.
@Suite struct PolicyOrderTests {
    typealias Order = ConfigKeyInfo.Order

    private struct Case {
        var key: String
        var first: JSONValue
        /// Nil: the second policy does not write the key.
        var second: JSONValue?
        /// Nil: the two have no order.
        var stricter: JSONValue?
    }

    private static let orders: [String: Order] = Dictionary(
        uniqueKeysWithValues: KeyVectors.keys().compactMap { key in
            key.policyClass == .policy ? key.order.map { (key.path, $0) } : nil
        })

    private static func file() throws -> (cases: [Case], unwritten: [String: JSONValue]) {
        let data = try Data(
            contentsOf: PolicyVectors.folder.appendingPathComponent("orders.json"))
        let members = try #require(try VectorJSON.read(data).members)
        let cases = try #require(members["cases"]?.elements).map { item in
            let values = try #require(item.members)
            let stricter = try #require(values["stricter"])
            return Case(
                key: try #require(values["key"]?.text), first: try #require(values["first"]),
                second: values["second"], stricter: written(stricter))
        }
        return (cases, try #require(members["unwritten"]?.members))
    }

    /// The stricter of two values by the rules of the contract. Nil: they have no order.
    private static func stricter(
        _ a: JSONValue?, _ b: JSONValue?, _ order: Order, unwritten: JSONValue, key: String
    ) -> JSONValue? {
        let held = written(unwritten)
        // Not written, the size of the machine is that of the VM profile, which nobody knows here.
        if a == nil || b == nil, key.hasPrefix("run.vm.") { return .none }
        guard let a = a ?? held else { return b ?? held }
        guard let b = b ?? held else { return .some(a) }
        if a == b { return .some(a) }
        switch order {
        case .none: return .none
        case .lower, .higher:
            guard let x = number(a), let y = number(b) else { return .none }
            return .some((x < y) == (order == .lower) ? a : b)
        case .more:
            guard let x = a.elements, let y = b.elements else { return .none }
            return .some(.array(x + y.filter { !x.contains($0) }))
        case .fewer:
            guard let x = a.elements, let y = b.elements else { return .none }
            return .some(.array(x.filter(y.contains)))
        case .chains(let chains):
            for chain in chains {
                if let x = chain.firstIndex(of: a), let y = chain.firstIndex(of: b) {
                    return .some(x < y ? a : b)
                }
            }
            return .none
        }
    }

    /// The value, or nothing for null. `nil` alone would be null: `JSONValue` reads it so.
    private static func written(_ value: JSONValue) -> JSONValue? {
        value == JSONValue.null ? Optional<JSONValue>.none : .some(value)
    }

    private static func number(_ value: JSONValue) -> Double? {
        if case .number(let number) = value { return number }
        guard let parts = value.text?.split(separator: " "), parts.count == 2,
            let amount = Double(parts[0]),
            let unit = ["GB": 1024.0, "MB": 1][String(parts[1])]
        else { return .none }
        return amount * unit
    }

    /// The keys with a case the order `orders` gives answers another way than the hand did.
    private static func faults(_ orders: [String: Order]) throws -> [String] {
        let file = try file()
        return try file.cases.compactMap { item in
            let order = try #require(orders[item.key], "\(item.key)")
            let given = stricter(
                item.first, item.second, order, unwritten: file.unwritten[item.key] ?? .null,
                key: item.key)
            // Lists are compared as sets: the contract gives them no order.
            func form(_ value: JSONValue?) -> String {
                value.map {
                    "\($0.elements.map { "\(Set($0.compactMap(\.text)).sorted())" } ?? "\($0)")"
                }
                    ?? "no order"
            }
            return form(given) == form(item.stricter)
                ? nil : "\(item.key): \(form(given)), by hand \(form(item.stricter))"
        }
    }

    @Test func theOrdersGiveTheAnswersWrittenByHand() throws {
        let faults = try Self.faults(Self.orders)
        #expect(faults.isEmpty, "\(faults.joined(separator: "\n"))")
        let ordered = Set(Self.orders.filter { $0.value != Order.none }.keys)
        let file = try Self.file()
        #expect(Set(file.unwritten.keys) == ordered)
        #expect(
            Set(file.cases.filter { $0.second != nil && $0.stricter != nil }.map(\.key)) == ordered)
    }

    /// Turn the order of any one key and an answer of that key no longer fits.
    @Test func aTurnedOrderIsFound() throws {
        for (key, order) in Self.orders where order != Order.none {
            var turned = Self.orders
            turned[key] =
                switch order {
                case .lower: .higher
                case .higher: .lower
                case .more: .fewer
                case .fewer: .more
                case .chains(let chains): .chains(chains.map { $0.reversed() })
                case .none: Order.none
                }
            #expect(try Self.faults(turned).contains { $0.hasPrefix(key + ":") }, "\(key)")
            turned[key] = Order.none
            #expect(try Self.faults(turned).contains { $0.hasPrefix(key + ":") }, "\(key)")
        }
    }

    /// What holds when nothing is written is the built-in value. These keys have none in the tree of
    /// the defaults; the code that reads each one was looked up when the file was written.
    @Test func whatHoldsWhenNothingIsWritten() throws {
        let read: Set = [
            "agents.*.enabled", "failClosed", "mcp.servers.*.way", "run.changes.protected",
            "run.security.exclude",
        ]
        // Null in the file: no limit, every server, or a size that the VM profile of the Mac gives.
        let open: Set = [
            "run.agent.mcp.allow", "run.agent.modelGateway.ceiling", "run.maxMinutes",
            "run.maxModelCalls", "run.vm.cpus", "run.vm.memory",
        ]
        let defaults = V1Defaults.tree(physicalMemory: 16 << 30)
        for (key, value) in try Self.file().unwritten {
            let steps = key.split(separator: ".").map(String.init)
            let node = defaults.node(at: KeyPath(steps.map { .key($0) }))
            #expect((node == nil) == (read.contains(key) || open.contains(key)), "\(key)")
            #expect((value == .null) == open.contains(key), "\(key)")
            guard let node else { continue }
            #expect(try VectorJSON.value(node) == value, "\(key)")
        }
    }
}
