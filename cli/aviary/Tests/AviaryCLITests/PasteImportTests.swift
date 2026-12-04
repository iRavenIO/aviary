import AviaryKit
import Darwin
import Foundation
import Synchronization
import Testing

@testable import aviary

/// A temporary folder for one test; never the real `~/.aviary`.
final class PasteSandbox: @unchecked Sendable {
    /// The folder as the system names it (under `/var`, a system link).
    let given: String
    /// The same folder with its links resolved (under `/private/var`).
    let root: String

    init() {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-paste-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        given = base.path
        root = URL(fileURLWithPath: base.path).resolvingSymlinksInPath().path
    }

    @discardableResult
    func file(_ name: String, _ text: String = "hello") -> String {
        let path = root + "/" + name
        try! FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: path, contents: Data(text.utf8))
        return path
    }

    func folder(_ name: String) -> String {
        let path = root + "/" + name
        try! FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    func link(_ name: String, to target: String) -> String {
        let path = root + "/" + name
        try! FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target)
        return path
    }

    func fifo(_ name: String) -> String {
        let path = root + "/" + name
        #expect(mkfifo(path, 0o600) == 0)
        return path
    }

    deinit {
        // A file made unreadable by a test is made readable again so it can go.
        _ = try? FileManager.default.subpathsOfDirectory(atPath: root).map {
            chmod(root + "/" + $0, 0o700)
        }
        try? FileManager.default.removeItem(atPath: root)
    }
}

/// What a fake daemon was handed: the names and the bytes read from each handle.
final class ImportRecord: Sendable {
    let calls = Mutex<[[String]]>([])
    let contents = Mutex<[String]>([])
}

func fakeImport(
    folder: String?, record: ImportRecord, delay: TimeInterval = 0, timeout: TimeInterval = 30,
    heldWait: Int32 = 2000, home: String = "/nonexistent-home",
    answer: @escaping @Sendable ([String]) -> Result<[String], PasteImportFailure> = { names in
        .success(names.indices.map { "/mnt/share/inbox/\($0 + 1)-\(names[$0])" })
    }
) -> PasteImport {
    PasteImport(
        home: home,
        projectFolder: { folder },
        importer: { names, files in
            record.calls.withLock { $0.append(names) }
            for file in files {
                let data = (try? file.readToEnd()) ?? Data()
                record.contents.withLock { $0.append(String(decoding: data, as: UTF8.self)) }
            }
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1e9)) }
            return answer(names.map { $0.replacingOccurrences(of: " ", with: "_") })
        },
        timeout: timeout, heldWait: heldWait)
}

@Suite(.serialized) struct PasteImportTests {
    // MARK: Which files are taken

    @Test func aReadableRegularFileIsTaken() {
        let box = PasteSandbox()
        #expect(PasteFiles.allTaken([box.file("a.png")], home: "/h"))
        // Through the system's own `/var` link.
        let viaSystemLink = box.given + "/b.png"
        box.file("b.png")
        #expect(PasteFiles.allTaken([viaSystemLink], home: "/h"))
    }

