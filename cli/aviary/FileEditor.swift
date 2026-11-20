import AviaryConfig
import AviaryKit
import Foundation

/// `config edit`: opens a copy of the file in `$EDITOR`, validates the copy when the editor
/// exits, offers to edit again on errors, and saves a valid text through `ConfigStore`.
///
/// The person edits a copy in a temporary folder, never the file itself, so an invalid text
/// never lands in `~/.aviary` (spec 13.7: an invalid file is never partly used). The save is
/// the store's: validated, atomic, and refused when the file changed on disk since the copy was
/// made (it carries the hash of the version the copy was made from).
struct FileEditor {
    /// The editor when `EDITOR` is not set.
    // Spec is silent on an unset $EDITOR; vi is what most commands fall back to.
    static let fallbackEditor = "vi"

    let session: ConfigSession

    private var context: CLIContext { session.context }

    /// Edits the configuration file at `path` and returns the exit status.
    func edit(path: String) async -> Int32 {
        let store = session.store()
        let original: ConfigFileText
        do throws(AviaryError) {
            original = try await store.read(path: path)
        } catch {
            session.printError(error)
            return ExitStatus.of(error)
        }

        let folder =
            context.temporaryDirectory + "/aviary-edit-" + UUID().uuidString.lowercased()
        let copy = folder + "/" + ConfigRoot.fileName
        do {
            try FileManager.default.createDirectory(
                atPath: folder, withIntermediateDirectories: true,
                attributes: [.posixPermissions: ConfigRoot.folderPermissions])
        } catch {
            session.printProblem("cannot create the editing folder \(folder): \(error)")
            return ExitStatus.failure
        }
        guard
            FileManager.default.createFile(
                atPath: copy, contents: Data(original.text.utf8),
                attributes: [.posixPermissions: ConfigStore.filePermissions])
        else {
            session.printProblem("cannot write the editing copy \(copy)")
            return ExitStatus.failure
        }

        let editor =
            context.environment["EDITOR"].flatMap { $0.isEmpty ? nil : $0 }
            ?? Self.fallbackEditor
        let shownPath = session.shown(path)
        while true {
            let status = Self.runEditor(editor, file: copy, environment: context.environment)
            guard status == 0 else {
                session.printProblem(
                    "the editor \(editor) exited with status \(status); \(shownPath) was not "
                        + "changed")
                // The copy may hold edits of an earlier round (an invalid text the person chose
                // to edit again); it is kept unless it is still the original text.
                if let data = FileManager.default.contents(atPath: copy),
                    data != Data(original.text.utf8)
                {
                    keep(copy)
                } else {
                    remove(folder)
                }
                // Spec is silent on an editor that fails; it is not invalid configuration or
                // wrong usage, so it is a failure of the command (70).
                return ExitStatus.failure
            }
            guard let data = FileManager.default.contents(atPath: copy),
                let text = String(data: data, encoding: .utf8)
            else {
                session.printProblem("the edited text is not UTF-8; \(shownPath) was not changed")
                keep(copy)
                return ExitStatus.invalid
            }

            let diagnostics: [Diagnostic]
            do throws(AviaryError) {
                diagnostics = try await store.validate(path: path, text: text)
            } catch {
                session.printError(error)
                keep(copy)
                return ExitStatus.of(error)
            }
            if !diagnostics.contains(where: { $0.severity == .error }) {
                if !diagnostics.isEmpty {
                    context.printError(session.render(diagnostics))
                }
                return await save(
                    text, original: original, path: path, store: store, folder: folder,
                    copy: copy)
            }

            context.printError(session.render(diagnostics))
            context.writeError("Edit again? [Y/n] ")
            let answer = context.readLine()?.trimmingCharacters(in: .whitespaces).lowercased()
            guard let answer, ["", "y", "yes"].contains(answer) else {
                context.printError("\(shownPath) was not changed.")
                if text != original.text {
                    keep(copy)
                } else {
                    remove(folder)
                }
                return ExitStatus.invalid
            }
        }
    }

    private func save(
        _ text: String, original: ConfigFileText, path: String, store: ConfigStore,
        folder: String, copy: String
    ) async -> Int32 {
        if text == original.text {
            context.print("No changes to \(session.shown(path)).")
            remove(folder)
            return ExitStatus.valid
        }
        do throws(AviaryError) {
            _ = try await store.save(path: path, text: text, baseHash: original.hash)
        } catch {
            session.printError(error)
            keep(copy)
            return ExitStatus.of(error)
        }
        context.print("Saved \(session.shown(path)).")
        remove(folder)
        return ExitStatus.valid
    }

    private func keep(_ copy: String) {
        context.printError("Your text is kept in \(copy).")
    }

    private func remove(_ folder: String) {
        try? FileManager.default.removeItem(atPath: folder)
    }

    /// Runs `editor` on `file` through `/bin/sh`, so an `EDITOR` with arguments (`code -w`)
    /// works, and waits for it. The editor shares this process's terminal. Returns its exit
    /// status, or 127 when it cannot be started.
    static func runEditor(_ editor: String, file: String, environment: [String: String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", editor + " \"$1\"", "sh", file]
        process.environment = environment
        do {
            try process.run()
        } catch {
            return 127
        }
        process.waitUntilExit()
        return process.terminationStatus
    }
}
