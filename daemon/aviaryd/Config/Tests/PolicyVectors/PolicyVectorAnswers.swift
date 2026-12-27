import AviaryKit
import CryptoKit
import Foundation

@testable import AviaryConfig

/// What the product answers for a vector. Every function reads only what the case holds, so a
/// program in another language can do the same from the file alone.
enum PolicyAnswers {
    // MARK: A document

    /// The bytes of the file a case describes.
    static func bytes(_ input: [String: JSONValue]) throws -> Data {
        if let encoded = input["base64"]?.text {
            guard let data = Data(base64Encoded: encoded) else {
                throw VectorJSON.BadCase(description: "bad base64")
            }
            return data
        }
        guard let text = input["text"]?.text else {
            throw VectorJSON.BadCase(description: "a document has no text")
        }
        var data = Data(text.utf8)
        // `fill_to`: the file goes on with `#` up to this many bytes.
        if case .number(let size)? = input["fill_to"] {
            data.append(Data(repeating: UInt8(ascii: "#"), count: Int(size) - data.count))
        }
        return data
    }

    static func document(_ input: [String: JSONValue]) throws -> JSONValue {
        let data = try bytes(input)
        let path = "/vector/policy.yaml"
        let source = PolicySource(personPath: path, fileSystem: PolicySourceTests.FakeFileSystem())
        switch source.read(path, source: .person, notices: [], given: .contents(data)) {
        case .active(let active):
            var answer: [String: JSONValue] = [
                "valid": .bool(true), "sha384": .string(active.sha384),
                "policy": try policy(active.document),
            ]
            // Without a warning the member is not there.
            if !active.notices.isEmpty {
                answer["warnings"] = VectorJSON.strings(Set(active.notices.map(\.keyPath)).sorted())
            }
            return .object(answer)
        case .invalid(_, let found, _):
            return .object([
                "valid": .bool(false), "step": .string(step(data, path)),
                "keys": VectorJSON.strings(Set(found.map(\.keyPath)).sorted()),
            ])
        case .none, .refused: throw VectorJSON.BadCase(description: "no policy was read")
        }
    }

    /// The step that refused the file: `yaml`, `schema` or `meaning`.
    private static func step(_ data: Data, _ path: String) -> String {
        guard let document = YAMLPass.run(data, fileURL: URL(fileURLWithPath: path)).document else {
            return "yaml"
        }
        return SchemaPass.check(document, expectedKind: .policy).isEmpty ? "meaning" : "schema"
    }

    static func policy(_ document: PolicyDocument) throws -> JSONValue {
        .object([
            "id": .string(document.id), "version": .number(Double(document.version)),
            "force": try VectorJSON.value(document.force),
            "defaults": try VectorJSON.value(document.defaults),
            "allow": .array(
                try document.allow.map { rule in
                    var members: [String: JSONValue] = ["key": .string(rule.key)]
                    switch rule.form {
                    case .values(let values):
                        members["values"] = .array(try values.map { try VectorJSON.value($0) })
                    case .range(let min, let max):
                        if let min { members["min"] = .number(min) }
                        if let max { members["max"] = .number(max) }
                    case .patterns(let patterns):
                        members["patterns"] = VectorJSON.strings(patterns)
                    }
                    return .object(members)
                }),
        ])
    }

    /// The policy of a case: the text of a valid file, or nothing.
    static func policy(_ input: [String: JSONValue]) throws -> PolicyDocument? {
        guard let text = input["policy"]?.text else { return nil }
        let path = "/vector/policy.yaml"
        let state = PolicySource(personPath: path, fileSystem: PolicySourceTests.FakeFileSystem())
            .read(path, source: .person, notices: [], given: .contents(Data(text.utf8)))
        guard let document = state.document else {
            throw VectorJSON.BadCase(description: "the policy of the case is not valid: \(state)")
        }
        return document
    }

    // MARK: The fold

    static func fold(_ input: [String: JSONValue]) throws -> JSONValue {
        let levels = try (input["levels"]?.elements ?? []).map { item -> LevelInput in
            guard let name = item.members?["level"]?.text, let level = ConfigLevel(rawValue: name),
                let tree = item.members?["tree"]
            else { throw VectorJSON.BadCase(description: "a level has no name or tree") }
            return LevelInput(level: level, tree: VectorJSON.node(tree))
        }
        let result = PrecedenceFold.fold(
            levels, agentRuleIDs: Set((input["agent_rule_ids"]?.elements ?? []).compactMap(\.text)),
            builtInExcludes: (input["built_in_excludes"]?.elements ?? []).compactMap(\.text),
            policy: try policy(input))
        var sources: [String: JSONValue] = [:]
        var locked: [String] = []
        for (path, record) in result.origins.all {
            sources[path.description] = .string(record.origin.level.rawValue)
            if record.origin.locked { locked.append(path.description) }
        }
        return .object([
            "tree": try VectorJSON.value(result.tree), "sources": .object(sources),
            "locked": VectorJSON.strings(locked.sorted()),
            "refused": .array(
                result.refused.map {
                    .object([
                        "level": .string($0.level.rawValue), "key": .string($0.path.description),
                        "by_policy": .bool($0.byPolicy),
                    ])
                }),
            "dropped": VectorJSON.strings(result.droppedAllowRules.map(\.id)),
            "not_disabled": VectorJSON.strings(result.ignoredDisables.map(\.id)),
        ])
    }

