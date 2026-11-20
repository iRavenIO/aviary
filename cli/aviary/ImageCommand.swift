import ArgumentParser
import AviaryConfig
import AviaryImages
import AviaryKit
import AviaryStorage
import Foundation
import GRDB

/// `aviary image status, list, logs` (spec 14.2, plan task 14).
///
/// Ruling Q2: these commands read the database read-only and the live build log from the
/// data folder. M2 moves them behind XPC. A build is started by `aviary image build`
/// (task 19), not here.
struct ImageCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "image",
        abstract: "Show the image status, list image versions and read build logs.",
        subcommands: [Status.self, List.self, Logs.self])
}

/// The options every image command shares: the configuration root and, in Debug builds, the
/// data folder and the guest binary (tests use temporary ones).
struct ImageOptions: ParsableArguments {
    @OptionGroup var rootOption: RootOption

    #if DEBUG
        @Option(
            name: .long,
            help: ArgumentHelp(
                "Use this folder as the data folder (Debug builds only).", valueName: "dir"))
        var dataRoot: String?

        @Option(
            name: .long,
            help: ArgumentHelp(
                "Use this file as the guest binary (Debug builds only).", valueName: "file"))
        var guestBinary: String?
    #endif

    /// The data folder the option names, if it exists in this build.
    var dataRootOverride: String? {
        #if DEBUG
            return dataRoot
        #else
            return nil
        #endif
    }

    /// The guest binary the option names, if it exists in this build.
    var guestBinaryOverride: String? {
        #if DEBUG
            return guestBinary
        #else
            return nil
        #endif
    }
}

/// What one image command needs: the configuration, the project, and read-only access to the
/// data folder.
struct ImageSession {
    let session: ConfigSession
    let options: ImageOptions
    let resolved: RunConfigResolver.Resolved
    /// The project of the current folder, or `nil` when no project records it.
    let projectID: String?
    let dataRoot: URL

    var context: CLIContext { session.context }

    /// The name of the live build log inside `images/.building/<build-id>/`.
    // Spec is silent on the file name (ruling R9 says "one file"). The build driver of task 17
    // writes this name.
    static let liveLogName = "build.log"

    /// Loads the configuration. Returns `nil` after printing the reason when it is invalid.
    /// With `needsProject`, a folder with no project is refused (usage); without it, the
    /// Global file alone is used.
    static func make(
        context: CLIContext, options: ImageOptions, needsProject: Bool
    ) -> (ImageSession?, Int32) {
        let session = ConfigSession(
            context: context, root: options.rootOption.configRoot(in: context))
        let snapshot = session.loader.load()
        let resolver = RunConfigResolver(loader: session.loader)
        let resolved: RunConfigResolver.Resolved
        do throws(AviaryError) {
            do throws(AviaryError) {
                resolved = try resolver.resolve(snapshot, projectFolder: context.currentDirectory)
            } catch  where error.code == .notFound {
                // Spec is silent on a folder no project records. The commands that need the
                // project refuse it; the others use the Global file and say so.
                if needsProject {
                    session.printProblem(
                        "No project is recorded for \(session.shown(context.currentDirectory))",
                        hint: "run the command inside a project folder")
                    return (nil, ExitStatus.usage)
                }
                context.printError(session.noProjectNote)
                resolved = try resolver.resolve(snapshot, projectFolder: nil)
            }
        } catch {
            session.printError(error)
            return (nil, ExitStatus.of(error))
        }
        let home = URL(fileURLWithPath: context.homeDirectory, isDirectory: true)
        let root: URL
        if let override = options.dataRootOverride {
            root = URL(fileURLWithPath: context.absolutePath(override), isDirectory: true)
        } else {
            root = DataFolder.resolveRoot(
                home: home, storageRoot: resolved.config.settings.storage?.root)
        }
        return (
            ImageSession(
                session: session, options: options, resolved: resolved,
                projectID: resolved.project?.projectID, dataRoot: root),
            ExitStatus.valid
        )
    }

