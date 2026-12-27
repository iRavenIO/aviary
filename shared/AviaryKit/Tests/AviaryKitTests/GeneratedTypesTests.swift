import Foundation
import Testing

@testable import AviaryKit

/// Checks the configuration types generated from schemas/ (Generated/ConfigTypes.swift): the
/// examples of 13.5 decode into them without losing a key, the enums carry every value of 13.4,
/// and the key table agrees with the 13.4 key reference (a key exists only once).
@Suite struct GeneratedTypesTests {
    // MARK: Examples of 13.5

    @Test func globalExampleDecodes() throws {
        let config: ConfigGlobal = try Self.decodeExample("global-config.json")
        #expect(config.schema == 1)
        #expect(config.kind == "Global")
        #expect(config.app?.terminalApp == .terminal)
        #expect(config.run?.profile == .strict)
        #expect(config.run?.vm?.profile == "standard")
        #expect(config.run?.network?.deny == [])
        #expect(config.images?.maxAgeDays == 14)
        #expect(config.vm?.memoryBudgetPercent == 75)
        #expect(config.vm?.warm?.linux == 1)
        #expect(config.storage?.root == "~/Library/Application Support/Aviary")
    }

    @Test func paymentsProjectExampleDecodesWithPlaceholderHashes() throws {
        let config: ConfigProject = try Self.decodeExample("project-payments-api-3f9a2c.json")
        #expect(config.kind == "Project")
        #expect(config.project?.id == "payments-api-3f9a2c")
        #expect(config.image?.os == .linux)
        #expect(config.image?.packages?.apt == ["postgresql-client-16", "redis-tools"])
        #expect(config.image?.runtimes == ["go": "1.23.4"])
        let tools = try #require(config.image?.tools)
        #expect(tools.map(\.name) == ["terraform", "helm"])
        // Not 64 hex characters: the schema pass refuses it, but the type still decodes it.
        #expect(tools.first?.sha256 == "<published SHA-256 of the zip>")
        #expect(config.run?.vm?.profile == "large")
        let rule = try #require(config.run?.network?.allow?.first)
        #expect(rule.id == "terraform-registry")
        #expect(rule.host == "registry.terraform.io")
        #expect(rule.methods == ["GET"])
        #expect(rule.paths == ["/*"])
        #expect(rule.protocol == nil)
    }

    @Test func webProjectExampleDecodes() throws {
        let config: ConfigProject = try Self.decodeExample("project-web-app-91c2e0.json")
        #expect(config.image?.disk == "160GB")
        #expect(config.image?.rosetta == true)
        #expect(config.image?.env == ["ANDROID_HOME": "/opt/android-sdk"])
        #expect(config.image?.steps?.count == 2)
        #expect(config.image?.files?.first?.mode == "0755")
        #expect(config.image?.build?.network?.mode == .open)
        #expect(config.run?.profile == .fullAccess)
        #expect(config.agents?["codex"]?.run?.guest?.user == "agent")
    }

    @Test func iosProjectExampleDecodes() throws {
        let config: ConfigProject = try Self.decodeExample("project-ios-app-77d1b4.json")
        #expect(config.image?.os == .macos)
        #expect(config.image?.base == "macos-26-xcode-26")
        #expect(config.image?.packages?.brew == ["swiftlint", "xcbeautify"])
        #expect(config.run?.changes?.apply == .automatic)
    }

    @Test func agentExampleDecodes() throws {
        let config: ConfigAgent = try Self.decodeExample("agent-codex.json")
        #expect(config.kind == "Agent")
        #expect(config.id == "codex")
        #expect(config.run?.vm?.profile == "large")
        #expect(config.run?.network?.allow?.first?.host == "status.openai.com")
        #expect(config.definition == nil)
    }

    @Test func baseImageExampleDecodes() throws {
        let config: ConfigBaseImage = try Self.decodeExample("baseimage-company-base.json")
        #expect(config.name == "company-base")
        #expect(config.os == .linux)
        #expect(config.from == "ubuntu-24.04")
        #expect(config.agents == ["claude-code", "codex"])
        #expect(config.packages?.apt == ["jq", "make"])
        #expect(config.files?.first?.to == "/usr/local/share/ca-certificates/company-root-ca.crt")
        #expect(config.steps?.first?.run == "update-ca-certificates")
    }

