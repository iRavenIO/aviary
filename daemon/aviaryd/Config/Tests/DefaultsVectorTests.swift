import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// `tests/fixtures/defaults-vectors/built-in.json`: what the Swift code reads from
/// `shared/defaults` and the country table, for `go/defaults` to give the same.
/// `AVIARY_WRITE_VECTORS=1` writes the file in place of comparing it.
struct DefaultsVectorTests {
    static let root = PolicyVectors.root
    static let file = root.appendingPathComponent("tests/fixtures/defaults-vectors/built-in.json")

    static func plain(_ node: ConfigNode) -> Any {
        switch node.value {
        case .null: NSNull()
        case .bool(let value): value
        case .int(let value): value
        case .float(let value): value
        case .string(let value): value
        case .sequence(let items): items.map(plain)
        case .mapping(let entries):
            Dictionary(uniqueKeysWithValues: entries.map { ($0.key, plain($0.value)) })
        }
    }

    private func answer() throws -> Data {
        let memories: [UInt64] = [8, 16, 64].map { $0 << 30 }
        let geo = try #require(
            GeoTable(
                data: Data(
                    contentsOf: Self.root.appendingPathComponent(
                        "apps/Aviary/DesignSystem/Colors.xcassets/GeoIP.dataset/geoip.bin"))))
        let blocked = geo.ranges(for: Set(BuiltInLists.blockedCountries))
        let asked = ["1.1.1.1", "8.8.8.8", "10.0.0.1", "2001:4860:4860::8888", "::ffff:8.8.4.4"]
        let value: [String: Any] = [
            "trees": memories.map {
                [
                    "physicalMemory": $0,
                    "builtIn": Self.plain(BuiltInDefaults.tree(physicalMemory: $0)),
                    "v1": Self.plain(V1Defaults.tree(physicalMemory: $0)),
                ]
            },
            "profiles": Dictionary(
                uniqueKeysWithValues: SecurityProfile.allCases.map { profile in
                    (
                        profile.rawValue,
                        Dictionary(
                            uniqueKeysWithValues: profile.expansion.map {
                                ($0.key.description, $0.value)
                            })
                    )
                }),
            "bundledAgents": V1Defaults.bundledAgentIDs,
            "protected": BuiltInLists.protectedDefaults.map {
                [$0.pattern, $0.group.rawValue, $0.directMountOnly] as [Any]
            },
            "excludes": BuiltInLists.excludes.map {
                [$0.pattern, $0.exceptions, $0.onlyWithAuthToken] as [Any]
            },
            "geo": [
                "label": geo.label,
                "codes": geo.codes,
                "lookups": asked.map { [$0, geo.country(forAddress: $0) ?? ""] },
                "blockedRanges": blocked.map { [$0.firstText, $0.lastText, $0.code] },
            ] as [String: Any],
        ]
        return try JSONSerialization.data(
            withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            + Data("\n".utf8)
    }

    @Test func theCodeStillWritesTheVectors() throws {
        let data = try answer()
        if PolicyVectors.writes {
            try data.write(to: Self.file)
            return
        }
        #expect(try Data(contentsOf: Self.file) == data, "run make vectors-write and review")
    }

    /// The text compiled into the programs is the file `go/defaults` reads.
    @Test func theCompiledTextIsTheSharedFile() throws {
        let text = try String(
            contentsOf: Self.root.appendingPathComponent("shared/defaults/defaults.json"),
            encoding: .utf8)
        if PolicyVectors.writes {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false).dropLast()
            let body = lines.map { "        \($0)\n" }.joined()
            let source = """
                // The text of shared/defaults/defaults.json. After a change of that file run
                // AVIARY_WRITE_VECTORS=1 swift test --filter '^AviaryConfigTests\\.DefaultsVectorTests/'

                enum DefaultsData {
                    static let json = #\"\"\"

                """
            try (source + body + "        \"\"\"#\n}\n").write(
                to: Self.root.appendingPathComponent(
                    "daemon/aviaryd/Config/Generated/DefaultsData.swift"),
                atomically: true, encoding: .utf8)
            return
        }
        #expect(DefaultsData.json + "\n" == text, "run make vectors-write and build again")
    }

    @Test func aDamagedTextIsRefused() throws {
        let text = DefaultsData.json
        _ = try BuiltInData(text: text)
        for damaged in [
            "", "{}", String(text.prefix(200)),
            text.replacingOccurrences(of: "\"excludes\"", with: "\"excluded\""),
            text.replacingOccurrences(of: "\"dependency locks\"", with: "\"other\""),
            text.replacingOccurrences(of: "\"direct\": {", with: "\"indirect\": {"),
        ] {
            #expect(throws: (any Error).self) { try BuiltInData(text: damaged) }
        }
    }
}