    /// The database file, or `nil` when the data folder has none yet.
    var databaseURL: URL? {
        let url = dataRoot.appendingPathComponent(AviaryDatabase.fileName, isDirectory: false)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Runs `body` on a read-only connection. With no database, `body` runs on none and the
    /// caller reads that as "nothing recorded".
    func read<T>(_ body: (GRDB.Database) throws -> T, whenMissing: T) throws -> T {
        guard let url = databaseURL else { return whenMissing }
        var configuration = Configuration()
        configuration.readonly = true
        do {
            let queue = try DatabaseQueue(path: url.path, configuration: configuration)
            return try queue.read(body)
        } catch let error as AviaryError {
            throw error
        } catch {
            throw AviaryError(
                .internal,
                message: "The database at \(session.shown(url.path)) could not be read: \(error)")
        }
    }

    /// The bytes of the build log: the stored blob once the build has ended, else the live file.
    /// `nil` when neither exists yet.
    func logBytes(of build: ImageBuild) throws -> Data? {
        if let hash = build.logBlob {
            return try Self.readBlob(hash: hash, in: dataRoot)
        }
        let live = dataRoot.appendingPathComponent(
            "images/.building/\(build.id)/\(Self.liveLogName)")
        // The build id comes from the database or the command line; it must not leave the folder.
        guard !build.id.contains("/"), !build.id.contains("..") else { return nil }
        return try? Data(contentsOf: live)
    }

    /// Reads a blob of spec 13.11 without opening the data folder for writing, so the read-only
    /// rule of Q2 holds (`BlobStore` needs a `DataFolder`, which only `open` can make, and
    /// `open` creates folders).
    static func readBlob(hash: String, in root: URL) throws -> Data {
        guard ContentHash.isSHA256Hex(hash) else {
            throw AviaryError(.invalidState, message: "\"\(hash)\" is not a blob hash.")
        }
        let characters = Array(hash)
        let url = root.appendingPathComponent("blobs", isDirectory: true)
            .appendingPathComponent(String(characters[0...1]), isDirectory: true)
            .appendingPathComponent(String(characters[2...3]), isDirectory: true)
            .appendingPathComponent("\(hash).lz4", isDirectory: false)
        guard let stored = try? Data(contentsOf: url) else {
            throw AviaryError(.notFound, message: "The log blob \(hash) is missing.")
        }
        guard let data = try? (stored as NSData).decompressed(using: .lz4) as Data,
            ContentHash.sha256Hex(data) == hash
        else {
            throw AviaryError(.internal, message: "The log blob \(hash) is damaged.")
        }
        return data
    }

    /// Prints `error` and returns its exit status.
    func fail(_ error: any Error) -> Int32 {
        if let error = error as? AviaryError {
            session.printError(error)
            return ExitStatus.of(error)
        }
        context.printError("error: \(error)")
        return ExitStatus.failure
    }

    /// The current image key, or `nil` with the reason it cannot be computed. It needs the
    /// current base image and the guest binary (spec 8.4 step 1).
    func currentKey(effective: EffectiveImage, agent: String, guest: GuestOS) -> (
        key: String?, reason: String?
    ) {
        guard let base = effective.base else {
            return (nil, "the base image has no name")
        }
        let baseImage: Image?
        do {
            baseImage = try read(
                {
                    try $0.currentImage(
                        in: .base(baseDefinition: base, agentId: agent, guest: guest))
                },
                whenMissing: nil)
        } catch {
            return (nil, "the base image could not be read")
        }
        guard let baseImage, let digest = baseImage.digest else {
            return (nil, "no base image is built")
        }
        let hex = digest.hasPrefix("sha256:") ? String(digest.dropFirst(7)) : digest
        guard ContentHash.isSHA256Hex(hex) else {
            return (nil, "the base image digest is not a SHA-256")
        }
        guard let guestFile = guestBinaryPath else {
            return (nil, "the guest binary was not found")
        }
        do {
            let binary = try GuestBinary.read(
                at: URL(fileURLWithPath: guestFile), appVersion: "0.0.0")
            let key = try ImageKey.compute(
                ImageKey.Inputs(
                    image: effective, baseImageDigest: hex, guestBinarySHA256: binary.sha256,
                    stepFormatVersion: StepFormat.version))
            return (key, nil)
        } catch {
            return (nil, "the key could not be computed")
        }
    }

    /// The guest binary: the Debug option, else the one in the app bundle
    /// (`Contents/Resources/guest/`, spec 15.4), found from this executable in `Contents/Helpers/`.
    var guestBinaryPath: String? {
        if let override = options.guestBinaryOverride {
            return context.absolutePath(override)
        }
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
            return nil
        }
        let path = executable.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/guest/aviary-guest-linux-arm64").path
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }
}

