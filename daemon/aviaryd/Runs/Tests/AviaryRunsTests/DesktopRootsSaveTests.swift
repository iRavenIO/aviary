import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// D8: saving the person's list of folders for the Desktop run, and reading the list back
/// through the coordinator. The share rules are the fake workspace service's refusals.
@Suite(.serialized) struct DesktopRootsSaveTests {
    private func file(_ home: DesktopRunTests.Home) -> String { home.path + "-desktop.json" }

    private func saved(_ home: DesktopRunTests.Home) throws -> [String]? {
        guard let data = FileManager.default.contents(atPath: file(home)) else { return nil }
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return object?["roots"] as? [String]
    }

    private func save(
        _ roots: [String], _ home: DesktopRunTests.Home, refuse: Set<String> = []
    ) -> AviaryError? {
        do {
            try DesktopRun.save(
                roots: roots, setup: DesktopRunTests.setup(home),
                accept: { (path: String) throws(AviaryError) in
                    if refuse.contains(path) {
                        throw AviaryError(.shareRefused, message: "\(path) cannot be shared.")
                    }
                })
            return nil
        } catch { return error }
    }

    @Test func aListIsWrittenAndReadBack() throws {
        let home = try DesktopRunTests.Home()
        defer { try? FileManager.default.removeItem(atPath: file(home)) }
        #expect(save(["/a", "/b"], home) == nil)
        #expect(try saved(home) == ["/a", "/b"])
        let again = try DesktopRun.settingsRoots(file: file(home))
        #expect(again == ["/a", "/b"])
    }

    @Test func anEmptyListRemovesTheFile() throws {
        let home = try DesktopRunTests.Home()
        #expect(save(["/a"], home) == nil)
        #expect(save([], home) == nil)
        #expect(!FileManager.default.fileExists(atPath: file(home)))
        // With no file, an empty list is still fine.
        #expect(save([], home) == nil)
    }

    /// Negative: one refused folder refuses the whole list, with the share rules' message, and
    /// the list that was there stays.
    @Test func aRefusedFolderWritesNothing() throws {
        let home = try DesktopRunTests.Home()
        defer { try? FileManager.default.removeItem(atPath: file(home)) }
        #expect(save(["/keep"], home) == nil)
        let failure = save(["/a", "/etc"], home, refuse: ["/etc"])
        #expect(failure?.code == .shareRefused)
        #expect(failure?.message == "/etc cannot be shared.")
        #expect(try saved(home) == ["/keep"])
    }

    @Test func relativeRepeatedAndTooManyPathsAreRefused() throws {
        let home = try DesktopRunTests.Home()
        #expect(save(["relative/path"], home)?.code == .shareRefused)
        #expect(save(["/a", "/a"], home)?.code == .shareRefused)
        let many = (0...DesktopRun.maxRoots).map { "/f\($0)" }
        #expect(save(many, home)?.code == .shareRefused)
        #expect(try saved(home) == nil)
    }

    @Test func theCoordinatorReadsAndSavesTheList() async throws {
        let home = try DesktopRunTests.Home(folders: ["Sites", "Documents"])
        defer { try? FileManager.default.removeItem(atPath: file(home)) }
        let w = DesktopRunTests.world(home, first: "Sites")
        let before = try await w.coordinator.desktopRoots()
        #expect(before.custom == false)
        #expect(before.roots == ["Documents", "Sites"].map { home.path + "/" + $0 })
        let after = try await w.coordinator.setDesktopRoots([home.path + "/Sites"])
        #expect(after.custom)
        #expect(after.roots == [home.path + "/Sites"])
    }

    @Test func theCoordinatorRefusesWhatTheShareRulesRefuse() async throws {
        let home = try DesktopRunTests.Home(folders: ["Sites"])
        defer { try? FileManager.default.removeItem(atPath: file(home)) }
        let bad = home.path + "/Sites"
        let w = DesktopRunTests.world(home, first: "Sites", refuse: [bad])
        do {
            _ = try await w.coordinator.setDesktopRoots([bad])
            Issue.record("saved")
        } catch {
            #expect(error.code == .shareRefused)
        }
        #expect(!FileManager.default.fileExists(atPath: file(home)))
    }

    @Test func noSetupMeansNoDesktopRoots() async throws {
        let w = World()
        do {
            _ = try await w.coordinator.desktopRoots()
            Issue.record("answered")
        } catch {
            #expect(error.code == .invalidState)
        }
    }
}
