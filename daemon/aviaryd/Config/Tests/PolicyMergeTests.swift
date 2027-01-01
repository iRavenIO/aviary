import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// Several policies for one run: the shared cases of `tests/fixtures/policy-vectors/merge/`.
@Suite struct PolicyMergeTests {
    private static func layer(_ source: String, _ text: String?, sent: Bool = false) -> PolicyLayer
    {
        guard let text else { return PolicyLayer(source: source, content: .none, sent: sent) }
        let path = "/vector/\(source).yaml"
        let state = PolicySource(personPath: path, fileSystem: PolicySourceTests.FakeFileSystem())
            .read(path, source: .person, notices: [], given: .contents(Data(text.utf8)))
        return PolicyLayer(source: source, state: state, sent: sent)
    }

    private static func document(_ id: String, _ version: Int, _ body: String) -> String {
        "schema: 1\nkind: Policy\nid: \(id)\nversion: \(version)\n\(body)\n"
    }

    private static func answer(_ layers: [PolicyLayer]) throws -> JSONValue {
        do {
            let merged = try PolicyMerge.merge(layers)
            var out: [String: JSONValue] = [
                "force": .object([:]), "defaults": .object([:]), "allow": .array([]),
            ]
            if let document = merged.document,
                case .object(let policy) = try PolicyAnswers.policy(document)
            {
                for key in ["force", "defaults", "allow"] { out[key] = policy[key] }
            }
            out["warnings"] = VectorJSON.strings(merged.warnings.map(\.keyPath).sorted())
            return .object(out)
        } catch let refusal as PolicyMergeRefusal {
            guard case .conflicts(let conflicts) = refusal else { throw refusal }
            for conflict in conflicts {
                for part in [conflict.first.source, conflict.second.source, conflict.key] {
                    #expect(refusal.message.contains(part) || part.isEmpty)
                }
            }
            return .object([
                "refused": .array(
                    conflicts.sorted { $0.key < $1.key }.map { conflict in
                        .object([
                            "key": .string(conflict.key),
                            "between": VectorJSON.strings(
                                [conflict.first.source, conflict.second.source]),
                        ])
                    })
            ])
        }
    }

    @Test func everyVectorGivesItsAnswer() throws {
        let file = PolicyVectors.folder.appendingPathComponent("merge/merge.json")
        guard case .object(let root) = try VectorJSON.read(try Data(contentsOf: file)),
            case .array(let cases)? = root["cases"]
        else {
            Issue.record("merge.json has no cases")
            return
        }
        #expect(cases.count == 62)
        var passed = 0
        for case .object(let item) in cases {
            let name = item["name"]?.text ?? "?"
            guard case .array(let written)? = item["layers"], let expected = item["answer"] else {
                Issue.record("\(name): no layers or answer")
                continue
            }
            let layers = written.compactMap { entry -> PolicyLayer? in
                guard case .object(let layer) = entry, let source = layer["source"]?.text else {
                    return nil
                }
                return Self.layer(source, layer["policy"]?.text, sent: layer["sent"] == true)
            }
            #expect(layers.count == written.count, "\(name)")
            #expect(!layers.contains { $0.content == .unreadable }, "\(name): a policy not read")
            let found = try Self.answer(layers)
            #expect(found == expected, "\(name)")
            if found == expected { passed += 1 }
            // Where a case has a tree, it is what a fold of the merged policy gives with no level.
            if let tree = item["tree"] {
                let document = try PolicyMerge.merge(layers).document
                let folded = PrecedenceFold.fold([], builtInExcludes: [], policy: document)
                let json = try EffectiveConfig.canonicalJSON(of: folded.tree)
                #expect(try VectorJSON.read(json) == tree, "\(name)")
            }
            // Whether the policies hold together does not hang on the order of the layers.
            let turned = try Self.answer(layers.reversed())
            #expect(Self.refused(turned) == Self.refused(found), "\(name), the other way round")
        }
        print("policy merge vectors: \(passed) of \(cases.count) passed")
    }

    @Test func aConflictClosesTheKeyWhereTheCallerAsksForIt() throws {
        let file = PolicyVectors.folder.appendingPathComponent("merge/merge.json")
        guard case .object(let root) = try VectorJSON.read(try Data(contentsOf: file)),
            case .array(let cases)? = root["closing"]
        else {
            Issue.record("merge.json has no cases")
            return
        }
        #expect(cases.count == 11)
        for case .object(let item) in cases {
            let name = item["name"]?.text ?? "?"
            guard case .array(let written)? = item["layers"], let expected = item["answer"] else {
                Issue.record("\(name): no layers or answer")
                continue
            }
            let layers = written.compactMap { entry -> PolicyLayer? in
                guard case .object(let layer) = entry, let source = layer["source"]?.text else {
                    return nil
                }
                return Self.layer(source, layer["policy"]?.text)
            }
            for turned in Self.orders(of: layers) {
                #expect(try Self.closed(turned) == expected, "\(name)")
            }
            let strict = (try? PolicyMerge.merge(layers)) == nil
            #expect(strict == (name != "one-says-it"), "\(name), without the option")
        }
    }

