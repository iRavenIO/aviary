import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// The three facts of each key a policy may name: where it applies, whose key it
/// is, and which of two values is the stricter one.
@Suite struct PolicyKeyFactsTests {
    static let all = ConfigKind.allCases.flatMap { ConfigKeyTable.keys(for: $0) }

    @Test func everyKeyOfAPolicyHasTheThreeFacts() {
        for key in Self.all where key.policyClass == .policy {
            #expect(key.applies != nil, "\(key.path): where it applies")
            #expect(key.part != nil, "\(key.path): run or agent")
            #expect(key.order != nil, "\(key.path): its order")
            #expect(key.orderReason?.isEmpty == false, "\(key.path): the reason")
        }
        for key in Self.all where key.policyClass != .policy {
            #expect(
                key.applies == nil && key.part == nil && key.order == nil
                    && key.orderReason == nil, "\(key.path)")
        }
    }

    /// `run.x` of the Global file, of a project and of one agent, and `force.run.x` are one key.
    @Test func aKeyHasTheSameFactsInEveryKind() {
        var seen: [String: ConfigKeyInfo] = [:]
        for key in Self.all where key.policyClass == .policy {
            var path = key.path
            for head in ["force.", "defaults.", "agents.*."] where path.hasPrefix(head) {
                if head == "agents.*.", !path.hasPrefix("agents.*.run.") { continue }
                path = String(path.dropFirst(head.count))
            }
            guard let first = seen[path] else {
                seen[path] = key
                continue
            }
            #expect(
                first.applies == key.applies && first.part == key.part
                    && first.order == key.order && first.orderReason == key.orderReason,
                "\(key.path)")
        }
    }

    /// What the order of a value key says about a pair, for the statements below.
    private static func stricter(_ path: String, _ a: JSONValue, _ b: JSONValue) -> JSONValue? {
        guard case .chains(let chains)? = all.first(where: { $0.path == path })?.order else {
            return nil
        }
        for chain in chains {
            if let i = chain.firstIndex(of: a), let j = chain.firstIndex(of: b) {
                return i <= j ? a : b
            }
        }
        return nil
    }

    /// The mode agent-mcp opens ports of the Mac that no other mode opens, so no value but
    /// `blocked` may be called stricter or more open than it.
    @Test func theNetworkModeIsOnlyPartlyOrdered() {
        let mode = "run.network.mode"
        #expect(Self.stricter(mode, "open", "allowlist") == "allowlist")
        #expect(Self.stricter(mode, "agent-mcp", "blocked") == "blocked")
        #expect(Self.stricter(mode, "agent-mcp", "allowlist") == nil)
        #expect(Self.stricter(mode, "open", "agent-mcp") == nil)
        let way = "mcp.servers.*.way"
        #expect(Self.stricter(way, "copy", "off") == "off")
        #expect(Self.stricter(way, "copy", "connect") == nil)
    }

    /// The chain of the profiles agrees with the keys each profile sets.
    @Test func theProfilesAreOrderedAsTheirKeysAre() throws {
        let names = ["strict", "open-network", "direct", "full-access"]
        for (open, name) in names.enumerated() {
            for strict in names[..<open] {
                let first = Self.stricter("run.profile", .string(name), .string(strict))
                #expect(first == .string(strict))
                let a = try #require(SecurityProfile(rawValue: strict)).dimensions
                let b = try #require(SecurityProfile(rawValue: name)).dimensions
                for (path, x, y) in [
                    ("run.filesystem.mode", a.filesystemMode.rawValue, b.filesystemMode.rawValue),
                    ("run.network.mode", a.networkMode.rawValue, b.networkMode.rawValue),
                ] where x != y {
                    #expect(Self.stricter(path, .string(y), .string(x)) == .string(x), "\(name)")
                }
                #expect(!(a.guestUser == .root && b.guestUser != .root))
            }
        }
    }

    /// The report of a forced key that means nothing in a place changes no fold and no lock.
    @Test func onAMacNothingIsReported() {
        for key in Self.all where key.policyClass == .policy {
            #expect(key.hasMeaning(in: .mac), "\(key.path): a Mac has every key of today")
        }
    }
}