    // MARK: Locks

    static func lock(_ input: [String: JSONValue]) throws -> JSONValue {
        let keys = try key(input).components.compactMap { component -> String? in
            if case .key(let key) = component { return key }
            return nil
        }
        guard let facts = ConfigKeyRows.facts(keys: keys, under: try policy(input)) else {
            return .null
        }
        var out: [String: JSONValue] = [
            "id": .string(facts.policyId), "version": .number(Double(facts.policyVersion ?? 0)),
            "locked": .bool(facts.locked),
        ]
        if let words = facts.allowed?.choices { out["choices"] = VectorJSON.strings(words) }
        if let low = facts.allowed?.minimum { out["minimum"] = .number(Double(low)) }
        if let high = facts.allowed?.maximum { out["maximum"] = .number(Double(high)) }
        return .object(out)
    }

    private static func key(_ input: [String: JSONValue]) throws -> KeyPath {
        try KeyPath(parsing: input["key"]?.text ?? "")
    }

    // MARK: The gate

    static func gate(_ input: [String: JSONValue]) throws -> JSONValue {
        let policy = try policy(input)
        func words(_ name: String) -> [String] {
            (input[name]?.elements ?? []).compactMap(\.text)
        }
        let effective = input["effective"].map(VectorJSON.record)
        let value = input["value"].map { VectorJSON.node($0) }
        switch input["ask"]?.text {
        case "set":
            return try verdict { try PolicyGate.checkSet(key(input), to: value, under: policy) }
        case "file":
            guard let value else { throw VectorJSON.BadCase(description: "no value") }
            return try verdict { try PolicyGate.checkFile(value, under: policy) }
        case "add_rule":
            return try verdict {
                try PolicyGate.checkAddNetworkRule(host: input["host"]?.text ?? "", under: policy)
            }
        case "remove_rule":
            return try verdict {
                try PolicyGate.checkRemoveNetworkRule(id: input["id"]?.text ?? "", under: policy)
            }
        case "add_entry":
            guard let value else { throw VectorJSON.BadCase(description: "no value") }
            return try verdict {
                try PolicyGate.checkAddEntry(value, toList: key(input), under: policy)
            }
        case "write_file":
            return try verdict {
                try PolicyGate.checkWriteTarget(
                    input["target"]?.text ?? "", policyPaths: words("policy_paths"))
            }
        case "feature":
            guard let feature = PolicyFeature(rawValue: input["feature"]?.text ?? "") else {
                throw VectorJSON.BadCase(description: "no such feature")
            }
            return .bool(
                FeatureSwitches(effective: effective ?? .null, policy: policy).isOn(feature))
        case "access_kind":
            guard let kind = AccessRequestKind(rawValue: input["kind"]?.text ?? "") else {
                throw VectorJSON.BadCase(description: "no such kind")
            }
            return .bool(PolicyGate.allowsAccessKind(kind, effective: effective, under: policy))
        case "access_answers":
            let allowed = PolicyGate.allowedAnswers(effective: effective, under: policy)
            return VectorJSON.strings((allowed ?? AccessAnswer.allCases).map(\.rawValue).sorted())
        case "refused_arguments":
            return VectorJSON.strings(policy?.refusedRunArguments(words("arguments")) ?? [])
        case "offered":
            return VectorJSON.strings(
                PolicyDocument.narrow(words("values"), at: try key(input), under: policy))
        default: throw VectorJSON.BadCase(description: "no such question")
        }
    }

    /// Allowed, or the key of the refusal. The key is the only place of a refusal that a
    /// program reads; it stands before the last sentence of the text.
    private static func verdict(_ check: () throws -> Void) throws -> JSONValue {
        do {
            try check()
            return .object(["allowed": .bool(true)])
        } catch let error as AviaryError {
            var out: [String: JSONValue] = ["allowed": .bool(false)]
            if let end = error.message.range(of: ". Nothing was changed; "),
                let start = error.message[..<end.lowerBound].range(of: ": ", options: .backwards)
            {
                out["key"] = .string(String(error.message[start.upperBound..<end.lowerBound]))
            }
            return .object(out)
        }
    }

    // MARK: Patterns

    static func pattern(_ input: [String: JSONValue]) throws -> JSONValue {
        guard let pattern = input["pattern"]?.text, let subject = input["entry"]?.text else {
            throw VectorJSON.BadCase(description: "no pattern or entry")
        }
        return .bool(
            PolicyPatterns.matches(subject, pattern: pattern, hosts: input["hosts"] == .bool(true)))
    }
}
