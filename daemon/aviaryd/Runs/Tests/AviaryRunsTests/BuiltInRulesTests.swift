import AviaryGateway
import AviaryImages
import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

// The built-in rules leave the code for
// `apps/Aviary/Resources/built-in-rules/rules.json`. The file is at the trust boundary: it says
// which hosts and paths may carry the person's API keys and sign-in. Each guard has a negative
// test; a file that fails any check is refused whole.

@Suite("Built-in rules: the file")
struct BuiltInRulesTests {
    /// The file the app bundles, read from the source tree.
    static let fileURL: URL = {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        return url.appendingPathComponent("apps/Aviary/Resources/built-in-rules/rules.json")
    }()

    /// The shipped table for the other tests. Empty when the file does not load, so the golden
    /// test below fails with the reason and the others fail on missing rules.
    static let shipped: BuiltInRules =
        (try? BuiltInRules.load(contentsOf: fileURL)) ?? BuiltInRules(table: [:])

    // MARK: Golden

    static let modelBytes: Int64 = 32 * 1024 * 1024

    static func model(_ id: String, _ host: String, _ path: String, _ credential: String)
        -> GatewayRule
    {
        GatewayRule(
            id: id, host: host, port: 443, methods: ["POST"], paths: [path],
            credential: credential, maxRequestBytes: modelBytes, websocket: false, schema: id)
    }

    static func read(_ id: String, _ host: String, _ path: String, _ credential: String)
        -> GatewayRule
    {
        GatewayRule(
            id: id, host: host, port: 443, methods: ["GET"], paths: [path],
            credential: credential, maxRequestBytes: 0, websocket: false, schema: nil)
    }

    /// The table as it was in code (`AgentRules.table`), written out by hand.
    static let golden: [String: [GatewayRule]] = [
        "anthropic-messages": [
            model("anthropic-messages", "api.anthropic.com", "/v1/messages", "anthropic"),
            model(
                "anthropic-count-tokens", "api.anthropic.com", "/v1/messages/count_tokens",
                "anthropic"),
            read(
                "anthropic-settings", "api.anthropic.com", "/api/claude_code/settings", "anthropic"),
            read(
                "anthropic-policy-limits", "api.anthropic.com", "/api/claude_code/policy_limits",
                "anthropic"),
        ],
        "openai-responses": [
            model("openai-responses", "api.openai.com", "/v1/responses", "openai")
        ],
        "openai-chatgpt": [
            model(
                "openai-chatgpt", "chatgpt.com", "/backend-api/codex/responses", "openai-chatgpt"),
            read(
                "openai-chatgpt-models", "chatgpt.com", "/backend-api/codex/models",
                "openai-chatgpt"),
            read(
                "openai-chatgpt-accounts", "chatgpt.com", "/backend-api/wham/accounts/check",
                "openai-chatgpt"),
        ],
    ]

    @Test func theFileEqualsTheTableRuleByRule() throws {
        let table = try BuiltInRules.load(contentsOf: Self.fileURL).table
        #expect(Set(table.keys) == Set(Self.golden.keys))
        for (id, wanted) in Self.golden {
            let got = table[id] ?? []
            #expect(got.count == wanted.count, "\(id)")
            for (a, b) in zip(got, wanted) {
                #expect(a.id == b.id)
                #expect(a.name == b.name, "\(b.id)")
                #expect(a.networkProtocol == b.networkProtocol, "\(b.id)")
                #expect(a.host == b.host, "\(b.id)")
                #expect(a.port == b.port, "\(b.id)")
                #expect(a.methods == b.methods, "\(b.id)")
                #expect(a.paths == b.paths, "\(b.id)")
                #expect(a.credential == b.credential, "\(b.id)")
                #expect(a.maxRequestBytes == b.maxRequestBytes, "\(b.id)")
                #expect(a.websocket == b.websocket, "\(b.id)")
                #expect(a.schema == b.schema, "\(b.id)")
                #expect(a == b)
            }
        }
        #expect(Self.golden["openai-chatgpt"] == AgentRules.credentialEndpoints["openai-chatgpt"])
    }

    // MARK: Refused files

    /// The shipped file as JSON, changed by `change`.
    static func changed(_ change: (inout [String: Any]) -> Void) throws -> Data {
        var object =
            try JSONSerialization.jsonObject(with: Data(contentsOf: fileURL)) as? [String: Any]
            ?? [:]
        change(&object)
        return try JSONSerialization.data(withJSONObject: object)
    }

    /// Changes field `key` of rule `index` of rule id `id` to `value` (nil removes it).
    static func changedRule(_ id: String, _ index: Int, _ key: String, _ value: Any?) throws
        -> Data
    {
        try changed { object in
            var list = object[id] as? [[String: Any]] ?? []
            list[index][key] = value
            object[id] = list
        }
    }

    static func refused(_ data: Data, mentioning text: String? = nil) {
        do {
            let table = try BuiltInRules.parse(data, file: URL(fileURLWithPath: "/x/rules.json"))
            Issue.record("loaded \(table.table.keys.sorted())")
        } catch {
            #expect(error.message.hasPrefix("The built-in rules file /x/rules.json cannot be used"))
            if let text { #expect(error.message.contains(text), "\(error.message)") }
        }
    }

    @Test func aMissingFileIsRefusedWithAPlainMessage() {
        let url = URL(fileURLWithPath: "/nonexistent-aviary-test/rules.json")
        #expect {
            try BuiltInRules.load(contentsOf: url)
        } throws: { error in
            (error as? AviaryError)?.message.contains("is missing or cannot be read") == true
        }
    }

