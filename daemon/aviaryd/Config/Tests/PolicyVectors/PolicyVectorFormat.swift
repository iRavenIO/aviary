import AviaryKit
import Foundation

@testable import AviaryConfig

/// The JSON of the policy vectors: reading what a case gives, and writing the files.
enum VectorJSON {
    struct BadCase: Error, CustomStringConvertible {
        var description: String
    }

    /// The tree of a text in YAML or JSON, read by the product's own first pass.
    static func node(_ text: String) throws -> ConfigNode {
        switch YAMLPass.run(Data(text.utf8), fileURL: URL(fileURLWithPath: "/vector.yaml")) {
        case .document(let document): return document.root
        case .invalid(let found):
            throw BadCase(description: found.map(\.problem).joined(separator: "; ") + ": " + text)
        }
    }

    /// A value written by hand in the generator.
    static func value(_ text: String) throws -> JSONValue { try value(node(text)) }

    static func value(_ node: ConfigNode) throws -> JSONValue {
        switch node.value {
        case .null: return .null
        case .bool(let flag): return .bool(flag)
        case .int(let number): return .number(Double(number))
        case .float(let number): return .number(number)
        case .string(let text): return .string(text)
        case .sequence(let items): return .array(try items.map { try value($0) })
        case .mapping(let entries):
            var members: [String: JSONValue] = [:]
            for entry in entries { members[entry.key] = try value(entry.value) }
            return .object(members)
        }
    }

    /// The value of a file of JSON. Null is a value here.
    static func read(_ data: Data) throws -> JSONValue {
        try read(JSONSerialization.jsonObject(with: data))
    }

    private static func read(_ any: Any) throws -> JSONValue {
        switch any {
        case is NSNull: return .null
        case let text as String: return .string(text)
        case let number as NSNumber:
            return CFGetTypeID(number) == CFBooleanGetTypeID()
                ? .bool(number.boolValue) : .number(number.doubleValue)
        case let items as [Any]: return .array(try items.map { try read($0) })
        case let members as [String: Any]: return .object(try members.mapValues { try read($0) })
        default: throw BadCase(description: "no JSON value: \(type(of: any))")
        }
    }

    /// The tree a JSON value stands for. A whole number is an integer.
    static func node(_ value: JSONValue) -> ConfigNode {
        let mark = SourceMark(file: "/vector.json", line: 1, column: 1)
        switch value {
        case .null: return ConfigNode(.null, mark: mark)
        case .bool(let flag): return ConfigNode(.bool(flag), mark: mark)
        case .number(let number):
            return ConfigNode(Int(exactly: number).map { .int($0) } ?? .float(number), mark: mark)
        case .string(let text): return ConfigNode(.string(text), mark: mark)
        case .array(let items): return ConfigNode(.sequence(items.map(node)), mark: mark)
        case .object(let members):
            return ConfigNode(
                .mapping(
                    members.sorted { $0.key < $1.key }.map {
                        ConfigNode.Entry(key: $0.key, keyMark: mark, value: node($0.value))
                    }), mark: mark)
        }
    }

    static func record(_ value: JSONValue) -> RecordJSON {
        switch value {
        case .null: return .null
        case .bool(let flag): return .bool(flag)
        case .number(let number):
            return Int64(exactly: number).map { .int($0) } ?? .double(number)
        case .string(let text): return .string(text)
        case .array(let items): return .array(items.map(record))
        case .object(let members): return .object(members.mapValues(record))
        }
    }

    static func strings(_ items: [String]) -> JSONValue { .array(items.map { .string($0) }) }

    /// One member a line, and one case a line.
    static func file(_ members: [String: JSONValue]) throws -> Data {
        let lines = try members.sorted { $0.key < $1.key }.map { name, member in
            let head = " " + (try CanonicalJSON.string(.string(name))) + ": "
            guard case .array(let items) = member, !items.isEmpty else {
                return head + (try CanonicalJSON.string(member))
            }
            let rows = try items.map { "  " + (try CanonicalJSON.string($0)) }
            return head + "[\n" + rows.joined(separator: ",\n") + "\n ]"
        }
        return Data(("{\n" + lines.joined(separator: ",\n") + "\n}\n").utf8)
    }
}

extension JSONValue {
    var members: [String: JSONValue]? {
        if case .object(let members) = self { return members }
        return nil
    }
    var elements: [JSONValue]? {
        if case .array(let items) = self { return items }
        return nil
    }
    var text: String? {
        if case .string(let text) = self { return text }
        return nil
    }
}

/// One vector: what goes in and the answer that must come out. The answer is written by hand in
/// the generator, from `docs/policy-contract.md`, and never taken from the code.
struct PolicyVector {
    var name: String
    var what: String
    var input: [String: JSONValue]
    var answer: JSONValue

    var json: JSONValue {
        var members = input
        members["name"] = .string(name)
        members["what"] = .string(what)
        members["answer"] = answer
        return .object(members)
    }

    init(_ name: String, _ what: String, _ input: [String: JSONValue], answer: JSONValue) {
        self.name = name
        self.what = what
        self.input = input
        self.answer = answer
    }

    /// A vector as a file holds it.
    init(_ json: JSONValue) throws {
        guard var members = json.members, let name = members.removeValue(forKey: "name")?.text,
            let what = members.removeValue(forKey: "what")?.text,
            let answer = members.removeValue(forKey: "answer")
        else { throw VectorJSON.BadCase(description: "a case has no name, what or answer") }
        self.init(name, what, members, answer: answer)
    }
}
