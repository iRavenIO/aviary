import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// The hook set `aviary-context` with Sift and an older guest.
struct LeanHookSetTests {
    typealias Level = ConfigRun.Context.Sift

    static let libexec = "/usr/local/libexec/aviary-guest hook "
    static let hookSet = Data(
        #"""
        {"hooks":{"PostToolUse":[{"matcher":"*","hooks":[{"type":"command","command":\#
        "/usr/local/libexec/aviary-guest hook cap-output","timeout":10}]}],\#
        "PreToolUse":[{"matcher":"Agent","hooks":[{"type":"command","command":\#
        "/usr/local/libexec/aviary-guest hook cap-effort","timeout":10}]},\#
        {"matcher":"Read","hooks":[{"type":"command","command":\#
        "/usr/local/libexec/aviary-guest hook read-gate","timeout":10}]}]}}
        """#.utf8)

    /// The PostToolUse groups as (matcher, command) pairs.
    static func post(_ data: Data?) throws -> [(String, String)] {
        let raw = try #require(data)
        let object = try JSONSerialization.jsonObject(with: raw) as? [String: Any]
        let hooks = object?["hooks"] as? [String: Any]
        let groups = hooks?["PostToolUse"] as? [[String: Any]] ?? []
        return groups.flatMap { group in
            (group["hooks"] as? [[String: Any]] ?? []).map {
                (group["matcher"] as? String ?? "", $0["command"] as? String ?? "")
            }
        }
    }

    /// Not set: the hook set as written, one `cap-output` for every tool.
    @Test func notSetKeepsCapOutputForEveryTool() throws {
        let out = try Self.post(ManagedRunSettings.applyingSift(nil, to: Self.hookSet))
        #expect(out.map(\.0) == ["*"])
        #expect(out.map(\.1) == [Self.libexec + "cap-output"])
    }

    /// `off`: no hook changes an output, the subagent's report included.
    @Test func offLeavesNoOutputHook() throws {
        let data = ManagedRunSettings.applyingSift(.off, to: Self.hookSet)
        #expect(try Self.post(data).isEmpty)
        let text = String(decoding: try #require(data), as: UTF8.self)
        #expect(text.contains("cap-effort") && text.contains("read-gate"))
    }

    /// `cap` and `smart`: Sift alone for every tool; `cap-output` only for the `Agent` tool,
    /// which Sift leaves alone, so the report is saved once.
    @Test func capAndSmartGiveSiftAndTheReportHookOnce() throws {
        for level in [Level.cap, .smart] {
            let data = ManagedRunSettings.applyingSift(level, to: Self.hookSet)
            let out = try Self.post(data)
            #expect(out.filter { $0.1.hasPrefix(Self.libexec + "sift") }.map(\.0) == ["*"])
            #expect(out.filter { $0.1 == Self.libexec + "cap-output" }.map(\.0) == ["Agent"])
            #expect(out.count == 2)
            // Applied twice, the set is the same: nothing is added a second time.
            #expect(try Self.post(ManagedRunSettings.applyingSift(level, to: data)).count == 2)
        }
        // Without `cap-output` in the set, Sift adds no report hook.
        let bare = try Self.post(ManagedRunSettings.applyingSift(.cap, to: nil))
        #expect(bare.map(\.1) == [Self.libexec + "sift --level cap"])
    }

    /// Security: a guest older than `firstLargeSystemFilesProtocol` has no `cap-effort` and no
    /// `read-gate`; a PreToolUse hook that exits 2 would block every `Read` and `Agent` call.
    @Test func anOlderGuestGetsNeitherNewHook() throws {
        let file = try #require(
            try ManagedRunSettings.render(
                path: "/etc/claude-code/managed-settings.json", allow: nil,
                hookSet: Self.hookSet))
        let old = GuestProtocol.firstLargeSystemFilesProtocol - 1
        let stripped = try #require(ManagedRunSettings.forGuest(file, guestProtocol: old))
        let text = String(decoding: stripped.data, as: UTF8.self)
        #expect(!text.contains("cap-effort") && !text.contains("read-gate"))
        #expect(!text.contains("PreToolUse"))
        #expect(text.contains("cap-output") && text.hasSuffix("}\n"))
        #expect(stripped.path == file.path && stripped.mode == file.mode)
        let current = ManagedRunSettings.forGuest(
            file, guestProtocol: GuestProtocol.firstLargeSystemFilesProtocol)
        #expect(current == file)
        // A file without the two hooks is sent as it is.
        let plain = try #require(
            try ManagedRunSettings.render(
                path: "/etc/claude-code/managed-settings.json", allow: ["a"], hookSet: nil))
        #expect(ManagedRunSettings.forGuest(plain, guestProtocol: old) == plain)
        #expect(ManagedRunSettings.forGuest(nil, guestProtocol: old) == nil)
    }
}
