import AviaryConfig
import AviaryImages
import AviaryKit
import AviaryVM
import Foundation

// Fixture Project files (`tests/fixtures/images/projects/`), the probe steps the runner adds to
// test images, and the two test programs it builds with the local Go (no download).

/// A fixture Project file written into the configuration root, with its project folder.
struct StagedProject: Sendable {
    let id: String
    /// The project's folder on the Mac (`project.path`).
    let folder: URL
    /// `<root>/projects/<id>/config.yaml`.
    let configFile: URL
}

/// A staged project read through the real loader and resolver.
struct LoadedProject: Sendable {
    let staged: StagedProject
    /// Nil when the file has no image section.
    let image: EffectiveImage?
    let configHash: String
}

/// A file the runner puts into a test image through build steps.
struct Payload: Sendable {
    let name: String
    let file: URL
    let guestPath: String
    let mode: String
}

enum Fixtures {
    /// What marks a value that must be pinned before the scenario runs.
    static let unpinnedMarker = "PIN-ME"
    /// `schema:` of every fixture file.
    static let schema = 1

    /// The text of fixture `name` with its placeholders filled in.
    static func render(_ text: String, values: [String: String]) -> String {
        var out = text
        for (key, value) in values { out = out.replacingOccurrences(of: "@\(key)@", with: value) }
        return out
    }
}

extension Harness {
    /// Writes fixture `fixture` (without `.yaml`) as the Project file of project `id`, with a
    /// project folder under the projects root. `values` fill placeholders beyond the defaults:
    /// `PROJECT_ID`, `PROJECT_PATH`, `VARIANT` (1) and `RUN_CPUS` (2).
    func stage(_ fixture: String, as id: String, values: [String: String] = [:]) throws
        -> StagedProject
    {
        let staged = try Fixtures.stage(
            fixture, as: id, values: values, roots: roots, fixtures: repo.fixtures)
        log.event(
            "stage",
            [
                "fixture": .string(fixture), "project": .string(id),
                "file": .string(staged.configFile.path),
            ])
        return staged
    }

    /// Reads the configuration root with the real loader and resolves the project's effective
    /// configuration, as `aviary image status` does.
    func load(_ staged: StagedProject) throws -> LoadedProject {
        try Fixtures.load(staged, roots: roots)
    }

    /// The Golden Image request of a loaded project, with `extraSteps` after its own steps.
    func request(
        _ project: LoadedProject, extraSteps: [EffectiveImage.Step] = [],
        keepVersions: Int = ImageSettings.defaultKeepVersions
    ) throws -> GoldenBuildRequest {
        var image = project.image
        image?.steps.append(contentsOf: extraSteps)
        return GoldenBuildRequest(
            projectId: project.staged.id, agent: try agent(),
            projectPath: project.staged.folder.path, image: image,
            configSchema: Fixtures.schema, configHash: project.configHash,
            keepVersions: keepVersions)
    }

    /// Builds fixture `fixture` as project `id` with the probe and `payloads`, or reuses the
    /// Ready version of the same key. Returns the image and its effective
    /// section.
    func probeImage(
        _ fixture: String, as id: String, payloads: [Payload] = []
    ) async throws -> (Image, EffectiveImage) {
        let project = try load(try stage(fixture, as: id))
        let steps = try ProbeKit.steps(
            probeFolder: repo.fixtures.appendingPathComponent("probe", isDirectory: true),
            projectPath: project.staged.folder.path, payloads: payloads)
        let request = try request(project, extraSteps: steps)
        let image = try builtImage(await buildGolden(request, label: id), id)
        guard let effective = request.image else {
            throw ScenarioFailure("The fixture \(fixture) has no image section.")
        }
        return (image, effective)
    }

    // MARK: Test programs

    /// The x86-64 Linux test program of the rosetta scenario, built from
    /// `tests/fixtures/images/rosetta-hello/main.go` with `GOOS=linux GOARCH=amd64`.
    func buildX86Hello() throws -> Payload {
        Payload(
            name: "x86-hello",
            file: try Self.buildX86Hello(repo: repo, into: roots.work, log: log),
            guestPath: "/usr/local/libexec/aviary-it-x86-hello", mode: "0755")
    }

    /// The same program as a file in `folder`, for a scenario that has no harness of its own.
    static func buildX86Hello(repo: RepoPaths, into folder: URL, log: ResultLog) throws -> URL {
        let output = folder.appendingPathComponent("aviary-it-x86-hello")
        try goBuild(
            directory: repo.fixtures.appendingPathComponent("rosetta-hello", isDirectory: true),
            arguments: ["-o", output.path, "main.go"], arch: "amd64", workspace: false, log: log)
        return output
    }

