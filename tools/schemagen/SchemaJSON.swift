import Foundation

/// A JSON value read from a schema file with Foundation's `JSONSerialization`.
///
/// Integers and other numbers are kept apart, so `minimum: 1` and a default of `200` print back
/// as integers. Object members live in a dictionary; every consumer sorts the keys, which keeps
/// the generated output deterministic even though `JSONSerialization` loses the file's order.
indirect enum SchemaJSON: Equatable, Hashable {
    case null
    case bool(Bool)
    case integer(Int)
    case number(Double)
    case string(String)
    case array([SchemaJSON])
    case object([String: SchemaJSON])

    /// Converts the output of `JSONSerialization.jsonObject(with:)`.
    static func from(foundation value: Any) throws(SchemaError) -> SchemaJSON {
        switch value {
        case is NSNull:
            return .null
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
            if CFNumberIsFloatType(number) {
                let double = number.doubleValue
                if double.rounded() == double, let integer = Int(exactly: double) {
                    return .integer(integer)
                }
                return .number(double)
            }
            return .integer(number.intValue)
        case let string as String:
            return .string(string)
        case let array as [Any]:
            var result: [SchemaJSON] = []
            for element in array {
                result.append(try from(foundation: element))
            }
            return .array(result)
        case let object as [String: Any]:
            var result: [String: SchemaJSON] = [:]
            for (key, element) in object {
                result[key] = try from(foundation: element)
            }
            return .object(result)
        default:
            throw SchemaError("unsupported JSON value of type \(type(of: value))")
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var objectValue: [String: SchemaJSON]? {
        if case .object(let value) = self { return value }
        return nil
    }

    var arrayValue: [SchemaJSON]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var isNumber: Bool {
        switch self {
        case .integer, .number: return true
        default: return false
        }
    }
}

/// An error of the generator. The message names the schema file and JSON pointer it concerns.
struct SchemaError: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}