/// Text helpers shared by the three commands.
enum ImageText {
    /// `micros` as `2026-11-20 14:03 UTC`.
    static func time(_ micros: EpochMicroseconds?) -> String {
        guard let micros else { return "-" }
        let date = Date(timeIntervalSince1970: Double(micros) / 1_000_000)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        return String(
            format: "%04d-%02d-%02d %02d:%02d UTC", c.year!, c.month!, c.day!, c.hour!, c.minute!)
    }

    /// A digest cut for a table: `sha256:` and the first 12 characters.
    static func shortDigest(_ digest: String?) -> String {
        guard let digest else { return "-" }
        let hex = digest.hasPrefix("sha256:") ? String(digest.dropFirst(7)) : digest
        return "sha256:" + hex.prefix(12)
    }

    /// Rows as a table with two spaces between columns; the last column is not padded.
    static func table(_ rows: [[String]]) -> [String] {
        guard let first = rows.first else { return [] }
        var widths = [Int](repeating: 0, count: first.count)
        for row in rows {
            for (index, cell) in row.enumerated() { widths[index] = max(widths[index], cell.count) }
        }
        return rows.map { row in
            row.enumerated().map { index, cell in
                index == row.count - 1
                    ? cell : cell.padding(toLength: widths[index], withPad: " ", startingAt: 0)
            }.joined(separator: "  ")
        }
    }

    /// The words for why a version is outdated.
    static func reasons(_ reasons: Set<OutdatedReason>, maxAgeDays: Int) -> String {
        var parts: [String] = []
        if reasons.contains(.keyChanged) {
            parts.append("the image settings, the base image or the guest changed")
        }
        if reasons.contains(.pastAge) { parts.append("it is older than \(maxAgeDays) days") }
        return parts.joined(separator: "; ")
    }
}

extension ImageCommand {
    /// `aviary image status [--agent <id>]`.
    struct Status: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print the project's image status, current version and digest.")

        @Option(help: "The agent. Only claude-code in this version.")
        var agent: String = AgentOption.firstVersionAgent

        @OptionGroup var options: ImageOptions

        func perform(in context: CLIContext) async -> Int32 {
            let (made, status) = ImageSession.make(
                context: context, options: options, needsProject: true)
            guard let image = made, let projectID = image.projectID else { return status }
            if let refusal = AgentOption.showRefusal(agent) {
                image.session.printProblem(refusal.problem, hint: refusal.hint)
                return ExitStatus.usage
            }
            do {
                return try show(image, projectID: projectID)
            } catch {
                return image.fail(error)
            }
        }

