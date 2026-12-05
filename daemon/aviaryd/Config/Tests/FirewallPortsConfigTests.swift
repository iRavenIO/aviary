import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// M5 wave 13, task W13-CFG-1: the keys `run.ports` (amendment C41, ruling M1),
/// `run.network.blockAddresses` and `run.network.blockCountries` (amendment C42, rulings M3 and
/// M4), and level R for `run.network.tlsPassthrough` (amendment C43, ruling M7).
@Suite struct FirewallPortsConfigTests {
    typealias L = LoaderTests
    typealias F = PrecedenceFoldTests
    typealias V = VolumesConfigTests

    // MARK: Helpers

    /// The meaning findings of the whole effective tree `run` (Run-level lists included).
    static func whole(_ run: [String: Any]) throws -> [Diagnostic] {
        let data = try JSONSerialization.data(withJSONObject: ["run": run])
        return RunConfigResolver.validateWhole(
            try NodeBuilder.json(String(decoding: data, as: UTF8.self)))
    }

    /// The schema findings under `prefix` of a file of `kind` whose run block is `run`.
    static func schemaFindings(kind: String, run: String, prefix: String) throws -> [Diagnostic] {
        let head: String
        switch kind {
        case "Project":
            head = #""project": {"id": "w", "name": "w", "path": "Projects/w"}, "#
        case "Agent":
            head = #""id": "codex", "#
        default:
            head = ""
        }
        let document = try SchemaPassTests.json(
            #"{"schema": 1, "kind": ""# + kind + #"", "# + head + #""run": "# + run + "}")
        return SchemaPass.check(document).filter { $0.keyPath.hasPrefix(prefix) }
    }

    static func info(_ key: String) -> ConfigKeyInfo? {
        ConfigKeyTable.global.first { $0.path == key }
    }

    // MARK: Key table

    @Test func theKeyTableNamesTheLevelsOfTheRulings() {
        #expect(Self.info("run.ports")?.levels == [.project, .run])
        for key in ["blockAddresses", "blockCountries", "tlsPassthrough", "deny"] {
            let info = Self.info("run.network.\(key)")
            #expect(info?.levels == [.global, .agent, .project, .run], "\(key)")
        }
    }

    @Test func blockAddressesIsAUnionAndTheOthersAreNot() {
        let union = PrecedenceFold.unionLists
        #expect(union.contains(F.path("run.network.blockAddresses")))
        #expect(!union.contains(F.path("run.network.blockCountries")))
        #expect(!union.contains(F.path("run.ports")))
        #expect(union.contains(F.path("run.network.tlsPassthrough")))
    }

    // MARK: Defaults

    @Test func theDefaultsAreEmptyExceptNorthKorea() throws {
        let config = try L.resolve(L.load(try L.validFiles())).config
        #expect(config.run.ports == [])
        #expect(config.run.network?.blockAddresses == [])
        #expect(config.run.network?.blockCountries == ["KP"])
        #expect(config.origins["run.network.blockCountries"]?.level == .default)
        #expect(config.origins["run.ports"]?.level == .default)
        #expect(BuiltInLists.blockedCountries == ["KP"])
    }

    // MARK: Folds

    @Test func portsAreReplacedByTheHighestLevel() throws {
        let fold = PrecedenceFold.fold([
            F.defaults,
            try F.level(.project, #"{"run": {"ports": ["3000", "8080:80"]}}"#),
            try F.level(.run, #"{"run": {"ports": ["5173"]}}"#),
        ])
        #expect(fold.refused.isEmpty, "\(fold.refused)")
        #expect(F.strings(fold, "run.ports") == ["5173"])
        #expect(fold.origins["run.ports"]?.level == .run)
        let projectOnly = PrecedenceFold.fold([
            F.defaults, try F.level(.project, #"{"run": {"ports": ["3000", "8080:80"]}}"#),
        ])
        #expect(F.strings(projectOnly, "run.ports") == ["3000", "8080:80"])
    }

    @Test func portsAtGlobalOrAgentAreRefusedByTheFold() throws {
        let fold = PrecedenceFold.fold([
            F.defaults,
            try F.level(.global, #"{"run": {"ports": ["3000"]}}"#),
            try F.level(.agent, #"{"run": {"ports": ["4000"]}}"#),
        ])
        #expect(Set(fold.refused.map(\.path.description)) == ["run.ports"])
        #expect(F.strings(fold, "run.ports").isEmpty)
    }

    @Test func blockAddressesAddUpOverEveryLevel() throws {
        let fold = PrecedenceFold.fold([
            F.defaults,
            try F.level(.global, #"{"run": {"network": {"blockAddresses": ["192.0.2.1"]}}}"#),
            try F.level(.agent, #"{"run": {"network": {"blockAddresses": ["2001:db8::/32"]}}}"#),
            try F.level(
                .project, #"{"run": {"network": {"blockAddresses": ["198.51.100.0/24"]}}}"#),
            try F.level(.run, #"{"run": {"network": {"blockAddresses": ["203.0.113.7"]}}}"#),
        ])
        #expect(fold.refused.isEmpty, "\(fold.refused)")
        #expect(
            F.strings(fold, "run.network.blockAddresses") == [
                "192.0.2.1", "2001:db8::/32", "198.51.100.0/24", "203.0.113.7",
            ])
        #expect(fold.origins["run.network.blockAddresses[3]"]?.level == .run)
    }

    @Test func blockCountriesAreReplacedNotAdded() throws {
        let fold = PrecedenceFold.fold([
            F.defaults,
            try F.level(.global, #"{"run": {"network": {"blockCountries": ["KP", "IR"]}}}"#),
            try F.level(.agent, #"{"run": {"network": {"blockCountries": ["RU"]}}}"#),
        ])
        #expect(F.strings(fold, "run.network.blockCountries") == ["RU"])
        #expect(fold.origins["run.network.blockCountries"]?.level == .agent)
        let run = PrecedenceFold.fold([
            F.defaults,
            try F.level(.project, #"{"run": {"network": {"blockCountries": ["IR"]}}}"#),
            try F.level(.run, #"{"run": {"network": {"blockCountries": ["CU"]}}}"#),
        ])
        #expect(F.strings(run, "run.network.blockCountries") == ["CU"])
    }

    @Test func theDefaultHoldsUntilALevelSetsTheList() throws {
        let fold = PrecedenceFold.fold([
            F.defaults, try F.level(.project, #"{"run": {"network": {"deny": ["x.example"]}}}"#),
        ])
        #expect(F.strings(fold, "run.network.blockCountries") == ["KP"])
    }

    @Test func aProjectWithAnEmptyListLiftsTheDefault() throws {
        let fold = PrecedenceFold.fold([
            F.defaults, try F.level(.project, #"{"run": {"network": {"blockCountries": []}}}"#),
        ])
        #expect(F.strings(fold, "run.network.blockCountries").isEmpty)
        #expect(fold.origins["run.network.blockCountries"]?.level == .project)
        let snapshot = try V.snapshot(projectRun: "  network:\n    blockCountries: []")
        #expect(snapshot.isValid, "\(snapshot.diagnostics)")
        #expect(try L.resolve(snapshot).config.run.network?.blockCountries == [])
    }

    @Test func tlsPassthroughIsAcceptedAtTheRunLevel() throws {
        let fold = PrecedenceFold.fold([
            F.defaults,
            try F.level(.project, #"{"run": {"network": {"tlsPassthrough": ["p.example"]}}}"#),
            try F.level(.run, #"{"run": {"network": {"tlsPassthrough": ["r.example"]}}}"#),
        ])
        #expect(fold.refused.isEmpty, "\(fold.refused)")
        #expect(F.strings(fold, "run.network.tlsPassthrough") == ["p.example", "r.example"])
        let run = try V.runLevel(#"{"run": {"network": {"tlsPassthrough": ["bank.example"]}}}"#)
        let config = try L.resolve(L.load(try L.validFiles()), run: run).config
        #expect(config.run.network?.tlsPassthrough == ["bank.example"])
        // Allowlist mode (the default) does not mark it: ruling M7.
        #expect(config.origins["run.network.tlsPassthrough"]?.notApplicable == nil)
    }

    // MARK: Ports, entries

    @Test(arguments: ["3000", "1024", "65535", "8080:80", "1024:22", "65535:65535", "9000:1"])
    func aValidPortEntryIsAccepted(_ value: String) {
        #expect(PortChecks.entryProblem(value) == nil, "\(value)")
        #expect(PortChecks.parse(value) != nil)
    }

    @Test func aPortEntryIsReadAsMacAndGuestPort() {
        #expect(PortChecks.parse("3000") == PortChecks.Mapping(macPort: 3000, guestPort: 3000))
        #expect(PortChecks.parse("8080:80") == PortChecks.Mapping(macPort: 8080, guestPort: 80))
        #expect(PortChecks.parse("80") == nil)
    }

    /// Security negative test: each refused input is its own case.
    @Test(arguments: [
        ("", "not a port"), ("abc", "not a port"), ("3000:", "not a port"), (":3000", "not a port"),
        ("1:2:3", "not a port"), ("+3000", "not a port"), (" 3000", "not a port"),
        ("3000 ", "not a port"), ("-1", "not a port"), ("123456", "not a port"),
        ("\u{0663}000", "not a port"), ("3000/tcp", "not a port"),
        ("0", "not between 1 and 65535"), ("65536", "not between 1 and 65535"),
        ("8080:0", "not between 1 and 65535"), ("8080:99999", "not between 1 and 65535"),
        ("03000", "leading zero"), ("8080:080", "leading zero"),
        ("80", "below 1024"), ("1023", "below 1024"), ("443:443", "below 1024"),
        ("22:3000", "below 1024"), ("1:1", "below 1024"),
    ])
    func aBadPortEntryIsRefused(_ value: String, _ words: String) {
        let found = PortChecks.entryProblem(value)
        #expect(
            found?.problem.contains(words) == true, "\(value.debugDescription): \(found as Any)")
        #expect(found?.problem.contains(value.debugDescription) == true)
    }

    @Test func aBarePortBelow1024SaysItIsTheSameMacPort() {
        let found = PortChecks.entryProblem("80")
        #expect(found?.problem.contains("the same as its guest port") == true)
        #expect(found?.hint.contains("8080:80") == true)
    }

    // MARK: Ports, lists

    @Test func theSameMacPortTwiceIsRefused() throws {
        let found = try Self.whole(["ports": ["8080:80", "8080:3000"]])
        #expect(found.map(\.keyPath) == ["run.ports[1]"])
        #expect(found.first?.problem.contains("Mac port 8080") == true)
        let bare = try Self.whole(["ports": ["3000", "3000:4000"]])
        #expect(bare.map(\.keyPath) == ["run.ports[1]"])
    }

    @Test func theSameGuestPortFromTwoMacPortsIsAccepted() throws {
        #expect(try Self.whole(["ports": ["8080:80", "9090:80"]]).isEmpty)
    }

    @Test func moreThanSixteenPortsAreRefused() throws {
        let sixteen = (0..<16).map { "\(3000 + $0)" }
        #expect(try Self.whole(["ports": sixteen]).isEmpty)
        let found = try Self.whole(["ports": sixteen + ["4000"]])
        #expect(found.map(\.keyPath) == ["run.ports"])
        #expect(found.first?.problem.contains("at most 16") == true)
    }

    @Test func aBadRunLevelPortIsRefusedAtResolution() throws {
        let snapshot = L.load(try L.validFiles())
        let run = try V.runLevel(#"{"run": {"ports": ["3000", "80"]}}"#)
        let error = try #require(L.refusal(snapshot, run: run))
        #expect(error.diagnostics.map(\.keyPath) == ["run.ports[1]"])
    }

    @Test func aProjectFileWithABadPortIsInvalid() throws {
        let snapshot = try V.snapshot(projectRun: "  ports:\n    - \"3000\"\n    - \"3000\"")
        let project = try #require(snapshot.projects.first)
        #expect(project.isInvalid)
        #expect(project.diagnostics.map(\.keyPath) == ["run.ports[1]"])
    }

    @Test func aProjectFileWithPortsIsValidAndTheRunReplacesThem() throws {
        let snapshot = try V.snapshot(projectRun: "  ports:\n    - \"3000\"\n    - \"8080:80\"")
        #expect(snapshot.isValid, "\(snapshot.diagnostics)")
        #expect(try L.resolve(snapshot).config.run.ports == ["3000", "8080:80"])
        let run = try V.runLevel(#"{"run": {"ports": []}}"#)
        let config = try L.resolve(snapshot, run: run).config
        #expect(config.run.ports == [])
        #expect(config.origins["run.ports"]?.level == .run)
    }

    @Test func theSchemaRefusesAPortThatIsNotDigits() throws {
        let found = try Self.schemaFindings(
            kind: "Project", run: #"{"ports": ["web"]}"#, prefix: "run.ports")
        #expect(found.map(\.keyPath) == ["run.ports[0]"])
        #expect(found.first?.problem.contains("does not match the pattern") == true)
    }

    @Test func portsAtTheGlobalOrAgentLevelAreRefusedByTheSchema() throws {
        for kind in ["Global", "Agent"] {
            let found = try Self.schemaFindings(
                kind: kind, run: #"{"ports": ["3000"]}"#, prefix: "run.ports")
            #expect(found.first?.problem.contains("cannot be set in") == true, "\(kind)")
        }
    }

    // MARK: Blocked addresses

    @Test(arguments: [
        "203.0.113.7", "203.0.113.0/24", "203.0.113.5/24", "203.0.113.7/32", "0.0.0.0/0",
        "10.0.0.1", "2001:db8::1", "2001:db8::/32", "::/0", "::ffff:198.51.100.1",
        "2001:DB8::1/128",
    ])
    func aValidAddressIsAccepted(_ value: String) throws {
        #expect(FirewallChecks.addressProblem(value) == nil, "\(value)")
        #expect(try Self.whole(["network": ["blockAddresses": [value]]]).isEmpty)
        let found = try Self.schemaFindings(
            kind: "Project", run: #"{"network": {"blockAddresses": [""# + value + #""]}}"#,
            prefix: "run.network.blockAddresses")
        #expect(found.isEmpty, "\(value): \(found)")
    }

    /// Security negative test: each refused input is its own case.
    @Test(arguments: [
        ("fe80::1%en0", "zone id"), ("fe80::1%en0/64", "zone id"),
        ("", "not an address"), ("example.com", "not an address"), ("256.0.0.1", "not an address"),
        ("1.2.3", "not an address"), ("1.2.3.4.5", "not an address"),
        ("1.2.3.4/8/8", "not an address"), ("2001:db8:::1", "not an address"),
        ("1.2.3.4 ", "not an address"), ("/24", "not an address"),
        ("203.0.113.0/33", "0 to 32"), ("2001:db8::/129", "0 to 128"), ("1.2.3.4/", "0 to 32"),
        ("1.2.3.4/-1", "0 to 32"), ("1.2.3.4/+8", "0 to 32"), ("1.2.3.4/1000", "0 to 32"),
        ("1.2.3.4/024", "leading zero"),
        // Review 2, L-5 and L-2.
        ("010.0.0.1", "leading zero"), ("10.0.0.01/32", "leading zero"),
        ("::ffff:010.0.0.1", "leading zero"),
        ("::/80", "IPv4-mapped"), ("::ffff:0:0/95", "IPv4-mapped"),
    ])
    func aBadAddressIsRefused(_ value: String, _ words: String) throws {
        let found = FirewallChecks.addressProblem(value)
        #expect(
            found?.problem.contains(words) == true, "\(value.debugDescription): \(found as Any)")
        #expect(found?.problem.contains(value.debugDescription) == true)
        let whole = try Self.whole(["network": ["blockAddresses": ["192.0.2.1", value]]])
        #expect(whole.map(\.keyPath) == ["run.network.blockAddresses[1]"])
    }

    @Test func aZoneIdIsAlsoRefusedByTheSchema() throws {
        let found = try Self.schemaFindings(
            kind: "Global", run: #"{"network": {"blockAddresses": ["fe80::1%en0"]}}"#,
            prefix: "run.network.blockAddresses")
        #expect(found.map(\.keyPath) == ["run.network.blockAddresses[0]"])
    }

    @Test func moreThan256AddressesAreRefused() throws {
        let all = (0..<256).map { "198.51.\($0 / 256).\($0 % 256)" }
        #expect(try Self.whole(["network": ["blockAddresses": all]]).isEmpty)
        let found = try Self.whole(["network": ["blockAddresses": all + ["192.0.2.1"]]])
        #expect(found.map(\.keyPath) == ["run.network.blockAddresses"])
        #expect(found.first?.problem.contains("at most 256") == true)
    }

    @Test func aProjectFileWithABadAddressIsInvalid() throws {
        let snapshot = try V.snapshot(
            projectRun: "  network:\n    blockAddresses:\n      - 192.0.2.1\n      - 1.2.3.4/40")
        let project = try #require(snapshot.projects.first)
        #expect(project.isInvalid)
        #expect(project.diagnostics.map(\.keyPath) == ["run.network.blockAddresses[1]"])
    }

    @Test func aBadRunLevelAddressIsRefusedAtResolution() throws {
        let snapshot = L.load(try L.validFiles())
        let run = try V.runLevel(#"{"run": {"network": {"blockAddresses": ["::/200"]}}}"#)
        let error = try #require(L.refusal(snapshot, run: run))
        #expect(error.diagnostics.map(\.keyPath) == ["run.network.blockAddresses[0]"])
    }

    // MARK: Blocked countries

    @Test(arguments: ["KP", "IR", "ZZ", "AA"])
    func aCountryCodeOfTwoLettersIsAccepted(_ value: String) throws {
        #expect(FirewallChecks.countryProblem(value) == nil)
        #expect(try Self.whole(["network": ["blockCountries": [value]]]).isEmpty)
    }

    /// Security negative test: each refused input is its own case.
    @Test(arguments: ["", "K", "kp", "Kp", "KPX", "K1", "K ", "\u{00C4}B", "PRK", "408"])
    func aBadCountryCodeIsRefused(_ value: String) throws {
        let found = FirewallChecks.countryProblem(value)
        #expect(found?.problem.contains(value.debugDescription) == true, "\(value)")
        let whole = try Self.whole(["network": ["blockCountries": ["KP", value]]])
        #expect(whole.map(\.keyPath) == ["run.network.blockCountries[1]"])
        let schema = try Self.schemaFindings(
            kind: "Global", run: #"{"network": {"blockCountries": [""# + value + #""]}}"#,
            prefix: "run.network.blockCountries")
        #expect(schema.map(\.keyPath) == ["run.network.blockCountries[0]"])
    }

    @Test func moreThan250CountriesAreRefused() throws {
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        let codes = letters.flatMap { a in letters.map { b in String([a, b]) } }
        #expect(try Self.whole(["network": ["blockCountries": Array(codes.prefix(250))]]).isEmpty)
        let found = try Self.whole(["network": ["blockCountries": Array(codes.prefix(251))]])
        #expect(found.map(\.keyPath) == ["run.network.blockCountries"])
        #expect(found.first?.problem.contains("at most 250") == true)
    }

    @Test func aProjectFileWithABadCountryIsInvalid() throws {
        let snapshot = try V.snapshot(projectRun: "  network:\n    blockCountries:\n      - kp")
        let project = try #require(snapshot.projects.first)
        #expect(project.isInvalid)
        #expect(project.diagnostics.map(\.keyPath) == ["run.network.blockCountries[0]"])
    }

    @Test func theRunLevelCountriesReplaceTheProjectList() throws {
        let snapshot = try V.snapshot(projectRun: "  network:\n    blockCountries:\n      - IR")
        #expect(snapshot.isValid, "\(snapshot.diagnostics)")
        #expect(try L.resolve(snapshot).config.run.network?.blockCountries == ["IR"])
        let run = try V.runLevel(#"{"run": {"network": {"blockCountries": ["KP", "CU"]}}}"#)
        let config = try L.resolve(snapshot, run: run).config
        #expect(config.run.network?.blockCountries == ["KP", "CU"])
        #expect(config.origins["run.network.blockCountries"]?.level == .run)
    }
}
