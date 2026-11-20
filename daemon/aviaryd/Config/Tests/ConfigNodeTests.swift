import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

@Suite struct ConfigNodeTests {
    typealias B = NodeBuilder

    /// run:
    ///   network:
    ///     mode: allowlist
    ///     allow:
    ///       - host: a.example
    ///       - host: b.example
    ///   memory: 6
    static func sample() -> ConfigNode {
        B.mapping([
            B.entry(
                "run",
                B.mapping(
                    [
                        B.entry(
                            "network",
                            B.mapping(
                                [
                                    B.entry(
                                        "mode", B.string("allowlist", at: B.mark(3, 11)),
                                        keyAt: B.mark(3, 5)),
                                    B.entry(
                                        "allow",
                                        B.sequence([
                                            B.mapping([
                                                B.entry(
                                                    "host",
                                                    B.string("a.example", at: B.mark(5, 15)),
                                                    keyAt: B.mark(5, 9))
                                            ]),
                                            B.mapping([
                                                B.entry(
                                                    "host",
                                                    B.string("b.example", at: B.mark(6, 15)),
                                                    keyAt: B.mark(6, 9))
                                            ]),
                                        ]),
                                        keyAt: B.mark(4, 5)),
                                ], at: B.mark(3, 5)),
                            keyAt: B.mark(2, 3)),
                        B.entry("memory", B.int(6, at: B.mark(7, 11)), keyAt: B.mark(7, 3)),
                    ], at: B.mark(2, 3)),
                keyAt: B.mark(1, 1))
        ])
    }

    @Test func lookupByKeyPathReturnsNodeAndMarks() throws {
        let root = Self.sample()
        let found = try #require(root.locate(try KeyPath(parsing: "run.network.mode")))
        #expect(found.node.string == "allowlist")
        #expect(found.valueMark == B.mark(3, 11))
        #expect(found.keyMark == B.mark(3, 5))
        #expect(found.valueMark.description == "/test/config.yaml:3:11")
    }

    @Test func lookupThroughSequence() throws {
        let root = Self.sample()
        let host = try #require(root.locate(try KeyPath(parsing: "run.network.allow[1].host")))
        #expect(host.node.string == "b.example")
        #expect(host.valueMark == B.mark(6, 15))
        let element = try #require(root.locate(try KeyPath(parsing: "run.network.allow[0]")))
        #expect(element.keyMark == nil)
        #expect(root.mark(at: try KeyPath(parsing: "run.memory")) == B.mark(7, 11))
    }

    @Test func missingAndMismatchedStepsGiveNil() throws {
        let root = Self.sample()
        for text in [
            "nope", "run.nope", "run.network.allow[2]", "run.network.allow.host", "run.memory.x",
            "run[0]", "run.network.mode[0]",
        ] {
            #expect(root.locate(try KeyPath(parsing: text)) == nil, "\(text)")
        }
    }

    @Test func rootLookup() {
        let root = Self.sample()
        let found = root.locate(KeyPath())
        #expect(found?.node == root)
        #expect(found?.keyMark == nil)
    }

    @Test func nearestNodeForMissingKeys() throws {
        let root = Self.sample()
        let path = try KeyPath(parsing: "run.network.allow[0].port")
        let near = root.locateNearest(path)
        #expect(near.matched == 4)
        #expect(near.located.node.keys == ["host"])
        #expect(near.located.valueMark == B.mark(5, 9))
        let far = root.locateNearest(try KeyPath(parsing: "zzz.yyy"))
        #expect(far.matched == 0)
        #expect(far.located.node == root)
    }

    @Test func keysKeepFileOrder() {
        let node = B.mapping([
            B.entry("zebra", B.int(1)), B.entry("apple", B.int(2)), B.entry("mango", B.int(3)),
        ])
        #expect(node.keys == ["zebra", "apple", "mango"])
        var seen: [String] = []
        node.walk { path, _ in seen.append(path.description) }
        #expect(seen == ["", "zebra", "apple", "mango"])
    }

