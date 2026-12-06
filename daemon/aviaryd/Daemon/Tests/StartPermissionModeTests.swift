import AviaryKit
import AviaryStorage
import Foundation
import Testing

@testable import aviaryd

// Amendment C66, task P1: the summary names the permission mode the agent was started with,
// read from the configuration frozen at launch.

@Suite struct StartPermissionModeTests {
    private func run(_ config: RecordJSON?) -> Run {
        Run(
            id: RunID(rawValue: "run_01" + String(repeating: "S", count: 24))!,
            projectId: "p-abc123", agentId: "claude-code",
            state: .completed, cwd: "/work/p", profile: "default", filesystemMode: .isolated,
            guestUser: .agent, networkMode: .allowlist, changeApply: .manual,
            effectiveConfig: config)
    }

    private func frozen(_ skip: RecordJSON) -> RecordJSON {
        .object(["run": .object(["agent": .object(["skipPermissions": skip])])])
    }

    @Test func theFrozenSettingNamesTheStartMode() {
        #expect(DaemonAPI.startPermissionMode(of: run(frozen(.bool(true)))) == .skip)
        #expect(DaemonAPI.startPermissionMode(of: run(frozen(.bool(false)))) == .ask)
    }

    /// A run recorded without the key, or with a value that is not a Boolean, has no start
    /// mode: nothing is guessed.
    @Test func anOldOrOddRecordHasNoStartMode() {
        #expect(DaemonAPI.startPermissionMode(of: run(nil)) == nil)
        #expect(DaemonAPI.startPermissionMode(of: run(.object([:]))) == nil)
        #expect(DaemonAPI.startPermissionMode(of: run(frozen(.string("true")))) == nil)
        #expect(DaemonAPI.startPermissionMode(of: run(frozen(.int(1)))) == nil)
        #expect(
            DaemonAPI.startPermissionMode(
                of: run(.object(["run": .object(["agent": .string("x")])]))) == nil)
    }
}
