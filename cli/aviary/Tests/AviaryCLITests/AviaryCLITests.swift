import AviaryConfig
import AviaryKit
import Foundation
import Testing

@testable import aviary

/// `aviary config show, validate, edit, path` (plan task 30, spec 14.2), run in process against
/// a temporary configuration root. CF-3: the diagnostics of spec 13.7 on the command line.
@Suite struct AviaryCLITests {
    // MARK: validate

    @Test func validateAcceptsTheValidRoot() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let result = await sandbox.run(["config", "validate", "--root", sandbox.root])
        #expect(result.status == ExitStatus.valid)
        #expect(result.output == "No problems in 3 files in ~/.aviary.\n")
        #expect(result.error.isEmpty)
    }

    @Test func validateWithoutRootReadsAviaryInTheHomeFolder() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        try sandbox.write(try CLISandbox.fixture("cf9/legacy-key.yaml"), to: sandbox.globalPath)
        let result = await sandbox.run(["config", "validate"])
        #expect(result.status == ExitStatus.invalid)
        #expect(result.output.hasPrefix("~/.aviary/config.yaml:"))
    }

    @Test func aRelativeRootIsReadFromTheCurrentFolder() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let result = await sandbox.run(
            ["config", "validate", "--root", ".aviary"], in: sandbox.home)
        #expect(result.status == ExitStatus.valid)
    }

    @Test func anEmptyRootIsValid() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let empty = sandbox.folder + "/empty"
        let result = await sandbox.run(["config", "validate", "--root", empty])
        #expect(result.status == ExitStatus.valid)
        #expect(result.output.contains("the built-in defaults apply"))
        #expect(!FileManager.default.fileExists(atPath: empty))
    }

    /// CF-3: an invalid file prints the loader's 13.7 form and exits 78 (spec 14.2).
    @Test(arguments: ["cf3/spec-example.yaml", "cf3/schema-errors.yaml", "cf3/invalid-yaml.yaml"])
    func validateRootPrintsTheDiagnosticsOf13_7(fixture: String) async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        try sandbox.write(try CLISandbox.fixture(fixture), to: sandbox.webAppPath)
        let result = await sandbox.run(["config", "validate", "--root", sandbox.root])
        #expect(result.status == ExitStatus.invalid)
        #expect(result.output == (try CLISandbox.expected(fixture)) + "\n")
    }

    @Test func validatePrintsTheNoticeOfARetiredKeyAndExitsZero() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        try sandbox.write(
            "schema: 1\nkind: Global\nauto:\n  model: suggest\n", to: sandbox.globalPath)
        let all = await sandbox.run(["config", "validate", "--root", sandbox.root])
        #expect(all.status == ExitStatus.valid)
        #expect(
            all.output.contains(
                "~/.aviary/config.yaml:\n  auto.model is no longer used and was ignored.\n"))
        let one = await sandbox.run(
            ["config", "validate", "--root", sandbox.root, sandbox.globalPath])
        #expect(one.status == ExitStatus.valid)
        #expect(one.output.contains("  auto.model is no longer used and was ignored.\n"))
    }

    @Test func validateOneFile() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let valid = await sandbox.run([
            "config", "validate", "--root", sandbox.root, sandbox.apiPath,
        ])
        #expect(valid.status == ExitStatus.valid)
        #expect(valid.output == "No problems in ~/.aviary/projects/api-5b7e10/config.yaml.\n")

        try sandbox.write(try CLISandbox.fixture("cf4/apply-direct.yaml"), to: sandbox.webAppPath)
        let invalid = await sandbox.run(
            ["config", "validate", "--root", sandbox.root, "projects/web-app-91c2e0/config.yaml"],
            in: sandbox.root)
        #expect(invalid.status == ExitStatus.invalid)
        #expect(invalid.output == (try CLISandbox.expected("cf4/apply-direct.yaml")) + "\n")
    }

    @Test func validateAFileOutsideTheRootByItsDeclaredKind() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let draft = sandbox.folder + "/draft.yaml"
        try sandbox.write("schema: 1\nkind: Global\nsecurity:\n  canaries: true\n", to: draft)
        let result = await sandbox.run(["config", "validate", "--root", sandbox.root, draft])
        #expect(result.status == ExitStatus.invalid)
        #expect(result.output.contains(VersionGate.notAvailable))
    }

    @Test func validateAMissingFileIsAUsageError() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let result = await sandbox.run(
            ["config", "validate", "--root", sandbox.root, sandbox.folder + "/nothing.yaml"])
        #expect(result.status == ExitStatus.usage)
        #expect(result.error.contains("does not exist"))
    }

    // MARK: path

    @Test func pathPrintsTheProjectFileOfTheCurrentFolder() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let inside = sandbox.webAppFolder + "/src"
        try FileManager.default.createDirectory(atPath: inside, withIntermediateDirectories: true)
        let result = await sandbox.run(["config", "path", "--root", sandbox.root], in: inside)
        #expect(result.status == ExitStatus.valid)
        #expect(result.output == sandbox.webAppPath + "\n")
        #expect(result.error.isEmpty)
    }

    @Test func pathOutsideAProjectPrintsTheGlobalFile() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let result = await sandbox.run(["config", "path", "--root", sandbox.root])
        #expect(result.status == ExitStatus.valid)
        #expect(result.output == sandbox.globalPath + "\n")
        #expect(result.error.contains("No project is recorded for ~"))
    }

    // MARK: show

    @Test func showPrintsTheProjectFile() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let result = await sandbox.run(
            ["config", "show", "--root", sandbox.root], in: sandbox.webAppFolder)
        #expect(result.status == ExitStatus.valid)
        #expect(result.output == (try sandbox.read(sandbox.webAppPath)))
    }

    @Test func showOfAnInvalidFilePrintsItAndItsDiagnostics() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        try sandbox.write(try CLISandbox.fixture("cf3/spec-example.yaml"), to: sandbox.webAppPath)
        let result = await sandbox.run(
            ["config", "show", "--root", sandbox.root], in: sandbox.webAppFolder)
        #expect(result.status == ExitStatus.invalid)
        #expect(result.output == (try sandbox.read(sandbox.webAppPath)))
        #expect(result.error == (try CLISandbox.expected("cf3/spec-example.yaml")) + "\n")
    }

    @Test func showEffectiveListsEveryValue() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let result = await sandbox.run(
            ["config", "show", "--effective", "--root", sandbox.root], in: sandbox.webAppFolder)
        #expect(result.status == ExitStatus.valid)
        let lines = result.output.split(separator: "\n").map(String.init)
        #expect(lines.contains("run.vm.cpus: 4"))
        #expect(lines.contains("run.network.allow[0].host: \"registry.npmjs.org\""))
        #expect(lines.contains("image.packages.apt[0]: \"jq\""))
        #expect(!result.output.contains("#"))
    }

    @Test func showOriginsNamesTheFileOfEachValue() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let result = await sandbox.run(
            ["config", "show", "--origins", "--root", sandbox.root], in: sandbox.webAppFolder)
        #expect(result.status == ExitStatus.valid)
        let lines = result.output.split(separator: "\n").map(String.init)
        #expect(lines.contains("run.vm.cpus: 4  # GLOBAL ~/.aviary/config.yaml:10:11"))
        #expect(
            lines.contains(
                "vm.memoryBudgetPercent: 60  # GLOBAL ~/.aviary/config.yaml:13:24; "
                    + "overrides DEFAULT 75"))
        #expect(
            lines.contains { line in
                line.hasPrefix(
                    "run.network.allow[0].host: \"registry.npmjs.org\"  # PROJECT "
                        + "~/.aviary/projects/web-app-91c2e0/config.yaml:")
            })
        #expect(lines.contains("advanced.logLevel: \"info\"  # DEFAULT"))
    }

    @Test func showEffectiveRefusesAnInvalidProject() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        try sandbox.write(try CLISandbox.fixture("cf3/spec-example.yaml"), to: sandbox.webAppPath)
        let result = await sandbox.run(
            ["config", "show", "--effective", "--root", sandbox.root], in: sandbox.webAppFolder)
        #expect(result.status == ExitStatus.invalid)
        #expect(result.output.isEmpty)
        #expect(result.error.contains(try CLISandbox.expected("cf3/spec-example.yaml")))
    }

    // MARK: --agent

    @Test func agentsWithoutABundledDefinitionAreRefusedWithTheVersionGateWords() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let feature = try #require(VersionGate.rules.first { $0.id == "agent-enabled" }).feature
        let expected =
            "error: --agent \"droid\" is \(VersionGate.notAvailable) (\(feature))\n"
            + "  hint: use --agent claude-code or codex, or leave --agent out\n"
        for command in ["show", "edit"] {
            let result = await sandbox.run(
                ["config", command, "--agent", "droid", "--root", sandbox.root])
            #expect(result.status == ExitStatus.usage)
            #expect(result.error == expected)
            #expect(result.output.isEmpty)
        }
        for agent in ["claude-code", "codex"] {
            let shown = await sandbox.run(
                ["config", "show", "--agent", agent, "--root", sandbox.root],
                in: sandbox.webAppFolder)
            #expect(shown.status == ExitStatus.valid, "\(agent)")
        }
        #expect(AgentOption.showRefusal("codex") == nil)
    }

    @Test func editAgentIsRefusedBecauseAgentFilesAreNotRead() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let rule = try #require(VersionGate.rules.first { $0.id == "kind-agent" })
        for agent in ["claude-code", "codex"] {
            let result = await sandbox.run(
                ["config", "edit", "--agent", agent, "--root", sandbox.root])
            #expect(result.status == ExitStatus.usage)
            #expect(
                result.error
                    == "error: --agent is \(VersionGate.notAvailable) (\(rule.feature))\n"
                    + "  hint: \(rule.instead)\n")
        }
    }

    // MARK: usage

    @Test(arguments: [
        ["config", "show", "--bogus"],
        ["config", "edit", "--global", "--agent", "claude-code"],
        ["config", "validate", "one.yaml", "two.yaml"],
        ["config", "nothing"],
        ["config", "show", "--agent"],
    ])
    func usageErrorsExitWith64(arguments: [String]) async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let result = await sandbox.run(arguments + ["--root", sandbox.root])
        #expect(result.status == ExitStatus.usage)
        #expect(!result.error.isEmpty)
    }

    @Test func helpExitsWith0() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let result = await sandbox.run(["config", "--help"])
        #expect(result.status == ExitStatus.valid)
        #expect(result.output.contains("validate"))
        #expect(result.output.contains("--root") == false)
        let leaf = await sandbox.run(["config", "validate", "--help"])
        // Ruling L4: --root is hidden, so the help and the reference are the same in Debug and
        // Release builds.
        #expect(leaf.output.contains("--root") == false)
    }

    // MARK: edit

    @Test func editOffersToEditAgainAndSavesTheValidText() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let original = try sandbox.read(sandbox.webAppPath)
        let invalid = original.replacingOccurrences(
            of: "  changes:", with: "  bogus: 1\n  changes:")
        let fixed = original.replacingOccurrences(
            of: "  changes:\n    protected:",
            with: "  changes:\n    review: run-end\n    protected:")
        #expect(invalid != original && fixed != original)
        let environment = try sandbox.fakeEditor(texts: [invalid, fixed])
        let result = await sandbox.run(
            ["config", "edit", "--root", sandbox.root], in: sandbox.webAppFolder,
            environment: environment, input: ["y"])
        #expect(result.status == ExitStatus.valid)
        #expect(sandbox.editorRuns() == 2)
        #expect(try sandbox.read(sandbox.webAppPath) == fixed)
        #expect(result.error.contains("~/.aviary/projects/web-app-91c2e0/config.yaml:"))
        #expect(result.error.contains("run.bogus"))
        #expect(result.error.contains("Edit again? [Y/n] "))
        #expect(result.output == "Saved ~/.aviary/projects/web-app-91c2e0/config.yaml.\n")
        let mode =
            try FileManager.default.attributesOfItem(atPath: sandbox.webAppPath)[
                .posixPermissions] as? Int
        #expect(mode == ConfigStore.filePermissions)
    }

    @Test func editDeclinedLeavesTheFileUnchanged() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let original = try sandbox.read(sandbox.webAppPath)
        let environment = try sandbox.fakeEditor(
            texts: [original.replacingOccurrences(of: "kind: Project", with: "kind: Projekt")])
        let result = await sandbox.run(
            ["config", "edit", "--root", sandbox.root], in: sandbox.webAppFolder,
            environment: environment, input: ["n"])
        #expect(result.status == ExitStatus.invalid)
        #expect(sandbox.editorRuns() == 1)
        #expect(try sandbox.read(sandbox.webAppPath) == original)
        #expect(result.error.contains("was not changed."))
        #expect(result.error.contains("Your text is kept in \(sandbox.temporary)/aviary-edit-"))
    }

    @Test func editAtTheEndOfInputDoesNotEditAgain() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let environment = try sandbox.fakeEditor(texts: ["schema: 1\nkind: Global\nbogus: 1\n"])
        let result = await sandbox.run(
            ["config", "edit", "--global", "--root", sandbox.root], environment: environment)
        #expect(result.status == ExitStatus.invalid)
        #expect(sandbox.editorRuns() == 1)
    }

    @Test func editGlobalCreatesTheMissingFile() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        try FileManager.default.removeItem(atPath: sandbox.globalPath)
        let text = "schema: 1\nkind: Global\nrun:\n  profile: open-network\n"
        let environment = try sandbox.fakeEditor(texts: [text])
        let result = await sandbox.run(
            ["config", "edit", "--global", "--root", sandbox.root], in: sandbox.webAppFolder,
            environment: environment)
        #expect(result.status == ExitStatus.valid)
        #expect(try sandbox.read(sandbox.globalPath) == text)
    }

    @Test func editOutsideAProjectEditsTheGlobalFile() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let text = try sandbox.read(sandbox.globalPath) + "app:\n  banner: false\n"
        let environment = try sandbox.fakeEditor(texts: [text])
        let result = await sandbox.run(
            ["config", "edit", "--root", sandbox.root], environment: environment)
        #expect(result.status == ExitStatus.valid)
        #expect(result.error.contains("using the Global file"))
        #expect(try sandbox.read(sandbox.globalPath) == text)
    }

    @Test func editWithoutChangesSavesNothing() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let before = try FileManager.default.attributesOfItem(atPath: sandbox.globalPath)
        let result = await sandbox.run(
            ["config", "edit", "--global", "--root", sandbox.root], environment: ["EDITOR": "true"])
        #expect(result.status == ExitStatus.valid)
        #expect(result.output == "No changes to ~/.aviary/config.yaml.\n")
        let after = try FileManager.default.attributesOfItem(atPath: sandbox.globalPath)
        #expect(
            before[.modificationDate] as? Date == after[.modificationDate] as? Date)
    }

    @Test func aFailingEditorChangesNothing() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let original = try sandbox.read(sandbox.globalPath)
        let result = await sandbox.run(
            ["config", "edit", "--global", "--root", sandbox.root],
            environment: ["EDITOR": "false"])
        #expect(result.status == ExitStatus.failure)
        #expect(!result.error.contains("Your text is kept in"))
        #expect(result.error.contains("exited with status 1"))
        #expect(try sandbox.read(sandbox.globalPath) == original)
    }

    /// The save carries the hash of the version the copy was made from (spec 13.7), so a file
    /// changed on disk while the editor was open is not overwritten.
    @Test func editRefusesToOverwriteAFileChangedMeanwhile() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let original = try sandbox.read(sandbox.globalPath)
        let environment = try sandbox.fakeEditor(
            texts: [original + "app:\n  banner: false\n"], alsoChanging: sandbox.globalPath)
        let result = await sandbox.run(
            ["config", "edit", "--global", "--root", sandbox.root], environment: environment)
        #expect(result.status == ExitStatus.failure)
        #expect(result.error.contains("changed on disk"))
        #expect(result.error.contains("Your text is kept in"))
        #expect(try sandbox.read(sandbox.globalPath) == original + "# changed elsewhere\n")
    }

    // MARK: Review fixes

    /// Spec 14.2: 78 for invalid configuration, 64 for wrong usage, 70 for an internal error.
    @Test func exitStatusesAreThoseOfSpec14_2() async throws {
        #expect(ExitStatus.valid == 0)
        #expect(ExitStatus.invalid == 78)
        #expect(ExitStatus.usage == 64)
        #expect(ExitStatus.failure == 70)
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        try sandbox.write(try CLISandbox.fixture("cf9/legacy-key.yaml"), to: sandbox.globalPath)
        #expect(await sandbox.run(["config", "validate", "--root", sandbox.root]).status == 78)
        let missing = sandbox.folder + "/nothing.yaml"
        #expect(
            await sandbox.run(["config", "validate", "--root", sandbox.root, missing]).status
                == 64)
        #expect(await sandbox.run(["config", "show", "--bogus"]).status == 64)
        #expect(await sandbox.run(["config", "validate", "--root", sandbox.root]).status != 1)
    }

    /// An editor that fails in a later round keeps the text of the earlier rounds, as
    /// declining to edit again does.
    @Test func aFailingEditorAfterAnInvalidRoundKeepsTheEditedText() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let original = try sandbox.read(sandbox.globalPath)
        let invalid = original + "bogus: 1\n"
        let environment = try sandbox.fakeEditor(texts: [invalid], failingRun: 2)
        let result = await sandbox.run(
            ["config", "edit", "--global", "--root", sandbox.root], environment: environment,
            input: ["y"])
        #expect(sandbox.editorRuns() == 2)
        #expect(result.status == ExitStatus.failure)
        #expect(result.error.contains("exited with status 1"))
        #expect(try sandbox.read(sandbox.globalPath) == original)
        let marker = "Your text is kept in "
        let kept = try #require(
            result.error.split(separator: "\n").first { $0.hasPrefix(marker) }
                .map { String($0.dropFirst(marker.count).dropLast()) })
        #expect(kept.hasPrefix(sandbox.temporary + "/aviary-edit-"))
        #expect(try sandbox.read(kept) == invalid)
    }

    /// `config show --effective` gets what a run in the current folder would get: a Project
    /// file that cannot be read may be this folder's, so the listing is refused (spec 14.2).
    @Test func showEffectiveRefusesAsARunWouldWhenAProjectFileCannotBeRead() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        try sandbox.write(try CLISandbox.fixture("cf3/invalid-yaml.yaml"), to: sandbox.webAppPath)
        let result = await sandbox.run(
            ["config", "show", "--effective", "--root", sandbox.root], in: sandbox.webAppFolder)
        #expect(result.status == ExitStatus.invalid)
        #expect(result.output.isEmpty)
        #expect(result.error.contains(try CLISandbox.expected("cf3/invalid-yaml.yaml")))
        #expect(!result.error.contains("using the Global file"))
    }

    /// Outside any project, and with every file readable, the Global configuration is shown.
    @Test func showEffectiveOutsideAProjectShowsTheGlobalConfiguration() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let result = await sandbox.run(["config", "show", "--effective", "--root", sandbox.root])
        #expect(result.status == ExitStatus.valid)
        #expect(result.output.split(separator: "\n").contains("run.vm.cpus: 4"))
        #expect(result.error.contains("No project is recorded for ~"))
    }

    /// `agents/*.yaml` and `bases/*.yaml` are validated and refused with the version gate's
    /// message, so a person sees that they do nothing.
    @Test func validateRefusesAgentAndBaseImageFiles() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let agentFile = sandbox.root + "/agents/claude-code.yaml"
        try sandbox.write(
            "schema: 1\nkind: Agent\nid: claude-code\nrun:\n  vm:\n    profile: large\n",
            to: agentFile)
        let rule = try #require(VersionGate.rules.first { $0.id == "kind-agent" })
        let all = await sandbox.run(["config", "validate", "--root", sandbox.root])
        #expect(all.status == ExitStatus.invalid)
        #expect(all.output.hasPrefix("~/.aviary/agents/claude-code.yaml:2:7: error: "))
        #expect(all.output.contains(VersionGate.notAvailable))
        #expect(all.output.contains("hint: \(rule.instead)"))
        let one = await sandbox.run(["config", "validate", "--root", sandbox.root, agentFile])
        #expect(one.status == ExitStatus.invalid)
        #expect(one.output == all.output)
        // A run's configuration does not change.
        let shown = await sandbox.run(
            ["config", "show", "--effective", "--root", sandbox.root], in: sandbox.webAppFolder)
        #expect(shown.status == ExitStatus.valid)
        let profile = shown.output.split(separator: "\n").first { $0.hasPrefix("run.vm.profile:") }
        #expect(profile != nil)
        #expect(profile?.contains("large") == false)
    }
}
