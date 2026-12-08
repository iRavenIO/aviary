import AviaryKit
import Foundation
import Observation

// The golden images of the Images page (premium plan E6a and E6b). Code name: custom image.
// The order of the calls is that of `aviary image golden`: list, then New or Edit through an
// `ImageSessionModel`, Rename tag, and Delete after a confirm. Every text from the daemon is
// kept as one plain line; the views show it as plain text.

/// The golden images of every project, per agent, and the actions on them.
@MainActor @Observable public final class GoldenImagesModel {
    /// Every golden image the daemon listed.
    public private(set) var images: [CustomImageSummary] = []
    /// True once a list has come.
    public private(set) var loaded = false
    /// The last action's failure, as one sentence.
    public private(set) var error: String? {
        didSet { AppLog.showed(error, on: "GoldenImagesModel") }
    }
    /// The last action's success, as one sentence.
    public private(set) var notice: String?
    /// The golden image whose delete waits for the confirm.
    public private(set) var pendingDelete: CustomImageSummary?
    /// The golden image whose series tag is being renamed.
    public private(set) var renaming: CustomImageSummary?
    /// The typed new tag; empty removes the tag.
    public var renameDraft = ""
    /// The open session sheet.
    public private(set) var session: ImageSessionModel?

    @ObservationIgnored private let client: (any GoldenImagesClient)?
    @ObservationIgnored private let pause: @Sendable () async -> Void
    @ObservationIgnored private var closingSession = false