        private func show(_ image: ImageSession, projectID: String) throws -> Int32 {
            let context = image.context
            let effective = try EffectiveImage(image.resolved.config)
            let settings = ImageSettings(image.resolved.config.settings.images)
            let guest = GuestOS(rawValue: effective.os.rawValue) ?? .linux
            let line = ImageLine.project(projectId: projectID, agentId: agent, guest: guest)
            let (versions, builds, vms): ([Image], [ImageBuild], [VM]) = try image.read(
                { db -> ([Image], [ImageBuild], [VM]) in
                    (try db.images(in: line), try db.imageBuilds(in: line), try VM.fetchAll(db))
                }, whenMissing: ([], [], []))

            // Spec is silent on a key that cannot be computed. With a current version, Outdated
            // is then judged by age only, and a note says so. Without one the key is not used.
            let current = versions.first { $0.current && $0.state != .deleting }
            var key = current?.imageKey ?? ""
            if let current {
                let computed = image.currentKey(effective: effective, agent: agent, guest: guest)
                if let value = computed.key {
                    key = value
                } else if let reason = computed.reason {
                    key = current.imageKey
                    context.printError(
                        "note: the image key was not checked because \(reason); "
                            + "only the age of the image is judged.")
                }
            }
            let report = ImageStatusReport.evaluate(
                versions: versions, builds: builds, currentKey: key,
                maxAgeDays: settings.maxAgeDays,
                now: EpochMicroseconds(Date().timeIntervalSince1970 * 1_000_000), vms: vms)

            context.print("Status: \(report.status.label)")
            context.print("Project: \(projectID)")
            context.print("Agent: \(agent)")
            if let version = report.current {
                context.print("Version: \(version.version) (\(version.id))")
                context.print("Digest: \(version.digest ?? "-")")
                context.print("Built: \(ImageText.time(version.builtAt))")
            } else {
                context.print("Version: none")
            }
            context.print("In use: \(report.inUse)")
            if !report.outdatedReasons.isEmpty {
                context.print(
                    "Outdated: "
                        + ImageText.reasons(report.outdatedReasons, maxAgeDays: settings.maxAgeDays)
                )
            }
            if let build = report.activeBuild {
                context.print("Build: \(build.id) is \(build.state.rawValue)")
            }
            if report.status == .buildFailed, let failed = report.lastEndedBuild {
                let step = failed.failedStep.map { " at step \"\($0)\"" } ?? ""
                context.print("Last build: \(failed.id) \(failed.state.rawValue)\(step)")
            }
            context.print("Runs: " + runText(report.run, versions: versions))
            return ExitStatus.valid
        }

