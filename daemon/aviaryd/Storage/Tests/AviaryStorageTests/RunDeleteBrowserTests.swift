import AviaryKit
import Foundation
import Testing

@testable import AviaryStorage

/// Deleting a run removes only its own `run-` browser data scope. Temporary folders only.
@Suite struct RunDeleteBrowserTests {
    @Test func onlyTheRunScopeGoes() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-run-delete-browser-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let data = try DataFolder.open(home: home)
        let run = RunID(ulid: ULID(value: 42))
        let other = RunID(ulid: ULID(value: 43))
        let names = [
            RunDelete.browserRunScope(run), RunDelete.browserRunScope(other),
            "project-0123456789abcdef", "all",
        ]
        for name in names {
            let dir = data.browser.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: dir.appendingPathComponent("cookies.json.enc"))
        }
        #expect(RunDelete.browserRunScope(run).hasPrefix("run-"))
        #expect(RunDelete.browserRunScope(run) == RunDelete.browserRunScope(run).lowercased())
        try RunDelete.removeBrowserScope(data: data, id: run)
        let left = try FileManager.default.contentsOfDirectory(atPath: data.browser.path).sorted()
        #expect(left == names.dropFirst().sorted())
        // A second call finds nothing and does not fail.
        try RunDelete.removeBrowserScope(data: data, id: run)
    }

    /// Negative: a link put in place of the run's scope is removed itself; its target stays.
    @Test func aLinkIsNotFollowed() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-run-delete-browser-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let data = try DataFolder.open(home: home)
        let target = home.appendingPathComponent("keep", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: target.appendingPathComponent("file"))
        let run = RunID(ulid: ULID(value: 44))
        try FileManager.default.createSymbolicLink(
            at: data.browser.appendingPathComponent(RunDelete.browserRunScope(run)),
            withDestinationURL: target)
        try RunDelete.removeBrowserScope(data: data, id: run)
        #expect(FileManager.default.fileExists(atPath: target.appendingPathComponent("file").path))
    }
}