    @Test func marksSurviveWalking() throws {
        let root = Self.sample()
        var marks: [String: SourceMark] = [:]
        var keyMarks: [String: SourceMark] = [:]
        root.walk { path, located in
            marks[path.description] = located.valueMark
            if let k = located.keyMark { keyMarks[path.description] = k }
        }
        #expect(marks["run.network.mode"] == B.mark(3, 11))
        #expect(keyMarks["run.network.mode"] == B.mark(3, 5))
        #expect(keyMarks["run.network.allow[1].host"] == B.mark(6, 9))
        #expect(keyMarks["run.network.allow[1]"] == nil)
        #expect(marks.count == 10)
    }

    @Test func typedAccessors() {
        #expect(B.bool(true).bool == true)
        #expect(B.int(3).int == 3)
        #expect(B.int(3).double == 3.0)
        #expect(B.float(1.5).double == 1.5)
        #expect(B.float(1.5).int == nil)
        #expect(B.string("s").string == "s")
        #expect(B.null().isNull)
        #expect(B.string("s").int == nil)
        #expect(B.int(1).keys.isEmpty)
        #expect(B.int(1)["x"] == nil)
        #expect(B.sequence([B.int(1)])[index: 5] == nil)
        #expect(B.string("s").typeDescription == "a string")
        #expect(Self.sample().typeDescription == "a mapping")
    }

    /// A number whose fraction is zero reads as its integer, as in the schema pass (finding H1).
    @Test func wholeNumbers() {
        #expect(B.int(3).wholeNumber == 3)
        #expect(B.float(2.0).wholeNumber == 2)
        #expect(B.float(-0.0).wholeNumber == 0)
        #expect(B.float(2.5).wholeNumber == nil)
        #expect(B.float(.infinity).wholeNumber == nil)
        #expect(B.float(.nan).wholeNumber == nil)
        #expect(B.float(1e300).wholeNumber == nil)
        #expect(B.string("2").wholeNumber == nil)
        #expect(B.bool(true).wholeNumber == nil)
    }

    @Test func equalityIgnoringMarks() throws {
        let a = B.mapping([B.entry("x", B.int(1, at: B.mark(1, 4))), B.entry("y", B.string("s"))])
        let b = B.mapping([B.entry("x", B.int(1, at: B.mark(9, 9))), B.entry("y", B.string("s"))])
        let swapped = B.mapping([B.entry("y", B.string("s")), B.entry("x", B.int(1))])
        #expect(a != b)
        #expect(a.isEqualIgnoringMarks(to: b))
        #expect(!a.isEqualIgnoringMarks(to: swapped))
    }

    @Test func jsonBuilderGivesTypesAndSyntheticMarks() throws {
        let node = try B.json(
            #"{"b": [1, 2.5, true, null, "s"], "a": {"n": 7}}"#, file: "/x/y.yaml")
        #expect(node.keys == ["a", "b"])
        #expect(node["a"]?["n"]?.int == 7)
        let list = try #require(node["b"]?.sequence)
        #expect(list[0].int == 1)
        #expect(list[1].double == 2.5)
        #expect(list[1].int == nil)
        #expect(list[2].bool == true)
        #expect(list[3].isNull)
        #expect(list[4].string == "s")
        var lines: [Int] = []
        node.walk { _, located in
            #expect(located.valueMark.file == "/x/y.yaml")
            lines.append(located.valueMark.line)
        }
        #expect(Set(lines).count == lines.count)
    }

    @Test func documentHashesRawBytes() throws {
        let url = URL(fileURLWithPath: "/test/config.yaml")
        let data = Data("run: {}\n".utf8)
        let doc = ConfigDocument(fileURL: url, root: B.mapping([]), rawText: data)
        #expect(doc.textHash == ContentHash.sha256Hex(data))
        #expect(doc.textHash.count == 64)
        let other = ConfigDocument(
            fileURL: url, root: B.mapping([]), rawText: Data("run: {} \n".utf8))
        #expect(doc.textHash != other.textHash)
        #expect(doc.node(at: KeyPath(keys: "run")) == nil)
        #expect(ConfigDocument.maximumFileBytes == 1024 * 1024)
    }
}
