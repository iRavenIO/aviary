import Foundation
import Testing

@testable import AviaryKit

/// The further folders of `configureRun` (ruling L5 of M5 wave 12, guest protocol 4).
@Suite struct GuestVolumesTests {
    private static func run(_ volumes: [RunVolume]) -> ConfigureRun {
        var run = GuestFixtures.configureRun
        run.volumes = volumes
        return run
    }

    private static func volume(_ n: Int, _ path: String) -> RunVolume {
        RunVolume(subpath: ConfigureRun.volumeSubpath(n - 1), mountPath: path)
    }

    private static func text(_ run: ConfigureRun) throws -> String {
        String(decoding: try HostControlMessage.configureRun(run).payload(), as: UTF8.self)
    }

    @Test func roundTrip() throws {
        let run = Self.run([
            Self.volume(1, "/Users/dev/shared/lib"), Self.volume(2, "/Volumes/data/ref"),
        ])
        let payload = try HostControlMessage.configureRun(run).payload()
        #expect(try HostControlMessage.decode(payload: payload) == .configureRun(run))
        #expect(try Self.text(run).contains("\"subpath\":\"volumes/2\""))
    }

    /// No further folder: no field, so a guest of protocol 3 reads the message.
    @Test func noVolumesSendsNoField() throws {
        #expect(try !Self.text(GuestFixtures.configureRun).contains("volumes"))
        let payload = try HostControlMessage.configureRun(GuestFixtures.configureRun).payload()
        #expect(
            try HostControlMessage.decode(payload: payload)
                == .configureRun(GuestFixtures.configureRun))
    }

    @Test func everyGuardRefuses() {
        let nine = (1...9).map { Self.volume($0, "/Users/dev/v\($0)") }
        let cases: [String: [RunVolume]] = [
            "nine entries": nine,
            "not absolute": [Self.volume(1, "Users/dev/lib")],
            "dot dot": [Self.volume(1, "/Users/dev/../etc")],
            "trailing slash": [Self.volume(1, "/Users/dev/lib/")],
            "root": [Self.volume(1, "/")],
            "the workspace": [Self.volume(1, "/Users/dev/projects/demo")],
            "inside the workspace": [Self.volume(1, "/Users/dev/projects/demo/x")],
            "holds the workspace": [Self.volume(1, "/Users/dev")],
            "duplicate": [Self.volume(1, "/Users/x/a"), Self.volume(2, "/Users/x/a")],
            "nested": [Self.volume(1, "/Users/x/a"), Self.volume(2, "/Users/x/a/b")],
            "under usr": [Self.volume(1, "/usr/local/x")],
            "the share": [Self.volume(1, "/mnt/share/workspace")],
            "guest state": [Self.volume(1, "/var/lib/aviary/x")],
            "the home": [Self.volume(1, "/home/agent/x")],
            "sub-folder outside": [RunVolume(subpath: "workspace", mountPath: "/Users/x/a")],
            "sub-folder escape": [
                RunVolume(subpath: "volumes/../workspace", mountPath: "/Users/x/a")
            ],
            "sub-folder zero": [RunVolume(subpath: "volumes/0", mountPath: "/Users/x/a")],
            "sub-folder order": [Self.volume(2, "/Users/x/a"), Self.volume(1, "/Users/x/b")],
            "newline": [Self.volume(1, "/Users/x/a\nb")],
        ]
        for (what, volumes) in cases {
            #expect(throws: AviaryError.self, "\(what)") {
                _ = try HostControlMessage.configureRun(Self.run(volumes)).payload()
            }
        }
        #expect(throws: Never.self) {
            _ = try HostControlMessage.configureRun(Self.run(Array(nine.prefix(8)))).payload()
        }
    }

    /// Hostile wire forms that `payload()` never makes.
    @Test func hostileWireIsRefused() throws {
        let good = try Self.text(Self.run([Self.volume(1, "/Users/x/a")]))
        let entry = "{\"mountPath\":\"/Users/x/a\",\"subpath\":\"volumes/1\"}"
        try #require(good.contains(entry))
        let nine = Array(repeating: entry, count: 9).joined(separator: ",")
        let forms: [String: String] = [
            "empty list": good.replacingOccurrences(of: "[\(entry)]", with: "[]"),
            "null": good.replacingOccurrences(of: "[\(entry)]", with: "null"),
            "extra field": good.replacingOccurrences(
                of: entry,
                with: "{\"mountPath\":\"/Users/x/a\",\"subpath\":\"volumes/1\",\"rw\":true}"),
            "missing subpath": good.replacingOccurrences(
                of: entry, with: "{\"mountPath\":\"/Users/x/a\"}"),
            "escape": good.replacingOccurrences(
                of: entry,
                with: "{\"mountPath\":\"/Users/x/a\",\"subpath\":\"volumes/../../etc\"}"),
            "nine": good.replacingOccurrences(of: entry, with: nine),
        ]
        for (what, wire) in forms {
            #expect(wire != good, "\(what)")
            #expect(throws: AviaryError.self, "\(what)") {
                _ = try HostControlMessage.decode(payload: Array(wire.utf8))
            }
        }
    }

    @Test func mountPathRule() {
        for path in [
            "/", "/usr", "/usr/local/x", "/mnt", "/home/agent", "/home", "/tmp", "/tmp/x", "/var",
            "/var/run/x", "/var/folders/x", "/opt", "/opt/nodejs", "/x/../usr", "/a/./../etc/y",
            "/x/..",
        ] {
            #expect(ConfigureRun.mountPathRefusal(path, home: "/home/agent") != nil, "\(path)")
        }
        for path in ["/Users/x", "/usrx", "/varx/a", "/optional", "/tmpx", "/Volumes/a"] {
            #expect(ConfigureRun.mountPathRefusal(path, home: "/home/agent") == nil, "\(path)")
        }
        #expect(!ConfigureRun.overlaps("/a/bc", "/a/b"))
        #expect(ConfigureRun.overlaps("/a/b/c", "/a/b"))
        // The Swift list is the Go list (guest/linux/internal/proto/run.go).
        #expect(ConfigureRun.refusedMountRoots.count == 13)
        #expect(ConfigureRun.volumeRefusedMountRoots == ["/opt", "/tmp", "/var"])
        #expect(ConfigureRun.overlaps("/a/./b/../b/c", "/a/b"))
        #expect(ConfigureRun.maxVolumes == 8)
    }
}
