import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// The guest side of a Direct mount run of several folders (desktop SSH plan, D5a): the
/// entries sent to the guest and the protocol gate.
@Suite struct DirectRootsRunTests {
    @Test func theMountsAreNumberedFromZeroAtTheMacPaths() {
        let mounts = RunCoordinator.directRootMounts([
            URL(fileURLWithPath: "/Users/dev/code"), URL(fileURLWithPath: "/Users/dev/notes"),
        ])
        #expect(
            mounts == [
                DirectRootMount(subpath: "root0", mountPath: "/Users/dev/code"),
                DirectRootMount(subpath: "root1", mountPath: "/Users/dev/notes"),
            ])
    }

    @Test func theGateAdmitsProtocol12AndNoRoots() {
        let first = GuestProtocol.firstSSHProtocol
        #expect(RunCoordinator.directRootsGate(count: 3, guestProtocol: first) == nil)
        #expect(
            RunCoordinator.directRootsGate(count: 3, guestProtocol: GuestProtocol.current) == nil)
        // A run with no roots is not affected, whatever the guest.
        #expect(RunCoordinator.directRootsGate(count: 0, guestProtocol: 0) == nil)
    }

    /// Negative: a guest older than protocol 12 never gets the roots.
    @Test func anOlderGuestIsRefused() {
        for old in [0, GuestProtocol.firstDirectProtocol, GuestProtocol.firstSSHProtocol - 1] {
            let refusal = RunCoordinator.directRootsGate(count: 1, guestProtocol: old)
            #expect(refusal?.code == .invalidState, "protocol \(old)")
        }
    }

    @Test func theMountsMakeAValidMessage() throws {
        let mounts = RunCoordinator.directRootMounts([
            URL(fileURLWithPath: "/Users/dev/code"), URL(fileURLWithPath: "/Users/dev/notes"),
        ])
        let run = ConfigureRun(
            runId: "run_01HZX3K9T2V8Q4M6N1P5R7S0AB", filesystemMode: .direct,
            mountPath: mounts[0].mountPath,
            guestUser: RunGuestUser(name: "agent", uid: 1000, gid: 1000, home: "/home/agent"),
            workingFolder: mounts[1].mountPath, environment: [:], argv: ["claude"],
            caCertificate: "", vmLocalFolders: [], homeFiles: [], directRoots: mounts)
        _ = try HostControlMessage.configureRun(run).payload()
    }
}