    private static func closed(_ layers: [PolicyLayer]) throws -> JSONValue {
        do {
            let merged = try PolicyMerge.merge(layers, closesKeys: true)
            let document = try #require(merged.document)
            guard case .object(let policy) = try PolicyAnswers.policy(document) else {
                return .null
            }
            for key in merged.closed { #expect(key.first.source != key.second.source) }
            return .object([
                "closed": VectorJSON.strings(merged.closed.map(\.key)),
                "force": policy["force"] ?? .null,
            ])
        } catch let refusal as PolicyMergeRefusal {
            guard case .conflicts(let conflicts) = refusal else { throw refusal }
            return .object([
                "refused": .array(conflicts.map { .object(["key": .string($0.key)]) })
            ])
        }
    }

    private static func orders(of layers: [PolicyLayer]) -> [[PolicyLayer]] {
        guard layers.count > 1 else { return [layers] }
        return layers.indices.flatMap { i in
            var rest = layers
            let first = rest.remove(at: i)
            return orders(of: rest).map { [first] + $0 }
        }
    }

    private static func refused(_ answer: JSONValue) -> Bool {
        if case .object(let members) = answer { return members["refused"] != nil }
        return false
    }

    private static func refusal(_ layers: [PolicyLayer]) -> PolicyMergeRefusal? {
        do {
            _ = try PolicyMerge.merge(layers)
            return nil
        } catch { return error }
    }

    @Test func aLayerThatCouldNotBeReadRefuses() {
        let good = Self.layer("cluster", Self.document("a", 1, ""))
        let broken = Self.layer("user", "schema: 1\nkind: Policy\n")
        #expect(broken.content == .unreadable)
        #expect(Self.refusal([good, broken]) == .unreadable(source: "user"))
        #expect(Self.refusal([broken]) == .unreadable(source: "user"))
    }

    @Test func oneIdAndVersionWithOtherBytesRefuses() {
        let found = Self.refusal([
            Self.layer("cluster", Self.document("a", 1, "force: {run: {vm: {cpus: 2}}}")),
            Self.layer("mac", Self.document("a", 1, "force: {run: {vm: {cpus: 4}}}"), sent: true),
        ])
        guard case .conflicts(let conflicts)? = found else {
            Issue.record("merged")
            return
        }
        #expect(conflicts.map(\.key) == [""])
    }

    @Test func aSentDocumentWithAHigherVersionDisplacesNothing() throws {
        let merged = try PolicyMerge.merge([
            Self.layer("cluster", Self.document("a", 1, "force: {run: {vm: {cpus: 2}}}")),
            Self.layer("mac", Self.document("a", 9, "force: {run: {vm: {cpus: 64}}}"), sent: true),
        ])
        #expect(merged.layers.map(\.source) == ["cluster", "mac"])
        #expect(
            merged.document?.force.node(at: KeyPath(keys: "run", "vm", "cpus"))?.wholeNumber == 2)
    }

    @Test func aForcedValueOutsideAnothersLimitRefuses() {
        let found = Self.refusal([
            Self.layer("cluster", Self.document("a", 1, "allow: {run.vm.cpus: {max: 4}}")),
            Self.layer("user", Self.document("b", 1, "force: {run: {vm: {cpus: 8}}}")),
        ])
        guard case .conflicts(let conflicts)? = found else {
            Issue.record("merged")
            return
        }
        #expect(conflicts.map(\.key) == ["run.vm.cpus"])
    }

    @Test func twoLimitsWithNothingInCommonRefuse() {
        let found = Self.refusal([
            Self.layer("cluster", Self.document("a", 1, "allow: {run.vm.cpus: {max: 2}}")),
            Self.layer("user", Self.document("b", 1, "allow: {run.vm.cpus: {min: 4}}")),
        ])
        guard case .conflicts(let conflicts)? = found else {
            Issue.record("merged")
            return
        }
        #expect(conflicts.map(\.key) == ["allow[\"run.vm.cpus\"]"])
    }

    @Test func theGateHoldsToTheMergedPolicy() throws {
        let merged = try PolicyMerge.merge([
            Self.layer(
                "cluster", Self.document("a", 1, "force: {run: {network: {mode: blocked}}}")),
            Self.layer("user", Self.document("b", 1, "allow: {run.vm.cpus: {max: 4}}")),
        ])
        #expect(merged.document?.label == "the merged policy of a, b")
        #expect(throws: AviaryError.self) {
            try PolicyGate.checkAddNetworkRule(host: "example.com", under: merged.document)
        }
        #expect(throws: AviaryError.self) {
            try PolicyGate.checkSet(
                KeyPath(keys: "run", "vm", "cpus"), to: .int(8), under: merged.document)
        }
    }
}