    public init(
        client: (any GoldenImagesClient)?,
        pause: @escaping @Sendable () async -> Void = {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    ) {
        self.client = client
        self.pause = pause
    }

    /// True when the app has a daemon to ask.
    public var hasClient: Bool { client != nil }

    // MARK: Reading

    /// Reads the golden images of every project and agent.
    public func load() async {
        guard let client else { return }
        do {
            images = try await client.listCustomImages(ListCustomImagesRequest())
            loaded = true
        } catch {
            self.error = Self.sentence(error)
        }
    }

    /// The agents to show: those with a base image and those with a golden image, sorted.
    public func agents(withBase base: [String]) -> [String] {
        Array(Set(base).union(images.map(\.agentId))).sorted()
    }

    /// The golden images of `agent`: by project path, then newest version first.
    public func images(of agent: String) -> [CustomImageSummary] {
        images.filter { $0.agentId == agent }.sorted { lhs, rhs in
            if lhs.projectPath != rhs.projectPath { return lhs.projectPath < rhs.projectPath }
            let (l, r) = (Self.versionOrder(lhs.version), Self.versionOrder(rhs.version))
            return l != r ? l > r : lhs.createdAt > rhs.createdAt
        }
    }

    /// The golden images of one project and agent, newest first.
    public func images(projectPath: String, agent: String) -> [CustomImageSummary] {
        images(of: agent).filter { $0.projectPath == projectPath }
    }

    /// The tags of one project and agent, sorted, each once.
    public func tags(projectPath: String, agent: String) -> [CustomImageTag] {
        Array(Set(images(projectPath: projectPath, agent: agent).compactMap(\.tag))).sorted()
    }

    /// The minor and patch of `v0.<minor>.<patch>`; (-1, -1) for other text.
    public nonisolated static func versionOrder(_ version: String) -> (Int, Int) {
        let parts = version.dropFirst().split(separator: ".").map { Int($0) }
        guard version.hasPrefix("v"), parts.count == 3, let minor = parts[1], let patch = parts[2]
        else { return (-1, -1) }
        return (minor, patch)
    }

    // MARK: Sessions

    /// Opens the sheet of a New session for `projectRoot` and `agentId`. False, with the
    /// reason in `error`, when a field breaks a rule.
    @discardableResult
    public func startNew(projectRoot: String, agentId: String, tag: String = "") -> Bool {
        var checked: CustomImageTag?
        let text = tag.trimmingCharacters(in: .whitespaces)
        if !text.isEmpty {
            guard let made = CustomImageTag(text) else {
                error = CustomImageTag.ruleMessage
                return false
            }
            checked = made
        }
        return open { () throws(AviaryError) in
            try StartImageSessionRequest(
                projectRoot: projectRoot, agentId: agentId, mode: .new, tag: checked)
        }
    }

    /// Opens the sheet of an Edit session from `image`: the next version of its series.
    @discardableResult
    public func startEdit(_ image: CustomImageSummary) -> Bool {
        open(sourceTag: image.tag) { () throws(AviaryError) in
            try StartImageSessionRequest(
                projectRoot: image.projectPath, agentId: image.agentId, mode: .edit,
                sourceId: image.id)
        }
    }

    private func open(
        sourceTag: CustomImageTag? = nil,
        _ make: () throws(AviaryError) -> StartImageSessionRequest
    ) -> Bool {
        guard let client, session == nil else { return false }
        let request: StartImageSessionRequest
        do throws(AviaryError) {
            request = try make()
        } catch {
            self.error = Self.plain(error.message)
            return false
        }
        error = nil
        notice = nil
        session = ImageSessionModel(
            client: client, request: request, sourceTag: sourceTag, pause: pause)
        return true
    }

    /// The sheet closes: the session is cancelled unless it made an image, then the list is
    /// read again.
    public func closeSession() async {
        guard let session, !closingSession else { return }
        closingSession = true
        defer { closingSession = false }
        await session.close()
        if case .done(let version, _) = session.phase {
            notice =
                version.isEmpty
                ? "Created the golden image." : "Created the golden image \(version)."
        }
        self.session = nil
        await load()
    }

    // MARK: Rename tag

    public func beginRename(_ image: CustomImageSummary) {
        renaming = image
        renameDraft = image.tag?.rawValue ?? ""
    }

    public func cancelRename() {
        renaming = nil
        renameDraft = ""
    }

    /// Renames the series of `renaming`; an empty draft removes its tag. A tag that breaks the
    /// rule is refused before any call.
    public func commitRename() async {
        guard let client, let image = renaming else { return }
        let text = renameDraft.trimmingCharacters(in: .whitespaces)
        var tag: CustomImageTag?
        if !text.isEmpty {
            guard let made = CustomImageTag(text) else {
                error = CustomImageTag.ruleMessage
                return
            }
            tag = made
        }
        do {
            try await client.renameCustomImageTag(
                RenameCustomImageTagRequest(imageId: image.id, newTag: tag))
            error = nil
            notice =
                tag.map { "The series has the tag \($0.rawValue)." } ?? "The series has no tag."
            renaming = nil
            renameDraft = ""
        } catch {
            self.error = Self.sentence(error)
        }
        await load()
    }

    // MARK: Delete

    /// Asks first: the view shows a confirm whose default is Cancel.
    public func requestDelete(_ image: CustomImageSummary) { pendingDelete = image }

    public func cancelDelete() { pendingDelete = nil }

    /// Deletes the version of `pendingDelete`. A version in use is refused by the daemon.
    public func confirmDelete() async {
        guard let image = pendingDelete else { return }
        pendingDelete = nil
        await delete(image)
    }

    /// Deletes `image` once the person confirmed it. The alert passes the image it showed, as
    /// its dismissal clears `pendingDelete` before this runs.
    public func delete(_ image: CustomImageSummary) async {
        guard let client else { return }
        pendingDelete = nil
        do {
            try await client.deleteCustomImage(image.id)
            error = nil
            notice = "Deleted the golden image \(Self.plain(image.version))."
        } catch {
            self.error = Self.sentence(error)
        }
        await load()
    }

    // MARK: Choice per project and agent (E6c)

    /// Saves which golden image the runs of `projectRoot` and `agentId` use.
    /// - Returns: nil when saved, else the reason as one sentence.
    public func setChoice(
        _ choice: CustomImageChoice, projectRoot: String, agentId: String
    ) async -> String? {
        guard let client else { return "Aviary has no daemon to ask." }
        do {
            try await client.setCustomImageChoice(
                SetCustomImageChoiceRequest(
                    projectRoot: projectRoot, agentId: agentId, choice: choice))
            return nil
        } catch {
            return Self.sentence(error)
        }
    }

    // MARK: Text

    /// An error as one plain sentence.
    public nonisolated static func sentence(_ error: any Error) -> String {
        let text = ErrorText.plain(error)
        let line = plain(text)
        return line.isEmpty ? "The daemon refused the request." : sentenceEnd(line)
    }

    /// `text` with every control character, newlines included, made a space, runs of spaces
    /// joined, and the ends trimmed: one plain line.
    public nonisolated static func plain(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        var lastSpace = false
        for scalar in text.unicodeScalars {
            let category = scalar.properties.generalCategory
            let space =
                category == .control || category == .format || category == .lineSeparator
                || category == .paragraphSeparator || scalar == " "
            if space {
                if !lastSpace { scalars.append(" ") }
                lastSpace = true
            } else {
                scalars.append(scalar)
                lastSpace = false
            }
        }
        return String(scalars).trimmingCharacters(in: .whitespaces)
    }

    /// `text` with a full stop at its end when it has none.
    public nonisolated static func sentenceEnd(_ text: String) -> String {
        guard let last = text.last else { return text }
        return ".!?".contains(last) ? text : text + "."
    }

    // MARK: Previews

    /// For render tests: a list with no daemon behind it.
    public func setPreview(images: [CustomImageSummary], error: String? = nil) {
        self.images = images
        self.error = error
        loaded = true
    }
}
