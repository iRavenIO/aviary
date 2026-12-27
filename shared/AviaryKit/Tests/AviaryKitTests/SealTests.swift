import CryptoKit
import Foundation
import Testing

@testable import AviaryKit

/// L4-A: seal format and policies.
@Suite struct SealTests {
    let mlDsa = MLDSA87SealSigner(try! MLDSA87.PrivateKey())
    let p384 = P384SealSigner(P384.Signing.PrivateKey())
    let head = "sha384:" + String(repeating: "ab", count: 48)

    var keys: [SealVerifyingKey] { [mlDsa.verifyingKey, p384.verifyingKey] }

    func body(head: String? = nil, seq: Int64 = 7) -> SealBody {
        SealBody(
            deviceId: "dev-1", scope: .run, runId: "run-1", head: head ?? self.head, seq: seq,
            ts: 1_700_000_000_000_000)
    }

    func object(_ data: Data) throws -> [String: JSONValue] {
        guard case .object(let members) = try CanonicalJSON.parseStrict(data) else {
            throw SealError.malformed("test")
        }
        return members
    }

    func encode(_ members: [String: JSONValue]) throws -> Data {
        try CanonicalJSON.encodeStrict(.object(members))
    }

    @Test func formatMatchesTheRuling() throws {
        let seal = try Seal.make(body(), signers: [mlDsa, p384])
        let members = try object(seal)
        #expect(
            Set(members.keys)
                == [
                    "schema", "device_id", "scope", "run_id", "head", "seq", "ts", "policy",
                    "signatures",
                ])
        #expect(members["schema"] == .string("aviary-seal/v1"))
        #expect(members["policy"] == .string("hybrid"))
        guard case .array(let sigs)? = members["signatures"],
            case .object(let first) = sigs[0], case .string(let text)? = first["sig"]
        else {
            Issue.record("no signatures")
            return
        }
        #expect(first["alg"] == .string("ml-dsa-87"))
        #expect(first["key_id"] == .string(Seal.keyId(ofRaw: mlDsa.verifyingKey.rawRepresentation)))
        #expect(Data(base64Encoded: text)?.count == 4627)
        #expect(try CanonicalJSON.encodeStrict(CanonicalJSON.parseStrict(seal)) == seal)
        // The signed message is the domain text and the seal without its signatures.
        var unsigned = members
        unsigned["signatures"] = nil
        #expect(try Seal.message(for: body()) == Seal.domain + encode(unsigned))
    }

    @Test func installScopeHasNoRunId() throws {
        let install = SealBody(
            deviceId: "d", scope: .install, runId: nil, head: head, seq: 1, ts: 1)
        let seal = try Seal.make(install, signers: [mlDsa, p384])
        #expect(try object(seal)["run_id"] == nil)
        #expect(try Seal.verify(seal, policy: .hybrid, keys: keys) == install)
        let bad = SealBody(deviceId: "d", scope: .install, runId: "r", head: head, seq: 1, ts: 1)
        #expect(throws: SealError.self) { try Seal.make(bad, signers: [mlDsa]) }
    }

    @Test func hybridPassesWithBoth() throws {
        let seal = try Seal.make(body(), signers: [mlDsa, p384])
        #expect(try Seal.verify(seal, policy: .hybrid, keys: keys) == body())
        #expect(try Seal.verify(seal, policy: .pq, keys: keys) == body())
    }

    // Security negative: hybrid must not accept a post-quantum signature alone.
    @Test func hybridFailsWithMLDSAAlone() throws {
        let seal = try Seal.make(body(), signers: [mlDsa])
        #expect(throws: SealError.policyNotMet(.hybrid)) {
            try Seal.verify(seal, policy: .hybrid, keys: keys)
        }
    }

    @Test func pqPassesWithMLDSAAlone() throws {
        let seal = try Seal.make(body(), signers: [mlDsa])
        #expect(try Seal.verify(seal, policy: .pq, keys: keys) == body())
    }

    // Security negative: a classical signature alone fails both policies.
    @Test func classicalAloneFailsBoth() throws {
        let seal = try Seal.make(body(), signers: [p384])
        for policy in SealPolicy.allCases {
            #expect(throws: SealError.policyNotMet(policy)) {
                try Seal.verify(seal, policy: policy, keys: keys)
            }
        }
    }

    // Security negative: the seal's own policy member does not lower the verifier's policy.
    @Test func sealPolicyMemberCannotLowerTheVerifier() throws {
        let pqBody = SealBody(
            deviceId: "dev-1", scope: .run, runId: "run-1", head: head, seq: 7, ts: 1,
            policy: .pq)
        let seal = try Seal.make(pqBody, signers: [mlDsa])
        #expect(throws: SealError.policyNotMet(.hybrid)) {
            try Seal.verify(seal, policy: .hybrid, keys: keys)
        }
    }

    // Security negative: a changed member of the body fails.
    @Test func changedBodyFails() throws {
        let seal = try Seal.make(body(), signers: [mlDsa, p384])
        for (key, value) in [
            ("seq", JSONValue.number(8)), ("device_id", .string("dev-2")),
            ("run_id", .string("run-2")), ("ts", .number(1)), ("policy", .string("pq")),
        ] {
            var members = try object(seal)
            members[key] = value
            #expect(throws: SealError.self) {
                try Seal.verify(encode(members), policy: .pq, keys: keys)
            }
        }
    }

    // Security negative: a changed head fails.
    @Test func changedHeadFails() throws {
        var members = try object(try Seal.make(body(), signers: [mlDsa, p384]))
        members["head"] = .string("sha384:" + String(repeating: "cd", count: 48))
        #expect(throws: SealError.badSignature(alg: "ml-dsa-87", keyId: mlDsa.keyId)) {
            try Seal.verify(encode(members), policy: .pq, keys: keys)
        }
    }

    // Security negative: a signature by an unknown key does not count, under either policy.
    @Test func unknownKeyFails() throws {
        let other = MLDSA87SealSigner(try MLDSA87.PrivateKey())
        let otherP = P384SealSigner(P384.Signing.PrivateKey())
        let seal = try Seal.make(body(), signers: [other, otherP])
        for policy in SealPolicy.allCases {
            #expect(throws: SealError.policyNotMet(policy)) {
                try Seal.verify(seal, policy: policy, keys: keys)
            }
        }
    }

    // Security negative: a stranger's signature relabelled with a known key id fails.
    @Test func signatureUnderAKnownKeyIdByAnotherKeyFails() throws {
        let other = MLDSA87SealSigner(try MLDSA87.PrivateKey())
        var members = try object(try Seal.make(body(), signers: [other, p384]))
        guard case .array(var sigs)? = members["signatures"], case .object(var first) = sigs[0]
        else {
            Issue.record("no signatures")
            return
        }
        first["key_id"] = .string(mlDsa.keyId)
        sigs[0] = .object(first)
        members["signatures"] = .array(sigs)
        #expect(throws: SealError.badSignature(alg: "ml-dsa-87", keyId: mlDsa.keyId)) {
            try Seal.verify(encode(members), policy: .hybrid, keys: keys)
        }
    }

    // Security negative: an ML-DSA signature filed under the P-384 name does not count.
    @Test func algorithmSwapFails() throws {
        var members = try object(try Seal.make(body(), signers: [mlDsa]))
        guard case .array(var sigs)? = members["signatures"], case .object(var first) = sigs[0]
        else {
            Issue.record("no signatures")
            return
        }
        first["alg"] = .string("ecdsa-p384-sha384")
        sigs[0] = .object(first)
        members["signatures"] = .array(sigs)
        #expect(throws: SealError.policyNotMet(.pq)) {
            try Seal.verify(encode(members), policy: .pq, keys: keys)
        }
    }

    // An unknown algorithm name is ignored, not failed.
    @Test func unknownAlgorithmIsIgnored() throws {
        var members = try object(try Seal.make(body(), signers: [mlDsa, p384]))
        guard case .array(var sigs)? = members["signatures"] else { return }
        sigs.append(
            .object([
                "alg": .string("slh-dsa-shake-256s"), "key_id": .string("sha384:00"),
                "sig": .string("AAAA"),
            ]))
        members["signatures"] = .array(sigs)
        #expect(try Seal.verify(encode(members), policy: .hybrid, keys: keys) == body())
    }

    // Security negative: bytes that are not the canonical form fail, even with valid signatures.
    @Test func nonCanonicalBytesFail() throws {
        let seal = try Seal.make(body(), signers: [mlDsa, p384])
        let spaced = Data((String(decoding: seal, as: UTF8.self) + " ").utf8)
        #expect(throws: SealError.malformed("not in canonical form")) {
            try Seal.verify(spaced, policy: .pq, keys: keys)
        }
        var members = try object(seal)
        members["extra"] = .string("x")
        #expect(throws: SealError.malformed("unknown member")) {
            try Seal.verify(encode(members), policy: .pq, keys: keys)
        }
        members = try object(seal)
        members["schema"] = .string("aviary-seal/v2")
        #expect(throws: SealError.wrongSchema) {
            try Seal.verify(encode(members), policy: .pq, keys: keys)
        }
        members = try object(seal)
        members["signatures"] = nil
        #expect(throws: SealError.malformed("signatures")) {
            try Seal.verify(encode(members), policy: .pq, keys: keys)
        }
    }

    @Test func publicKeyRoundTripsFromItsRawForm() throws {
        let again = try SealVerifyingKey(
            algorithm: .mlDsa87, rawRepresentation: mlDsa.verifyingKey.rawRepresentation)
        let againP = try SealVerifyingKey(
            algorithm: .ecdsaP384, rawRepresentation: p384.verifyingKey.rawRepresentation)
        #expect(again.keyId == mlDsa.keyId && againP.keyId == p384.keyId)
        let seal = try Seal.make(body(), signers: [mlDsa, p384])
        #expect(try Seal.verify(seal, policy: .hybrid, keys: [again, againP]) == body())
    }
}
