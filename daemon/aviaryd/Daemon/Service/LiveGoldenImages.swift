import AviaryImages
import AviaryKit
import AviaryStorage
import AviaryVM
import AviaryWorkspace
import Darwin
import Foundation

// The live golden image calls: the custom image store, the image
// session driver and the queries of migration 8 behind the nine golden image calls.
// `DaemonAPI` has checked the form of every argument; here the root is resolved to a registered
// project, the agent must be known, and an Edit's source must belong to that project and agent.

/// What a session of one project starts with: the base line and the build network of its image
/// section.
struct GoldenSessionSettings: Sendable {
    var baseDefinition: String
    var network: BuildNetworkPolicy
}

struct LiveGoldenImages: GoldenImageManaging {
    /// The store whose delete waits while a session clones the version (`driver.isSourceInUse`).
    let store: CustomImageStore
    let driver: ImageSessionDriver
    let database: AviaryDatabase
    let folder: DataFolder
    let guestVersion: String
    /// The version of agent `id`'s definition. Throws for an agent Aviary does not know.
    let agentVersion: @Sendable (String) throws(AviaryError) -> String
    /// The base line and the build network of the project at the canonical root.
    let settings: @Sendable (String) async throws(AviaryError) -> GoldenSessionSettings

    // MARK: List

    func list(projectRoot: String?, agentId: String?) async throws(AviaryError)
        -> [CustomImageSummary]
    {
        let projectId = try await projectRoot.asyncMap { root async throws(AviaryError) in
            try await store.resolveProject(root: root).id
        }
        if let agentId { _ = try agentVersion(agentId) }
        let driver = driver
        return try await store.list(projectId: projectId, agentId: agentId).map {
            listing throws(AviaryError) in
            let image = listing.image
            return CustomImageSummary(
                id: image.id, agentId: image.agentId, projectId: image.projectId,
                projectPath: image.projectPath,
                tag: try image.tag.map { tag throws(AviaryError) in try CustomImageTag.parse(tag) },
                version: image.versionText, sizeBytes: image.sizeBytes,
                createdAt: image.createdAt,
                inUse: listing.inUse || driver.isSourceInUse(image.id))
        }
    }

    // MARK: Sessions

    func startSession(_ request: StartImageSessionRequest) async throws(AviaryError)
        -> ImageSessionStarted
    {
        try request.validate()
        let project = try await store.resolveProject(root: request.projectRoot)
        let fallbackVersion = try agentVersion(request.agentId)
        let settings = try await settings(project.path)
        let plan: ImageSessionPlan
        switch request.mode {
        case .new:
            plan = try await newPlan(
                project: project, request: request, settings: settings,
                fallbackVersion: fallbackVersion)
        case .edit:
            plan = try await editPlan(
                project: project, request: request, settings: settings,
                fallbackVersion: fallbackVersion)
        }
        let id = try await driver.start(plan)
        return ImageSessionStarted(sessionId: id, state: .starting)
    }

    /// New: a clone of the current ready base of the project's base line.
    private func newPlan(
        project: CustomImageProject, request: StartImageSessionRequest,
        settings: GoldenSessionSettings, fallbackVersion: String
    ) async throws(AviaryError) -> ImageSessionPlan {
        let line = ImageLine.base(
            baseDefinition: settings.baseDefinition, agentId: request.agentId, guest: .linux)
        let found: Image?
        do {
            found = try await database.read { db in try db.currentImage(in: line) }
        } catch {
            throw Self.mapped(error, "read the base image")
        }
        guard let base = found, base.state == .ready, let baseID = BaseImageID(rawValue: base.id)
        else {
            throw AviaryError(.imageMissing, message: ImageStore.noBaseMessage)
        }
        let store = ImageStore(folder: folder)
        guard store.hasDisk(base) else {
            throw AviaryError(.imageMissing, message: ImageStore.goneMessage(base))
        }
        let disk = try store.disk(of: base)
        return ImageSessionPlan(
            project: project, agentId: request.agentId, mode: .new, source: nil,
            baseImageId: base.id, startImage: .base(baseID), sourceDisk: disk,
            tag: request.tag?.rawValue, network: settings.network, guestVersion: guestVersion,
            agentVersion: Self.agentVersion(in: base.manifest) ?? fallbackVersion)
    }

    /// Edit: a clone of a golden image of this project and agent, never of another's.
    private func editPlan(
        project: CustomImageProject, request: StartImageSessionRequest,
        settings: GoldenSessionSettings, fallbackVersion: String
    ) async throws(AviaryError) -> ImageSessionPlan {
        guard let sourceId = request.sourceId else {
            throw AviaryError(.invalidState, message: "Edit needs a golden image to start from.")
        }
        let found: CustomImage?
        do {
            found = try await database.read { db in try db.customImage(id: sourceId) }
        } catch {
            throw Self.mapped(error, "read the golden image")
        }
        guard let source = found else {
            throw AviaryError(.notFound, message: "The golden image \(sourceId) does not exist.")
        }
        guard source.projectId == project.id, source.agentId == request.agentId,
            source.projectPath == project.path, source.state == .ready
        else {
            throw AviaryError(
                .invalidState,
                message: "The golden image to edit belongs to another project or agent.")
        }
        return ImageSessionPlan(
            project: project, agentId: request.agentId, mode: .edit, source: source,
            baseImageId: source.baseImageId, startImage: .custom(source.id),
            sourceDisk: try store.disk(of: source), tag: request.tag?.rawValue,
            network: settings.network, guestVersion: guestVersion,
            agentVersion: Self.agentVersion(in: source.manifest) ?? fallbackVersion)
    }

