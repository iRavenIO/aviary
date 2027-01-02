import AviaryCredentials
import AviaryGateway
import AviaryKit
import AviaryStorage
import AviaryVM
import Foundation
import Synchronization
import Testing

@testable import AviaryConfig
@testable import AviaryRuns

/// The run's firewall ranges: `LiveRunGateways.prepare` resolves them into the
/// gateway's plan, and a block it cannot enforce fails the start.
@Suite(.serialized) struct RunFirewallTests {
    private static let handlers = RunGatewayHandlers(stopped: { _ in }, alert: { _ in })

    private static func realTable() -> URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(
            "apps/Aviary/DesignSystem/Colors.xcassets/GeoIP.dataset/geoip.bin")
    }

    private static func gateways(
        _ rig: GatewayRig, table: URL
    ) -> LiveRunGateways {
        LiveRunGateways(
            plans: rig.plans, access: rig.fake.access, credentials: rig.credentials,
            records: rig.binding, countryTable: table)
    }

    @Test func foldedListsReachThePlan() throws {
        var network = GatewayRig.network()
        network.blockAddresses = ["1.2.3.4"]
        network.blockCountries = ["KP"]
        let plan = try RunNetworkPlan.make(network, agentCredentials: [])
        #expect(plan.blockAddresses == ["1.2.3.4"] && plan.blockCountries == ["KP"])
        let none = try RunNetworkPlan.make(GatewayRig.network(), agentCredentials: [])
        #expect(none.blockAddresses.isEmpty && none.blockCountries.isEmpty)
    }

    /// A run with no settings at all, through the real loader and resolver,
    /// `RunNetworkPlan.make` and `prepare`, gets the built-in `["KP"]` as KP ranges in the
    /// gateway's plan, and the injector's config announces their number.
    @Test func theBuiltInNorthKoreaReachesThePlanOfARunWithNoSettings() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-fw-defaults-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let loader = ConfigLoader(
            homeDirectory: home.path, fileSystem: LocalConfigFileSystem(),
            physicalMemory: 16 << 30, clock: { Date(timeIntervalSince1970: 0) })
        let resolved = try RunConfigResolver(physicalMemory: 16 << 30).resolve(
            loader.load(), projectFolder: nil)
        let network = try #require(resolved.config.run.network)
        let plan = try RunNetworkPlan.make(network, agentCredentials: [])
        #expect(plan.blockCountries == ["KP"] && plan.blockAddresses.isEmpty)

        let rig = try await GatewayRig()
        let gateways = Self.gateways(rig, table: Self.realTable())
        let run = RunID(generator: ULIDGenerator())
        _ = try await gateways.prepare(
            plan, run: run, agentCredentials: [], handlers: Self.handlers)
        let entry = try #require(rig.plans.claim(.run(run), vm: VMID(rawValue: "vm-fw-0")))
        #expect(!entry.blockRanges.isEmpty)
        #expect(entry.blockRanges.allSatisfy { $0.reason == .country && $0.country == "KP" })
        let table = try #require(GeoTable(data: try Data(contentsOf: Self.realTable())))
        #expect(entry.blockRanges.map(\.from) == table.ranges(for: ["KP"]).map(\.firstText))
        let gatewayPlan = entry.plan(
            vm: VMID(rawValue: "vm-fw-0"), macAddress: "02:00:00:00:00:01",
            helpersFolder: rig.home, sandboxFolder: rig.home, rulesFolder: rig.home)
        #expect(gatewayPlan.blockRanges == entry.blockRanges)
        #expect(gatewayPlan.injectorConfig.blockRanges == entry.blockRanges.count)
        await rig.remove()
    }

    /// The document of a server as the daemon takes it, then a person who tries to open everything
    /// again in the settings. The host, the address range and the country stay closed in what the
    /// gateway of a new run is given.
    @Test func whatTheServerClosesNobodyOpensAgain() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-fw-server-\(UUID().uuidString)", isDirectory: true)
        let settings = home.appendingPathComponent(".aviary", isDirectory: true)
        try FileManager.default.createDirectory(at: settings, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let server = ServerPolicyStore(folder: home.path + "/server", marks: Marks())
        let document = Data(
            """
            schema: 1
            kind: Policy
            id: acme
            version: 1
            force:
              run:
                network:
                  deny: [closed.example.com]
                  blockAddresses: [198.51.100.0/24]
                  blockCountries: [RU]
            """.utf8)
        _ = try server.take(address: ServerDefaults.address, bytes: document, fetchedAt: 7)
        try Data(
            """
            schema: 1
            kind: Global
            run:
              network:
                mode: open
                deny: []
                blockAddresses: []
                blockCountries: []
                allow:
                  - {id: mine, host: closed.example.com}
            """.utf8
        ).write(to: settings.appendingPathComponent("config.yaml"))
        let loader = ConfigLoader(
            homeDirectory: home.path, root: ConfigRoot(path: settings.path),
            fileSystem: LocalConfigFileSystem(), physicalMemory: 16 << 30,
            clock: { Date(timeIntervalSince1970: 0) }, serverPolicy: server)
        let resolved = try RunConfigResolver(physicalMemory: 16 << 30).resolve(
            loader.load(), projectFolder: nil)
        #expect(resolved.policyStamp?.source == .server)
        let network = try #require(resolved.config.run.network)
        #expect(network.allow?.contains { $0.host == "closed.example.com" } == true)
        let plan = try RunNetworkPlan.make(network, agentCredentials: [])

        let rig = try await GatewayRig()
        let run = RunID(generator: ULIDGenerator())
        _ = try await Self.gateways(rig, table: Self.realTable()).prepare(
            plan, run: run, agentCredentials: [], handlers: Self.handlers)
        let entry = try #require(rig.plans.claim(.run(run), vm: VMID(rawValue: "vm-fw-3")))
        #expect(entry.deny.contains("closed.example.com"))
        #expect(entry.blockRanges.contains { $0.reason != .country && $0.from == "198.51.100.0" })
        #expect(entry.blockRanges.contains { $0.reason == .country && $0.country == "RU" })
        await rig.remove()
    }

    private final class Marks: ServerPolicyMarkStore {
        let service = "com.example.mark-of-a-test"
        private let data = Mutex<Data?>(nil)
        func read() throws -> Data? { data.withLock { $0 } }
        func write(_ data: Data) throws { self.data.withLock { $0 = data } }
    }

    @Test func missingTableFailsTheStartWhenACountryIsBlocked() async throws {
        let rig = try await GatewayRig()
        let gateways = Self.gateways(
            rig, table: rig.home.appendingPathComponent("no-such-folder/geoip.bin"))
        let run = RunID(generator: ULIDGenerator())
        let plan = RunNetworkPlan(mode: .allowlist, blockCountries: ["KP"])
        await #expect {
            _ = try await gateways.prepare(
                plan, run: run, agentCredentials: [], handlers: Self.handlers)
        } throws: {
            let error = $0 as? AviaryError
            return error?.code == .configInvalid && error?.message.contains("KP") == true
        }
        #expect(!rig.plans.contains(.run(run)))
        await rig.remove()
    }

    @Test func emptyCountryListNeedsNoTable() async throws {
        let rig = try await GatewayRig()
        let gateways = Self.gateways(
            rig, table: rig.home.appendingPathComponent("no-such-folder/geoip.bin"))
        let run = RunID(generator: ULIDGenerator())
        let plan = RunNetworkPlan(mode: .allowlist, blockAddresses: ["1.2.3.0/24"])
        _ = try await gateways.prepare(
            plan, run: run, agentCredentials: [], handlers: Self.handlers)
        let entry = try #require(rig.plans.claim(.run(run), vm: VMID(rawValue: "vm-fw-1")))
        #expect(
            entry.blockRanges == [
                GatewayBlockRange(from: "1.2.3.0", to: "1.2.3.255", reason: .address)
            ])
        await rig.remove()
    }

    @Test func realTableBlocksNorthKorea() async throws {
        let rig = try await GatewayRig()
        let gateways = Self.gateways(rig, table: Self.realTable())
        let run = RunID(generator: ULIDGenerator())
        let plan = RunNetworkPlan(mode: .allowlist, blockCountries: ["KP"])
        _ = try await gateways.prepare(
            plan, run: run, agentCredentials: [], handlers: Self.handlers)
        let entry = try #require(rig.plans.claim(.run(run), vm: VMID(rawValue: "vm-fw-2")))
        #expect(!entry.blockRanges.isEmpty)
        #expect(entry.blockRanges.allSatisfy { $0.reason == .country && $0.country == "KP" })
        let table = try #require(GeoTable(data: try Data(contentsOf: Self.realTable())))
        #expect(entry.blockRanges.map(\.from) == table.ranges(for: ["KP"]).map(\.firstText))
        await rig.remove()
    }
}
