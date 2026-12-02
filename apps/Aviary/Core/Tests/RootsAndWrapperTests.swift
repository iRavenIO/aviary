import Foundation
import Testing

@testable import AviaryAppCore

@Suite("PreviewRoots")
struct RootsTests {
    let home = URL(fileURLWithPath: "/Users/someone", isDirectory: true)

    @Test func defaultsAreThePreviewFolders() throws {
        let roots = try PreviewRoots.resolve(environment: [:], home: home)
        #expect(roots.configRoot.path.hasSuffix("/.aviary-preview"))
        #expect(roots.dataRoot.path.hasSuffix("/Library/Application Support/Aviary Preview"))
    }

    @Test func variablesReplaceTheDefaults() throws {
        let tmp = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let roots = try PreviewRoots.resolve(
            environment: [
                "AVIARY_ROOT": tmp.appendingPathComponent("a").path,
                "AVIARY_DATA_ROOT": tmp.appendingPathComponent("b").path,
            ], home: home)
        #expect(roots.configRoot.lastPathComponent == "a")
        #expect(roots.dataRoot.lastPathComponent == "b")
    }

    @Test func theRealFoldersAreRefused() {
        let realConfig = home.appendingPathComponent(".aviary")
        let realData = home.appendingPathComponent("Library/Application Support/Aviary")
        let fine = home.appendingPathComponent("x")
        #expect(throws: PreviewRoots.Refusal.self) {
            try PreviewRoots.resolve(environment: ["AVIARY_ROOT": realConfig.path], home: home)
        }
        #expect(throws: PreviewRoots.Refusal.self) {
            try PreviewRoots.resolve(
                environment: ["AVIARY_ROOT": realConfig.appendingPathComponent("sub").path],
                home: home)
        }
        #expect(throws: PreviewRoots.Refusal.self) {
            try PreviewRoots(configRoot: fine, dataRoot: realData, home: home)
        }
        #expect(throws: PreviewRoots.Refusal.self) {
            try PreviewRoots(
                configRoot: fine,
                dataRoot: realData.appendingPathComponent("deep/er"), home: home)
        }
        #expect(throws: PreviewRoots.Refusal.self) {
            try PreviewRoots(configRoot: home, dataRoot: fine, home: home)
        }
    }

    @Test func aSiblingNamedLikeARealFolderIsAllowed() throws {
        _ = try PreviewRoots(
            configRoot: home.appendingPathComponent(".aviary-preview"),
            dataRoot: home.appendingPathComponent("Library/Application Support/Aviary Preview"),
            home: home)
    }

    @Test func nestedRootsAreRefused() {
        #expect(throws: PreviewRoots.Refusal.self) {
            try PreviewRoots(
                configRoot: home.appendingPathComponent("x"),
                dataRoot: home.appendingPathComponent("x/data"), home: home)
        }
    }
}

@Suite("CommandWrapper")
struct WrapperTests {
    @Test func theScriptEscapesAQuote() {
        let text = CommandWrapper.script(
            root: URL(fileURLWithPath: "/tmp/it's/root"),
            bundleContents: URL(fileURLWithPath: "/Apps/A'b.app/Contents"))
        #expect(
            text
                == "#!/bin/sh\nAVIARY_ROOT='/tmp/it'\\''s/root' exec "
                + "'/Apps/A'\\''b.app/Contents/Helpers/aviary' \"$@\"\n")
    }

    @Test func theFileHasMode0755() throws {
        let tmp = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let root = tmp.appendingPathComponent("root")
        let file = try CommandWrapper.write(
            root: root, bundleContents: tmp.appendingPathComponent("C"))
        #expect(file.path == root.path + "/bin/aviary")
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions]
        #expect((mode as? NSNumber)?.intValue == 0o755)
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.hasPrefix("#!/bin/sh\n"))
    }

    @Test func theDashboardCommandUsesTilde() {
        let home = URL(fileURLWithPath: "/Users/someone")
        let root = home.appendingPathComponent(".aviary-preview")
        #expect(
            CommandWrapper.displayCommand(root: root, home: home)
                == "~/.aviary-preview/bin/aviary run")
    }
}