    /// The probe of the guest's channels (build tag `aviary_test`) for linux/arm64.
    func buildA1Probe() throws -> Payload {
        let output = roots.work.appendingPathComponent("aviary-a1probe")
        try Self.goBuild(
            directory: repo.guestModule,
            arguments: ["-tags", "aviary_test", "-o", output.path, "./cmd/aviary-a1probe"],
            arch: "arm64", workspace: true, log: log)
        return Payload(
            name: "a1probe", file: output, guestPath: "/usr/local/libexec/aviary-a1probe",
            mode: "0755")
    }

    private static func goBuild(
        directory: URL, arguments: [String], arch: String, workspace: Bool, log: ResultLog
    ) throws {
        var environment = ProcessInfo.processInfo.environment
        environment["GOOS"] = "linux"
        environment["GOARCH"] = arch
        environment["CGO_ENABLED"] = "0"
        environment["GOTOOLCHAIN"] = "local"
        // No module download: the program uses the standard library only, or modules already
        // in the cache.
        environment["GOPROXY"] = "off"
        if !workspace { environment["GOWORK"] = "off" }
        let result = try runCommand(
            RepoPaths.goTool(environment),
            ["build", "-trimpath", "-ldflags", "-s -w"] + arguments, directory: directory,
            environment: environment)
        log.event(
            "go-build",
            [
                "directory": .string(directory.path), "arch": .string(arch),
                "status": .int(Int64(result.status)),
            ])
        try require(
            result.status == 0,
            "go build in \(directory.path) failed: \(result.output.suffix(2000))")
    }
}

extension Fixtures {
    /// Writes fixture `fixture` as the Project file of project `id` under `roots`. With
    /// `allowUnpinned` (self test only) a fixture that still holds PIN-ME is written too.
    static func stage(
        _ fixture: String, as id: String, values: [String: String], roots: IntegrationRoots,
        fixtures: URL, allowUnpinned: Bool = false
    ) throws -> StagedProject {
        try stage(
            fixture, as: id, values: values, configRoot: roots.root, projects: roots.projects,
            fixtures: fixtures, allowUnpinned: allowUnpinned)
    }

    /// The same, into any configuration root: a hosted scenario's daemon has its own.
    static func stage(
        _ fixture: String, as id: String, values: [String: String], configRoot: URL,
        projects: URL, fixtures: URL, allowUnpinned: Bool = false
    ) throws -> StagedProject {
        let source = fixtures.appendingPathComponent("projects/\(fixture).yaml")
        let text: String
        do {
            text = try String(contentsOf: source, encoding: .utf8)
        } catch {
            throw failure(error, while: "Reading the fixture \(source.path)")
        }
        if text.contains(unpinnedMarker), !allowUnpinned {
            throw ScenarioFailure(
                "The fixture \(source.lastPathComponent) still holds \(unpinnedMarker). "
                    + "Pin its addresses and SHA-256 values from the projects' own pages.")
        }
        let projectFolder = projects.appendingPathComponent(id, isDirectory: true)
        let configFolder = configRoot.appendingPathComponent(
            "\(ConfigRoot.projectsFolderName)/\(id)", isDirectory: true)
        let file = configFolder.appendingPathComponent(ConfigRoot.fileName)
        var all = [
            "PROJECT_ID": id, "PROJECT_PATH": projectFolder.path, "VARIANT": "1", "RUN_CPUS": "2",
        ]
        all.merge(values) { _, given in given }
        do {
            for url in [projectFolder, configFolder] {
                try FileManager.default.createDirectory(
                    at: url, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
            }
            try Data(render(text, values: all).utf8).write(to: file, options: .atomic)
        } catch {
            throw failure(error, while: "Writing the Project file \(file.path)")
        }
        return StagedProject(id: id, folder: projectFolder, configFile: file)
    }

    /// Loads every file of the configuration root of `roots` with the real loader and
    /// resolves the effective configuration of `staged`'s project folder.
    static func load(_ staged: StagedProject, roots: IntegrationRoots) throws -> LoadedProject {
        let loader = ConfigLoader(
            homeDirectory: roots.home.path, root: ConfigRoot(path: roots.root.path),
            fileSystem: LocalConfigFileSystem(),
            physicalMemory: ProcessInfo.processInfo.physicalMemory, clock: { Date() })
        let snapshot = loader.load()
        do {
            let resolved = try RunConfigResolver(loader: loader).resolve(
                snapshot, projectFolder: staged.folder.path)
            let hasImage =
                resolved.project?.document?.node(at: KeyPath(keys: "image")) != nil
            let image = hasImage ? try EffectiveImage(resolved.config) : nil
            return LoadedProject(
                staged: staged, image: image, configHash: resolved.config.configHash)
        } catch {
            throw ScenarioFailure(
                "The Project file \(staged.configFile.path) does not load: \(error.message) "
                    + error.diagnostics.map { "\($0)" }.joined(separator: "; "))
        }
    }
}

// MARK: Probe

/// The steps that put the probe and its payloads into a test image. Run VMs take no commands in
/// these scenarios, so the probe runs at boot and writes its facts to the console.
enum ProbeKit {
    /// The longest base64 text one step carries: 122,880 characters, below the guest's script
    /// limit of 128 KiB (`GuestLimits.scriptBytes`), with 8 KiB of room for the rest of the
    /// script. The x86-64 test program of the rosetta scenario (about 1.5 MB) needs 17 such
    /// steps and one to decode it; step numbers go up to 9,999.
    static let chunkCharacters = (GuestLimits.scriptBytes - 8 * 1024) / 4 * 4
    /// Where payload pieces wait until they are joined. Not under `/var/lib/aviary`, which the
    /// clean step deletes, and gone again before the clean.
    static let stagingFolder = "/var/lib/aviary-it-payload"