    /// Decoding and encoding again gives back every key and value of each example, so no key of
    /// the examples is missing from the generated types.
    @Test(arguments: [
        ("global-config.json", ConfigKind.global),
        ("project-payments-api-3f9a2c.json", .project),
        ("project-web-app-91c2e0.json", .project),
        ("project-ios-app-77d1b4.json", .project),
        ("agent-codex.json", .agent),
        ("baseimage-company-base.json", .baseImage),
    ])
    func exampleRoundTripsWithoutLoss(file: String, kind: ConfigKind) throws {
        let data = try Data(contentsOf: Self.examplesFolder.appending(path: file))
        let encoded: Data
        switch kind {
        case .global:
            encoded = try JSONEncoder().encode(JSONDecoder().decode(ConfigGlobal.self, from: data))
        case .project:
            encoded = try JSONEncoder().encode(JSONDecoder().decode(ConfigProject.self, from: data))
        case .agent:
            encoded = try JSONEncoder().encode(JSONDecoder().decode(ConfigAgent.self, from: data))
        case .baseImage:
            encoded = try JSONEncoder().encode(
                JSONDecoder().decode(ConfigBaseImage.self, from: data))
        case .policy:
            encoded = try JSONEncoder().encode(JSONDecoder().decode(ConfigPolicy.self, from: data))
        }
        #expect(try Self.jsonValue(encoded) == Self.jsonValue(data), "\(file)")
    }

    @Test func openDefinitionObjectKeepsUntypedMembers() throws {
        let text = """
            {"schema": 1, "kind": "Agent", "id": "custom",
             "definition": {"command": ["run", 2, true, null], "nested": {"x": 1.5}}}
            """
        let config = try JSONDecoder().decode(ConfigAgent.self, from: Data(text.utf8))
        let members = try #require(config.definition?.members)
        #expect(members["command"] == ["run", 2, true, .null])
        #expect(members["nested"] == ["x": 1.5])
        let again = try JSONDecoder().decode(
            ConfigAgent.self, from: JSONEncoder().encode(config))
        #expect(again == config)
    }

    // MARK: Enums of 13.4

