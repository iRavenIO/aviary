import Testing

@testable import AviaryConfig

@Suite struct KeyPathTests {
    @Test func parsesKeysAndIndexes() throws {
        let path = try KeyPath(parsing: "run.network.allow[2].host")
        #expect(
            path.components == [
                .key("run"), .key("network"), .key("allow"), .index(2), .key("host"),
            ])
        #expect(path.description == "run.network.allow[2].host")
    }

    @Test func rootIsEmpty() throws {
        let root = try KeyPath(parsing: "")
        #expect(root.isRoot)
        #expect(root.description == "")
        #expect(root == KeyPath())
    }

    @Test func leadingAndNestedIndexes() throws {
        let path = try KeyPath(parsing: "[0][1].a[3]")
        #expect(path.components == [.index(0), .index(1), .key("a"), .index(3)])
        #expect(path.description == "[0][1].a[3]")
    }

    @Test func roundTripOfAwkwardKeys() throws {
        let paths: [KeyPath] = [
            KeyPath(keys: "run", "network"),
            KeyPath([.key("a.b"), .key("c")]),
            KeyPath([.key("x"), .index(0), .key("with space"), .key("")]),
            KeyPath([.key("quo\"te"), .key("back\\slash"), .key("br[a]cket")]),
            KeyPath([.key("2")]),
            KeyPath([.index(10), .index(0)]),
            KeyPath([.key("new\nline")]),
        ]
        for path in paths {
            let text = path.description
            #expect(try KeyPath(parsing: text) == path, "\(text)")
        }
    }

    @Test func quotedFormPrinting() {
        #expect(KeyPath([.key("a.b"), .key("c")]).description == "[\"a.b\"].c")
        #expect(KeyPath([.key("")]).description == "[\"\"]")
    }

    @Test(arguments: [
        "a..b", ".a", "a.", "a[", "a[x]", "a[-1]", "a[]", "a[01]", "a[1]b", "a.[0]",
        "a]", "a\"b", "a[\"x", "a[\"x\"", "a[\"x\"]b", "a[\"x\\q\"]", "a b\\c",
    ])
    func rejectsBadText(text: String) {
        #expect(throws: KeyPath.ParseError.self) { _ = try KeyPath(parsing: text) }
    }

    @Test func appendingAndParent() {
        let path = KeyPath(keys: "a").appending(index: 1).appending(key: "b")
        #expect(path.description == "a[1].b")
        #expect(path.parent.description == "a[1]")
        #expect(KeyPath().parent.isRoot)
    }
}
