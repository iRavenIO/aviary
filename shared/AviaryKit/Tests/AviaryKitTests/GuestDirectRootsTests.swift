import Foundation
import Testing

@testable import AviaryKit

/// `directRoots` in `configureRun` (desktop SSH plan, D5a), checked as the guest checks it.
@Suite struct GuestDirectRootsTests {
    private static let roots = [
        DirectRootMount(subpath: "root0", mountPath: "/Users/dev/code"),
        DirectRootMount(subpath: "root1", mountPath: "/Users/dev/notes"),
    ]

    private func run(_ roots: [DirectRootMount]?, _ change: (inout ConfigureRun) -> Void = { _ in })
        -> ConfigureRun
    {
        var run = GuestFixtures.configureRun
        run.filesystemMode = .direct
        run.vmLocalFolders = []
        if let roots {
            run.directRoots = roots
            run.mountPath = roots.first?.mountPath ?? run.mountPath
            run.workingFolder = run.mountPath
        }
        change(&run)
        return run
    }

    private func refused(_ run: ConfigureRun, _ comment: String) {
        #expect(throws: AviaryError.self, "\(comment)") { try run.asMessage.payload() }
    }

    @Test func rootsAreWrittenOnlyWhenSetAndRoundTrip() throws {
        let without = try run(nil).asMessage.payload()
        #expect(!String(decoding: without, as: UTF8.self).contains("directRoots"))
        #expect(try HostControlMessage.decode(payload: without) == run(nil).asMessage)
        let with = try run(Self.roots).asMessage.payload()
        let text = String(decoding: with, as: UTF8.self)
        #expect(text.contains("\"directRoots\":["))
        #expect(try HostControlMessage.decode(payload: with) == run(Self.roots).asMessage)
    }

    @Test func theProtocolCommentNumbers() {
        #expect(ConfigureRun.maxDirectRoots == 32)
        #expect(ConfigureRun.directRootSubpath(0) == "root0")
        #expect(ConfigureRun.directRootSubpath(31) == "root31")
        #expect(GuestProtocol.current >= GuestProtocol.firstSSHProtocol)
    }

    @Test func theLimitIsAcceptedAndOneMoreIsRefused() throws {
        func many(_ n: Int) -> [DirectRootMount] {
            (0..<n).map {
                DirectRootMount(subpath: "root\($0)", mountPath: "/Users/dev/r\($0)")
            }
        }
        _ = try run(many(32)).asMessage.payload()
        refused(run(many(33)), "33 roots")
    }

    /// Negative: each refused form, by the writer.
    @Test func writerRefusals() {
        let good = Self.roots
        func with(_ mount: String, at index: Int = 1) -> [DirectRootMount] {
            var list = good
            list[index].mountPath = mount
            return list
        }
        for (path, why) in [
            ("relative/dir", "not absolute"), ("/Users/dev/a/../b", "a .. part"),
            ("/Users/dev/./a", "a . part"), ("/Users/dev//a", "an empty part"),
            ("/Users/dev/a/", "a trailing slash"), ("/Users", "no folder below /Users"),
            ("/Users/", "just the base"), ("/etc/ssh", "outside /Users"),
            ("/Usersx/dev/a", "a name that only starts like /Users"),
            ("/Users/dev/code", "the same as the first"),
            ("/Users/dev/code/sub", "inside the first"), ("/Users/dev", "holding the first"),
            ("/Users/dev/a\u{0}b", "a NUL"), ("/Users/dev/a\nb", "a line break"),
        ] {
            refused(run(with(path)), why)
        }
        refused(run(good) { $0.directRoots[1].subpath = "root2" }, "a wrong sub-folder")
        refused(run(good) { $0.directRoots[0].subpath = "root1" }, "a wrong first sub-folder")
        refused(run(good) { $0.directRoots[1].subpath = "workspace" }, "workspace as sub-folder")
        refused(run(good) { $0.directRoots[1].subpath = "../root1" }, "a path in the sub-folder")
    }