    @Test func enumsCarryEverySpecValue() {
        #expect(
            ConfigSecurityProfile.allCases.map(\.rawValue) == [
                "strict", "open-network", "direct", "full-access",
            ])
        #expect(ConfigFilesystemMode.allCases.map(\.rawValue) == ["isolated", "direct"])
        #expect(
            ConfigNetworkMode.allCases.map(\.rawValue) == [
                "allowlist", "open", "blocked", "agent-mcp",
            ])
        #expect(ConfigChangeApply.allCases.map(\.rawValue) == ["manual", "automatic"])
        #expect(ConfigChangeReview.allCases.map(\.rawValue) == ["run-end", "turn-end"])
        #expect(ConfigGuestOS.allCases.map(\.rawValue) == ["linux", "macos"])
        #expect(ConfigImage.Distro.allCases.map(\.rawValue) == ["ubuntu-24.04"])
        #expect(ConfigImage.Arch.allCases.map(\.rawValue) == ["arm64"])
        #expect(ConfigRule.ProtocolValue.allCases.map(\.rawValue) == ["http", "tcp"])
        #expect(ConfigGlobal.App.TerminalApp.allCases.map(\.rawValue) == ["terminal", "iterm2"])
        #expect(
            ConfigGlobal.Advanced.LogLevel.allCases.map(\.rawValue) == [
                "error", "warning", "info", "debug",
            ])
    }

    // MARK: Key table

    @Test func everyKindHasAKeyTableWithUniquePaths() {
        for kind in ConfigKind.allCases {
            let paths = ConfigKeyTable.keys(for: kind).map(\.path)
            #expect(!paths.isEmpty, "\(kind)")
            #expect(Set(paths).count == paths.count, "\(kind): a key path appears twice")
            #expect(paths.contains("schema") && paths.contains("kind"), "\(kind)")
        }
    }

    /// Every key of the 13.4 reference is in the table of each kind that holds it, with the
    /// same levels and default.
    @Test func keyTableMatchesThe13Point4Reference() throws {
        let reference = try Self.keyReference()
        #expect(reference.count > 40)
        for row in reference {
            let kinds: [ConfigKind] =
                row.key.hasPrefix("image.") ? [.project] : [.global, .agent, .project]
            for kind in kinds {
                let info = try #require(
                    ConfigKeyTable.keys(for: kind).first { $0.path == row.key },
                    "\(row.key) missing from the \(kind) table")
                #expect(info.levels.map(\.rawValue) == row.levels, "\(kind) \(row.key): levels")
                #expect(info.defaultValue == row.defaultValue, "\(kind) \(row.key): default")
                let expectedClass: ConfigKeyInfo.KeyClass =
                    row.key.hasPrefix("image.") ? .image : .run
                #expect(info.keyClass == expectedClass, "\(kind) \(row.key): class")
            }
        }
    }

    @Test func keyTableCarriesMapEntriesAndHints() throws {
        let global = ConfigKeyTable.keys(for: .global)
        let cpus = try #require(global.first { $0.path == "vm.profiles.*.cpus" })
        #expect(cpus.levels.isEmpty)
        let enabled = try #require(global.first { $0.path == "agents.*.enabled" })
        #expect(enabled.defaultValue == true)
        let budget = try #require(global.first { $0.path == "vm.memoryBudgetPercent" })
        #expect(budget.hint == "use a value from 25 to 90")
        #expect(budget.defaultValue == 75)
        let project = ConfigKeyTable.keys(for: .project)
        let perAgent = try #require(project.first { $0.path == "agents.*.run.network.mode" })
        #expect(perAgent.keyClass == .run)
        #expect(perAgent.defaultValue == "open")
        #expect(!project.contains { $0.path.hasPrefix("image.tools.") })
    }

    // MARK: Helpers

    static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // drop the file name
        .deletingLastPathComponent()  // AviaryKitTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // AviaryKit
        .deletingLastPathComponent()  // shared

    static let examplesFolder = repositoryRoot.appending(path: "tests/fixtures/config/examples")

    static func decodeExample<T: Decodable>(_ file: String) throws -> T {
        let data = try Data(contentsOf: examplesFolder.appending(path: file))
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// Parses JSON into an AviaryKit `JSONValue`, keeping booleans apart from numbers.
    static func jsonValue(_ data: Data) throws -> JSONValue {
        convert(try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed))
    }

    static func convert(_ value: Any) -> JSONValue {
        switch value {
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
            return .number(number.doubleValue)
        case let string as String: return .string(string)
        case let array as [Any]: return .array(array.map(convert))
        case let object as [String: Any]: return .object(object.mapValues(convert))
        default: return .null
        }
    }

    struct ReferenceRow {
        let key: String
        let levels: [String]
        let defaultValue: JSONValue?
    }

    /// The rows of `tests/fixtures/config/key-reference-13.4.txt`.
    static func keyReference() throws -> [ReferenceRow] {
        let url = repositoryRoot.appending(path: "tests/fixtures/config/key-reference-13.4.txt")
        let text = try String(contentsOf: url, encoding: .utf8)
        var rows: [ReferenceRow] = []
        for line in text.split(separator: "\n") where !line.hasPrefix("#") {
            let fields = line.split(separator: "|", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            try #require(fields.count == 5, "bad reference line: \(line)")
            let levels = fields[1].split(separator: " ").map(String.init).filter { $0 != "-" }
            // Not a `nil` literal in a ternary: `JSONValue` is ExpressibleByNilLiteral.
            var value: JSONValue?
            if fields[2] != "-" { value = try jsonValue(Data(fields[2].utf8)) }
            rows.append(ReferenceRow(key: fields[0], levels: levels, defaultValue: value))
        }
        return rows
    }
}