    /// A database error is not sent to the client as it is; it can hold row text.
    static func mapped(_ error: any Error, _ action: String) -> AviaryError {
        (error as? AviaryError) ?? AviaryError(.internal, message: "Aviary could not \(action).")
    }

    /// The `agentVersion` a manifest recorded, or nil.
    static func agentVersion(in manifest: RecordJSON?) -> String? {
        struct Recorded: Decodable { var agentVersion: String }
        guard let manifest, let data = try? JSONEncoder().encode(manifest),
            let recorded = try? JSONDecoder().decode(Recorded.self, from: data),
            !recorded.agentVersion.isEmpty
        else { return nil }
        return recorded.agentVersion
    }

    func sessionStatus(_ id: BuildID) async throws(AviaryError) -> ImageSessionStatusReply {
        try driver.status(id)
    }

    func openSessionShell(_ id: BuildID, rows: Int, columns: Int) async throws(AviaryError)
        -> FileHandle
    {
        try await driver.openShell(id, rows: rows, columns: columns)
    }

    /// The session fixes the project and agent: a Create names only the session, so a session of
    /// one project can never be saved for another.
    func create(_ request: CreateCustomImageRequest) async throws(AviaryError)
        -> CreateCustomImageReply
    {
        try await driver.create(
            request.sessionId, tag: request.tag?.rawValue,
            allowFoundFiles: request.allowFoundFiles)
    }

    func cancelSession(_ id: BuildID) async throws(AviaryError) {
        try await driver.cancel(id)
    }

    /// Daemon stop: every open session ends and its folders go.
    func endAll() async {
        await driver.endAll()
    }

    // MARK: Versions

    func renameTag(_ id: CustomImageID, to tag: CustomImageTag?) async throws(AviaryError) {
        try await store.renameTag(id: id, newTag: tag?.rawValue)
    }

    func delete(_ id: CustomImageID) async throws(AviaryError) {
        try await store.delete(id: id)
    }

    func setChoice(_ request: SetCustomImageChoiceRequest) async throws(AviaryError) {
        try request.validate()
        let project = try await store.resolveProject(root: request.projectRoot)
        _ = try agentVersion(request.agentId)
        guard let choice = CustomImageStoredChoice(rawValue: request.choice.rawValue) else {
            throw AviaryError(.invalidState, message: "The choice is not valid.")
        }
        let agentId = request.agentId
        do {
            try await database.write { db in
                try db.setCustomImageChoice(choice, projectId: project.id, agentId: agentId)
            }
        } catch {
            throw Self.mapped(error, "save the choice")
        }
    }
}

extension Optional {
    fileprivate func asyncMap<T>(
        _ transform: (Wrapped) async throws(AviaryError) -> T
    ) async throws(AviaryError) -> T? {
        guard let value = self else { return nil }
        return try await transform(value)
    }
}

// MARK: The project copy

/// The project root of a session, held open from the VM's start to the end of the copy.
final class SessionProjectRoot: VerifiedShareFolder {
    let root: ShareRoot

    init(root: ShareRoot) { self.root = root }

    func verify() throws(AviaryError) {
        do {
            try root.verify()
        } catch {
            throw LiveSessionWorkspace.mapped(error)
        }
    }
}

/// The copy rules of a project: `run.filesystem.vmLocal` and `run.security.exclude`.
struct SessionCopyRules: Sendable {
    var vmLocalNames: [String] = CloneWalk.defaultVMLocalNames
    var exclude: [String] = []
}

/// The live project copy of image sessions: the project root is opened and checked as a run's
/// is (`ShareRoot`, the forbidden folders), and `SessionCopy` copies it with a run's rules
/// through the session's build folder into `vms/<vm-id>/share/workspace`.
struct LiveSessionWorkspace: ImageSessionWorkspace {
    let data: DataFolder
    let forbidden: ForbiddenFolders
    let rules: @Sendable (String) throws(AviaryError) -> SessionCopyRules

    func share(projectRoot: String) async throws(AviaryError) -> any VerifiedShareFolder {
        let forbidden = forbidden
        let root: ShareRoot
        do {
            root = try await Task.detached(executorPreference: DiskWork.executor) {
                try ShareRoot.open(path: projectRoot, forbidden: forbidden, kind: .project)
            }.value
        } catch {
            throw Self.mapped(error)
        }
        return SessionProjectRoot(root: root)
    }

    func copy(_ project: any VerifiedShareFolder, session: BuildID, into vm: VMID)
        async throws(AviaryError)
    {
        guard let opened = project as? SessionProjectRoot else {
            throw AviaryError(.internal, message: "The project root was not opened by Aviary.")
        }
        let rules = try rules(opened.root.url.path)
        let data = data
        let forbidden = forbidden
        do {
            try await Task.detached(executorPreference: DiskWork.executor) {
                let share = try ShareRoot.open(
                    path: try data.shareFolder(vm).path, forbidden: forbidden, kind: .workspace)
                defer { share.close() }
                try SessionCopy(
                    data: data, vmLocalNames: rules.vmLocalNames, exclude: rules.exclude
                ).build(project: opened.root, share: share, session: session, vm: vm)
            }.value
        } catch {
            throw Self.mapped(error)
        }
    }

    func release(_ project: any VerifiedShareFolder) {
        (project as? SessionProjectRoot)?.root.close()
    }

    static func mapped(_ error: any Error) -> AviaryError {
        (error as? AviaryError) ?? AviaryError(.shareRefused, message: "\(error)")
    }
}