        private func runText(_ action: ImageRunAction, versions: [Image]) -> String {
            switch action {
            case .use(let id, let warning):
                let number = versions.first { $0.id == id }?.version
                let base = "use version \(number.map(String.init) ?? id)"
                return warning.map { "\(base). \($0.message)" } ?? base
            case .waitForBuild:
                return "wait for the build that is running"
            case .startBuildAndWait:
                return "start the first build and wait for it"
            case .fail(let message):
                return "fail. \(message)"
            }
        }
    }

    /// `aviary image list`.
    struct List: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "List base images and the project's image versions.")

        @OptionGroup var options: ImageOptions

        func perform(in context: CLIContext) async -> Int32 {
            let (made, status) = ImageSession.make(
                context: context, options: options, needsProject: false)
            guard let image = made else { return status }
            do {
                let (bases, versions, vms): ([Image], [Image], [VM]) = try image.read(
                    { db -> ([Image], [Image], [VM]) in
                        let bases = try Image.fetchAll(
                            db,
                            sql: """
                                SELECT * FROM images WHERE kind = 'base'
                                ORDER BY baseDefinition, agentId, version DESC
                                """)
                        var versions: [Image] = []
                        if let projectID = image.projectID {
                            versions = try Image.fetchAll(
                                db,
                                sql: """
                                    SELECT * FROM images WHERE kind = 'project' AND projectId = ?
                                    ORDER BY agentId, version DESC
                                    """,
                                arguments: [projectID])
                        }
                        return (bases, versions, try VM.fetchAll(db))
                    }, whenMissing: ([], [], []))
                context.print("Base images")
                for line in Self.table(bases, vms: vms, withBase: true) { context.print(line) }
                if let projectID = image.projectID {
                    context.print("")
                    context.print("Image versions of project \(projectID)")
                    for line in Self.table(versions, vms: vms, withBase: false) {
                        context.print(line)
                    }
                }
                return ExitStatus.valid
            } catch {
                return image.fail(error)
            }
        }

        private static func table(_ images: [Image], vms: [VM], withBase: Bool) -> [String] {
            guard !images.isEmpty else { return ["  none"] }
            var rows = [
                [
                    withBase ? "Base" : "Agent", "Version", "ID", "State", "Current", "Digest",
                    "Built", "In use",
                ]
            ]
            for item in images {
                rows.append([
                    withBase ? (item.baseDefinition ?? "-") : (item.agentId ?? "-"),
                    String(item.version), item.id, item.state.rawValue, item.current ? "yes" : "no",
                    ImageText.shortDigest(item.digest), ImageText.time(item.builtAt),
                    String(ImageUse.inUseCount(of: [item.id], vms: vms)),
                ])
            }
            return ImageText.table(rows)
        }
    }

    /// `aviary image logs [<build-id>] [-f]`.
    struct Logs: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print or follow a build log.")

        @Argument(help: "The build. Without it, the latest build of the project's image.")
        var buildID: String?

        @Flag(name: .shortAndLong, help: "Follow the log until the build ends.")
        var follow = false

        @OptionGroup var options: ImageOptions

        /// How long follow mode waits between looks.
        static let pollInterval: Duration = .milliseconds(200)

        func perform(in context: CLIContext) async -> Int32 {
            let (made, status) = ImageSession.make(
                context: context, options: options, needsProject: buildID == nil)
            guard let image = made else { return status }
            do {
                guard let build = try find(image) else { return ExitStatus.usage }
                return try await print(build, in: image)
            } catch {
                return image.fail(error)
            }
        }

        /// The build to show, or `nil` after printing why there is none.
        private func find(_ image: ImageSession) throws -> ImageBuild? {
            let build: ImageBuild?
            if let buildID {
                build = try image.read({ try $0.imageBuild(id: buildID) }, whenMissing: nil)
                if build == nil {
                    image.session.printProblem("No build \(buildID) exists")
                }
            } else {
                let line = ImageLine.project(
                    projectId: image.projectID ?? "", agentId: AgentOption.firstVersionAgent,
                    guest: .linux)
                build = try image.read({ try $0.imageBuilds(in: line).first }, whenMissing: nil)
                if build == nil {
                    image.session.printProblem(
                        "No build exists for this project", hint: "run: aviary image build")
                }
            }
            return build
        }

        private func print(_ first: ImageBuild, in image: ImageSession) async throws -> Int32 {
            var offset = 0
            var build = first
            while true {
                // The state is read before the log, so a build seen as ended has its whole log.
                let ended = build.state != .queued && build.state != .running
                let data = try image.logBytes(of: build) ?? Data()
                if data.count > offset {
                    var chunk = data.subdata(in: offset..<data.count)
                    if follow && !ended {
                        // Only whole lines while the build runs, so no character is cut.
                        if let cut = chunk.lastIndex(of: 0x0A) {
                            chunk = chunk.prefix(through: cut)
                        } else {
                            chunk = Data()
                        }
                    }
                    offset += chunk.count
                    if !chunk.isEmpty {
                        image.context.writeOutput(String(decoding: chunk, as: UTF8.self))
                    }
                }
                if ended || !follow { break }
                try? await Task.sleep(for: Self.pollInterval)
                let id = build.id
                if let next = try image.read({ try $0.imageBuild(id: id) }, whenMissing: nil) {
                    build = next
                }
            }
            if offset == 0 {
                image.context.printError("The build \(build.id) has no log yet.")
            }
            return ExitStatus.valid
        }
    }
}