    @Test func aFileThatIsNotAJSONObjectIsRefused() {
        Self.refused(Data("not json".utf8))
        Self.refused(Data("[]".utf8))
        Self.refused(Data("{}".utf8), mentioning: "names no rules")
        Self.refused(Data("anthropic-messages:\n  - id: a\n    host: b\n".utf8))
        Self.refused(Data("{\"anthropic-messages\": []}".utf8), mentioning: "no list")
        Self.refused(Data("{\"Bad Id\": [{\"id\": \"a\", \"host\": \"b\"}]}".utf8))
    }

    /// A rule that fails `schemas/rule.schema.json` refuses the whole file: no partial table.
    @Test func aRuleThatFailsTheSchemaRefusesTheWholeFile() throws {
        Self.refused(try Self.changedRule("anthropic-messages", 0, "secret", "x"))
        Self.refused(try Self.changedRule("anthropic-messages", 0, "methods", ["post"]))
        Self.refused(try Self.changedRule("anthropic-messages", 1, "host", nil))
        Self.refused(try Self.changedRule("anthropic-messages", 2, "id", nil))
        Self.refused(try Self.changedRule("openai-responses", 0, "port", 0))
        Self.refused(try Self.changedRule("openai-responses", 0, "paths", ["v1/responses"]))
        Self.refused(try Self.changedRule("openai-responses", 0, "maxRequestBytes", -1))
        Self.refused(try Self.changedRule("openai-responses", 0, "websocket", "no"))
        Self.refused(try Self.changedRule("openai-responses", 0, "host", "api openai com"))
        Self.refused(try Self.changedRule("openai-responses", 0, "credential", "Open AI"))
    }

    @Test func aTcpRuleIsRefused() throws {
        Self.refused(
            try Self.changedRule("anthropic-messages", 0, "protocol", "tcp"),
            mentioning: "not an http rule")
    }

    @Test func aRuleIdTwiceIsRefused() throws {
        let data = try Self.changed { object in
            var list = object["openai-responses"] as? [[String: Any]] ?? []
            list.append(list[0])
            object["openai-responses"] = list
        }
        Self.refused(data, mentioning: "more than once")
    }

    /// The file cannot put the OpenAI key on a rule without its request schema,
    /// nor the ChatGPT sign-in on any path but its endpoints.
    @Test func aKeyOnARuleWithoutItsSchemaIsRefused() throws {
        Self.refused(
            try Self.changedRule("openai-responses", 0, "schema", nil),
            mentioning: "openai credential")
        Self.refused(
            try Self.changedRule("openai-chatgpt", 1, "paths", ["/backend-api/conversations"]),
            mentioning: "openai-chatgpt credential")
        Self.refused(
            try Self.changedRule("openai-chatgpt", 0, "host", "evil.example.com"),
            mentioning: "openai-chatgpt credential")
    }

    // MARK: Run start

    static let install = AgentDefinition.Install(
        script: "x ${version}", version: "1.2.3", verify: "v")

    static func launch(
        rules ids: [String],
        loader:
            @escaping @Sendable () throws(AviaryError)
            -> BuiltInRules
    ) throws(AviaryError) -> RunAgentLaunch {
        let definition = AgentDefinition(
            id: "a", name: "Agent A", command: "a", install: install, rules: ids,
            decoder: ids.isEmpty ? nil : "anthropic-messages")
        return try DefinitionAgentCatalog(load: { _ in definition }, rules: loader)
            .launch(agentId: "a")
    }

    /// A definition that names rules never starts with no rules when the file is missing.
    @Test func aDefinitionThatNamesRulesIsRefusedWhenTheFileIsMissing() {
        let missing = URL(fileURLWithPath: "/nonexistent-aviary-test/rules.json")
        #expect {
            try Self.launch(rules: ["anthropic-messages"]) { () throws(AviaryError) in
                try BuiltInRules.load(contentsOf: missing)
            }
        } throws: { error in
            let message = (error as? AviaryError)?.message ?? ""
            return message.hasPrefix("The agent Agent A cannot start.")
                && message.contains("missing")
        }
    }

    @Test func aDefinitionThatNamesRulesIsRefusedWhenTheFileIsNotValid() throws {
        let bad = try Self.changedRule("anthropic-messages", 3, "methods", ["get"])
        #expect(throws: AviaryError.self) {
            try Self.launch(rules: ["anthropic-messages"]) { () throws(AviaryError) in
                try BuiltInRules.parse(bad, file: URL(fileURLWithPath: "/x/rules.json"))
            }
        }
    }

    @Test func aDefinitionWithNoRulesDoesNotReadTheFile() throws {
        let launch = try Self.launch(rules: []) { () throws(AviaryError) in
            throw AviaryError(.internal, message: "read")
        }
        #expect(launch.rules.isEmpty)
    }

    @Test func theResourcesNameTheBundledFile() {
        let contents = URL(fileURLWithPath: "/Applications/Aviary.app/Contents")
        let resources = BaseImageResources(bundleContents: contents)
        #expect(
            resources.builtInRules.path
                == "/Applications/Aviary.app/Contents/Resources/built-in-rules/rules.json")
    }
}