    /// Negative: the rules that tie the roots to the rest of the message.
    @Test func tyingRefusals() {
        refused(run(Self.roots) { $0.filesystemMode = .isolated }, "not a direct run")
        refused(
            run(Self.roots) { $0.mountPath = "/Users/dev/notes" }, "mountPath is not the first root"
        )
        refused(
            run(Self.roots) { $0.workingFolder = "/Users/dev/other" }, "working folder in no root")
        refused(
            run(Self.roots) { $0.workingFolder = "/Users/dev/codex" },
            "working folder shares only a name prefix")
        refused(
            run(Self.roots) {
                $0.volumes = [RunVolume(subpath: "volumes/1", mountPath: "/Users/dev/vol")]
            }, "volumes beside roots")
        refused(run(Self.roots) { $0.vmLocalFolders = ["node_modules"] }, "a VM-local folder")
        // A working folder in the second root is allowed.
        #expect(
            throws: Never.self,
            "second root"
        ) {
            _ = try run(Self.roots) { $0.workingFolder = "/Users/dev/notes/sub" }.asMessage
                .payload()
        }
    }

    private static let writableRoots = [
        DirectRootMount(
            subpath: "root0", mountPath: "/Users/dev/code",
            writable: ["/Users/dev/code", "/Users/dev/code/app"]),
        DirectRootMount(subpath: "root1", mountPath: "/Users/dev/notes"),
    ]

    @Test func writableFoldersRoundTripAndAreWrittenOnlyWhenSet() throws {
        let with = try run(Self.writableRoots).asMessage.payload()
        let text = String(decoding: with, as: UTF8.self)
        #expect(text.contains("\"writable\":[\"/Users/dev/code\",\"/Users/dev/code/app\"]"))
        #expect(try HostControlMessage.decode(payload: with) == run(Self.writableRoots).asMessage)
        var empty = Self.roots
        empty[0].writable = []
        let none = String(decoding: try run(empty).asMessage.payload(), as: UTF8.self)
        #expect(!none.contains("writable"))
        let sixtyFour = (0..<64).map { "/Users/dev/code/d\($0)" }
        var many = Self.roots
        many[0].writable = sixtyFour
        _ = try run(many).asMessage.payload()
    }

    /// Negative: a writable folder outside its root, unclean, or too many, by the writer and
    /// by the reader.
    @Test func writableRefusals() throws {
        func refusedWith(_ folders: [String], _ why: String) {
            var list = Self.roots
            list[0].writable = folders
            refused(run(list), why)
        }
        for (folder, why) in [
            ("/Users/dev/other", "outside the root"), ("/Users/dev/codex", "a name prefix only"),
            ("/Users/dev", "above the root"), ("/Users/dev/notes", "in another root"),
            ("/Users/dev/code/../notes", "a .. part"), ("relative", "relative"),
            ("/Users/dev/code/", "a trailing slash"), ("/Users/dev/code/a\nb", "a line break"),
        ] {
            refusedWith([folder], why)
        }
        refusedWith((0..<65).map { "/Users/dev/code/d\($0)" }, "65 folders")
        let text = String(
            decoding: try run(Self.writableRoots).asMessage.payload(), as: UTF8.self)
        for (from, to, why) in [
            (
                "\"writable\":[\"/Users/dev/code\",\"/Users/dev/code/app\"]", "\"writable\":[]",
                "empty"
            ),
            (
                "\"writable\":[\"/Users/dev/code\",\"/Users/dev/code/app\"]",
                "\"writable\":[\"/etc\"]", "outside"
            ),
            (
                "\"writable\":[\"/Users/dev/code\",\"/Users/dev/code/app\"]",
                "\"writable\":\"/Users/dev/code\"", "a string"
            ),
        ] {
            let changed = text.replacingOccurrences(of: from, with: to)
            #expect(changed != text)
            #expect(throws: AviaryError.self, "\(why)") {
                try HostControlMessage.decode(payload: Array(changed.utf8))
            }
        }
    }

    /// Negative: the reader refuses an empty list, a bad entry and extra names.
    @Test func readerRefusals() throws {
        let text = String(decoding: try run(Self.roots).asMessage.payload(), as: UTF8.self)
        let list = text.range(of: "\"directRoots\":[")!
        let end = text[list.upperBound...].range(of: "]")!
        let original = String(text[list.lowerBound..<end.upperBound])
        for (replacement, comment) in [
            ("\"directRoots\":[]", "an empty list"),
            ("\"directRoots\":{}", "an object"),
            ("\"directRoots\":[\"/Users/dev/code\"]", "a string entry"),
            (
                "\"directRoots\":[{\"subpath\":\"root0\",\"mountPath\":\"/Users/dev/code\",\"x\":1}]",
                "an extra name"
            ),
            ("\"directRoots\":[{\"subpath\":\"root0\"}]", "no mountPath"),
            ("\"directRoots\":[{\"subpath\":\"root0\",\"mountPath\":\"/etc\"}]", "outside /Users"),
        ] {
            let changed = text.replacingOccurrences(of: original, with: replacement)
            #expect(changed != text)
            #expect(throws: AviaryError.self, "\(comment)") {
                try HostControlMessage.decode(payload: Array(changed.utf8))
            }
        }
    }
}