    static func steps(probeFolder: URL, projectPath: String, payloads: [Payload]) throws
        -> [EffectiveImage.Step]
    {
        let script: Data
        let unit: Data
        do {
            script = try Data(contentsOf: probeFolder.appendingPathComponent("aviary-it-probe.sh"))
            unit = try Data(
                contentsOf: probeFolder.appendingPathComponent("aviary-it-probe.service"))
        } catch {
            throw failure(error, while: "Reading the probe files in \(probeFolder.path)")
        }
        var steps: [EffectiveImage.Step] = []
        for payload in payloads {
            let data: Data
            do {
                data = try Data(contentsOf: payload.file)
            } catch {
                throw failure(error, while: "Reading the payload \(payload.file.path)")
            }
            steps += payloadSteps(
                name: payload.name, data: data, to: payload.guestPath, mode: payload.mode)
        }
        let install = """
            install -d -m 0755 /etc/aviary-it /usr/local/libexec
            printf 'PROJECT_PATH=%s\\n' \(StepFormat.shellQuoted(StepFormat.shellQuoted(projectPath))) > /etc/aviary-it/probe.env
            chmod 0644 /etc/aviary-it/probe.env
            base64 -d > /usr/local/libexec/aviary-it-probe <<'AVIARY_IT_EOF'
            \(script.base64EncodedString(options: [.lineLength76Characters, .endLineWithLineFeed]))
            AVIARY_IT_EOF
            chmod 0755 /usr/local/libexec/aviary-it-probe
            base64 -d > /etc/systemd/system/aviary-it-probe.service <<'AVIARY_IT_EOF'
            \(unit.base64EncodedString(options: [.lineLength76Characters, .endLineWithLineFeed]))
            AVIARY_IT_EOF
            chmod 0644 /etc/systemd/system/aviary-it-probe.service
            systemctl daemon-reload
            systemctl enable aviary-it-probe.service
            rm -rf \(stagingFolder)
            echo "aviary-it-probe: installed=yes"

            """
        steps.append(EffectiveImage.Step(name: "it-probe", run: install, timeoutSeconds: 300))
        return steps
    }

    /// Steps that write `data` to `path` in the guest: base64 pieces appended one step each,
    /// then one step that decodes, checks the SHA-256 and sets the mode.
    static func payloadSteps(name: String, data: Data, to path: String, mode: String)
        -> [EffectiveImage.Step]
    {
        let text = data.base64EncodedString()
        let file = "\(stagingFolder)/\(name).b64"
        var steps: [EffectiveImage.Step] = []
        var start = text.startIndex
        var number = 1
        while start < text.endIndex {
            let end =
                text.index(start, offsetBy: chunkCharacters, limitedBy: text.endIndex)
                ?? text.endIndex
            let script = """
                install -d -m 0700 \(stagingFolder)
                printf '%s' '\(text[start..<end])' >> \(file)

                """
            steps.append(
                EffectiveImage.Step(
                    name: "it-payload-\(name)-\(number)", run: script, timeoutSeconds: 300))
            start = end
            number += 1
        }
        let digest = ContentHash.sha256Hex(data)
        let finish = """
            install -d -m 0755 \(StepFormat.shellQuoted((path as NSString).deletingLastPathComponent))
            base64 -d \(file) > \(StepFormat.shellQuoted(path))
            rm -f \(file)
            echo \(StepFormat.shellQuoted("\(digest)  \(path)")) | sha256sum -c -
            chmod \(mode) \(StepFormat.shellQuoted(path))

            """
        steps.append(
            EffectiveImage.Step(name: "it-payload-\(name)", run: finish, timeoutSeconds: 300))
        return steps
    }
}
