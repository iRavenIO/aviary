/// The three facts a policy merge needs about each key of class `policy`:
/// where it applies, whether it is a key of the run or of the agent, and which of two values is
/// the stricter one. A key without them stops the generator, so none can be added without them.
enum PolicyFacts {
    static let places = ["mac", "cluster", "both"]
    static let parts = ["run", "agent"]

    /// The arguments of a `ConfigKeyInfo` for `node`; none for a key no policy may name.
    static func fields(of node: SchemaNode, path: String) throws(SchemaError) -> [String] {
        let given = node.annotations
        guard given.policyClass == "policy" else {
            if given.applies != nil || given.part != nil || given.order != nil
                || given.orderWhy != nil
            {
                throw SchemaError(
                    "\(path): `x-aviary-applies`, `-part` and `-order` belong on a key of class "
                        + "policy")
            }
            return []
        }
        guard let applies = given.applies, places.contains(applies) else {
            throw SchemaError(
                "\(path): a key of class policy needs `x-aviary-applies`: mac, cluster or both")
        }
        guard let part = given.part, parts.contains(part) else {
            throw SchemaError("\(path): a key of class policy needs `x-aviary-part`: run or agent")
        }
        guard let order = given.order else {
            throw SchemaError("\(path): a key of class policy needs `x-aviary-order`, or none")
        }
        guard let why = given.orderWhy, !why.isEmpty, why.count <= 72 else {
            throw SchemaError(
                "\(path): `x-aviary-order` needs `x-aviary-order-why`, at most 72 characters")
        }
        return [
            "applies: .\(applies)", "part: .\(part)",
            "order: \(try literal(order, of: node, path: path))",
            "orderReason: \(SwiftNaming.stringLiteral(why))",
        ]
    }

    private static func literal(
        _ order: SchemaJSON, of node: SchemaNode, path: String
    ) throws(SchemaError) -> String {
        if let word = order.stringValue {
            let isNumber =
                node.type == .integer || node.type == .number
                || node.reference?.hasSuffix("/size") == true
            switch word {
            case "none": return "ConfigKeyInfo.Order.none"
            case "lower" where isNumber, "higher" where isNumber: return ".\(word)"
            case "more" where node.type == .array, "fewer" where node.type == .array:
                return ".\(word)"
            default: throw SchemaError("\(path): `x-aviary-order` \(word) does not fit the key")
            }
        }
        guard let chains = order.arrayValue, !chains.isEmpty else {
            throw SchemaError("\(path): `x-aviary-order` is a word or a list of chains")
        }
        var out: [String] = []
        for chain in chains {
            guard let values = chain.arrayValue, values.count > 1 else {
                throw SchemaError("\(path): a chain of `x-aviary-order` has two values or more")
            }
            for value in values {
                let known: Bool
                if case .bool = value {
                    known = node.type == .boolean
                } else {
                    known = node.enumValues?.contains(value) == true
                }
                guard known, values.filter({ $0 == value }).count == 1 else {
                    throw SchemaError(
                        "\(path): `x-aviary-order` names a value the key does not have, or one "
                            + "twice in a chain")
                }
            }
            out.append("[" + values.map(SwiftWriter.inline).joined(separator: ", ") + "]")
        }
        return ".chains([" + out.joined(separator: ", ") + "])"
    }
}