    /// Negative (review 2, findings 1 and 2): every refusal of the ruling.
    @Test func refusedPaths() {
        let box = PasteSandbox()
        let file = box.file("a.txt")
        let folder = box.folder("dir")
        let home = box.folder("home")
        box.file("home/Library/Keychains/k.db")
        box.file("home/library/x.txt")
        box.file("home/.ssh/id_ed25519")
        box.file("home/proj/.env")
        let unreadable = box.file("secret.txt")
        chmod(unreadable, 0)
        box.file("real/inner.txt")
        let refused = [
            folder, box.fifo("pipe"), "/dev/null", box.root + "/missing",
            box.link("tofile", to: file), box.link("tofolder", to: folder),
            box.link("dangling", to: box.root + "/none"),
            box.link("linkdir", to: box.root + "/real") + "/inner.txt",
            home + "/Library/Keychains/k.db", home + "/library/x.txt",
            home + "/.ssh/id_ed25519", home + "/proj/.env", box.root + "/dir/../a.txt",
            box.root + "/./a.txt", "relative.txt",
        ]
        for path in refused {
            #expect(!PasteFiles.isTaken(path, home: home), "taken: \(path)")
        }
        if getuid() != 0 { #expect(!PasteFiles.isTaken(unreadable, home: home)) }
        // One refused path refuses the whole paste.
        #expect(!PasteFiles.allTaken([file, folder], home: home))
    }

    /// Negative: a FIFO is never opened in a way that waits; a file over 100 MB is refused.
    @Test func aFIFOAndALargeFileAreNotOpened() {
        let box = PasteSandbox()
        let begin = Date()
        #expect(PasteFiles.open([box.file("a"), box.fifo("p")]) == nil)
        #expect(Date().timeIntervalSince(begin) < 2)
        let big = box.file("big.bin", "")
        #expect(truncate(big, off_t(FileImportLimits.maxFileBytes + 1)) == 0)
        #expect(PasteFiles.open([big]) == nil)
        // Negative: a link in the last part is not followed when opened.
        #expect(PasteFiles.open([box.link("l", to: box.file("t"))]) == nil)
    }

    @Test func theGuestPathForm() {
        #expect(PasteFiles.isGuestPath("/mnt/share/inbox/1-a.png"))
        #expect(PasteFiles.isGuestPath("/mnt/share/inbox/12-My_file-2.tar.gz"))
        let long = String(repeating: "a", count: FileImportLimits.maxNameCharacters)
        #expect(PasteFiles.isGuestPath("/mnt/share/inbox/3-" + long))
        // Negative: anything else the daemon might answer.
        for bad in [
            "/etc/passwd", "mnt/share/inbox/1-a", "/mnt/share/inbox/a-b", "/mnt/share/inbox/1-",
            "/mnt/share/inbox/-a", "/mnt/share/inbox/1-a b", "/mnt/share/inbox/1-a/../../x",
            "/mnt/share/inbox/1-a\u{202E}b", "/mnt/share/inbox/1-a\u{1B}[201~",
            "/mnt/share/inbox/4-" + long + "a", "/mnt/share/inboxx/1-a",
        ] {
            #expect(!PasteFiles.isGuestPath(bad), "taken: \(bad)")
        }
    }

    @Test func theOptionAndTheVariableTurnItOff() {
        #expect(PasteImport.isOn(option: false, environment: [:]))
        #expect(PasteImport.isOn(option: false, environment: ["AVIARY_NO_PASTE_FILES": "0"]))
        #expect(!PasteImport.isOn(option: true, environment: [:]))
        #expect(!PasteImport.isOn(option: false, environment: ["AVIARY_NO_PASTE_FILES": "1"]))
    }

    @Test func theOptionIsParsedAndInTheHelp() throws {
        let run = try RunCommand.parse(["--no-paste-files"])
        #expect(run.noPasteFiles)
        let attach = try AttachCommand.parse(["--no-paste-files", "run_01"])
        #expect(attach.noPasteFiles)
        #expect(try !AttachCommand.parse(["run_01"]).noPasteFiles)
        #expect(RunCommand.helpMessage().contains("--no-paste-files"))
        #expect(AttachCommand.helpMessage().contains("AVIARY_NO_PASTE_FILES"))
    }

    // MARK: The work for one paste

    @Test func filesInsideTheProjectAreNotCopied() async {
        let box = PasteSandbox()
        let project = box.folder("proj")
        let inside = box.file("proj/src/x.swift")
        let record = ImportRecord()
        let paste = fakeImport(folder: project, record: record)
        #expect(await paste.resolve([inside]) == .unchanged)
        #expect(record.calls.withLock { $0 }.isEmpty)
    }

    @Test func outsideFilesAreCopiedAndInsideOnesKeptInOrder() async {
        let box = PasteSandbox()
        let project = box.folder("proj")
        let inside = box.file("proj/in.txt")
        // `/…/proj-2` is not inside `/…/proj`.
        let near = box.file("proj-2/near.txt", "near")
        let spaced = box.file("out/my file.png", "png")
        let record = ImportRecord()
        let paste = fakeImport(folder: project, record: record)
        let outcome = await paste.resolve([near, inside, spaced])
        let expected = "/mnt/share/inbox/1-near.txt " + inside + " /mnt/share/inbox/2-my_file.png"
        #expect(outcome == .replaced(Array(expected.utf8), files: 2))
        #expect(record.calls.withLock { $0 } == [["near.txt", "my file.png"]])
        #expect(record.contents.withLock { $0 } == ["near", "png"])
    }

    /// `aviary attach` knows only the working folder: a project file outside it is copied, the
    /// safe side (ruling on review 2, point 4).
    @Test func aProjectFileOutsideTheWorkingFolderIsCopied() async {
        let box = PasteSandbox()
        let workingFolder = box.folder("proj/app")
        let readme = box.file("proj/README.md")
        let record = ImportRecord()
        let outcome = await fakeImport(folder: workingFolder, record: record).resolve([readme])
        #expect(outcome == .replaced(Array("/mnt/share/inbox/1-README.md".utf8), files: 1))
    }

    /// Negative: no project folder known, or a refused path: nothing is copied.
    @Test func nothingIsCopiedWhenTheFolderIsUnknownOrAPathIsRefused() async {
        let box = PasteSandbox()
        let file = box.file("a.txt")
        let record = ImportRecord()
        #expect(await fakeImport(folder: nil, record: record).resolve([file]) == .unchanged)
        #expect(await fakeImport(folder: "", record: record).resolve([file]) == .unchanged)
        let hidden = box.file(".config/gh/hosts.yml")
        let paste = fakeImport(folder: "/elsewhere", record: record)
        #expect(await paste.resolve([file, hidden]) == .unchanged)
        #expect(await paste.resolve([box.link("l", to: file)]) == .unchanged)
        #expect(record.calls.withLock { $0 }.isEmpty)
    }

    /// Negative (review 2, finding 6): work cancelled before it reaches the daemon never does.
    @Test func cancelledWorkHandsNothingOver() async {
        let box = PasteSandbox()
        let file = box.file("a.txt")
        let record = ImportRecord()
        var paste = fakeImport(folder: "/elsewhere", record: record)
        paste.projectFolder = {
            try? await Task.sleep(nanoseconds: 300_000_000)
            return "/elsewhere"
        }
        let work = Task { await paste.resolve([file]) }
        work.cancel()
        #expect(await work.value == .unchanged)
        #expect(record.calls.withLock { $0 }.isEmpty)
    }

    @Test func aRefusalOrABadAnswerFails() async {
        let box = PasteSandbox()
        let file = box.file("a.txt")
        let refused = fakeImport(folder: "/elsewhere", record: ImportRecord()) { _ in
            .failure(PasteImportFailure(text: "The run is not running."))
        }
        #expect(await refused.resolve([file]) == .failed("The run is not running."))
        // Negative: the daemon's answer is checked before it is typed into the run.
        for bad in [[], ["/mnt/share/inbox/1-a", "/mnt/share/inbox/2-b"], ["/etc/passwd"]] {
            let paste = fakeImport(folder: "/elsewhere", record: ImportRecord()) { _ in
                .success(bad)
            }
            if case .failed = await paste.resolve([file]) {
            } else {
                Issue.record("a bad answer \(bad) was taken")
            }
        }
    }
}
