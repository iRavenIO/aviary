import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The VM images tab of the Images page:
/// the base image with its facts and the log of a build, then the project images and the golden
/// images. The daemon builds the base image beside active runs.
struct VMImagesTab: View {
    @Environment(\.closedKeys) private var closed
    /// While the service is away, `ServiceNotice` speaks for the page.
    @Environment(\.serviceReachable) private var serviceReachable
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.cardGap) {
            if Self.isLoading(model, serviceReachable: serviceReachable) {
                LoadingStateView(sentence: Self.loadingSentence, shape: .rows(3))
            } else if Self.showsEmptyState(model) {
                emptyState
            } else {
                baseCard
                if model.isBuilding || !model.buildLog.isEmpty {
                    SectionCard("Build log") {
                        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                            // The build says what it is doing. The daemon sends
                            // no list of steps, so a spinner with one sentence, not a bar.
                            if model.isBuilding {
                                LoadingStateView(sentence: Self.buildingSentence)
                            }
                            if model.buildNeedsResume {
                                Button("Resume") { Task { await model.resumeLog() } }
                                    .buttonStyle(.primaryPill(busy: false))
                            }
                            BuildLogView(lines: model.buildLog)
                        }
                    }
                }
                projectList
                goldenList
            }
        }
    }

    static let keptSentence = "Runs and the images that were there are kept."
    static let buildingSentence = "Building the base image."
    static let loadingSentence = "Reading the images."

    /// The service has not told the images yet.
    static func isLoading(_ model: AppModel, serviceReachable: Bool) -> Bool {
        !model.imagesLoaded && serviceReachable && showsEmptyState(model)
    }

    // MARK: Empty state

    /// No base image and no build going or shown: the message.
    static func showsEmptyState(_ model: AppModel) -> Bool {
        let missing = model.baseImage == nil || model.baseImage?.status == .missing
        return missing && !model.isBuilding && model.buildLog.isEmpty
            && model.baseBuild == nil && model.baseBuildError == nil
    }

    // The width of the picker in the empty card.
    private static let pickerWidth = 420.0
    /// The agents in the app's bundle, read once.
    private static let agents = SetupModel.builtInAgents()

    /// The agent kept in Setup, so the picker recommends the same base.
    @AppStorage(SetupModel.chosenAgentKey) private var keptAgent = ""
    /// The person's pick on this page; nil until they pick.
    @State private var picked: String?

    private var baseChoices: [BaseImageChoice] {
        BaseImageChoice.choices(
            agents: Self.agents, recommendedId: keptAgent.isEmpty ? nil : keptAgent)
    }

    private var pickedBinding: Binding<String> {
        Binding(
            get: { picked ?? BaseImageChoice.defaultId(baseChoices) ?? SetupModel.agentId },
            set: { picked = $0 })
    }

    private var emptyState: some View {
        VStack(spacing: Tokens.Spacing.s) {
            if let state = model.baseState { BaseStateLabel(state: state) }
            // Virtual Machines with no base image.
            EmptyStateView(
                symbol: "shippingbox", title: "No base image yet",
                message: "Runs start from a Linux base image. Building it takes a few minutes."
            )
            // The real choices, the recommended one selected, then one build button.
            BaseImagePicker(choices: baseChoices, selection: pickedBinding)
                .frame(maxWidth: Self.pickerWidth)
            Button("Build Base Image") {
                let chosen = pickedBinding.wrappedValue
                UserDefaults.standard.set(chosen, forKey: SetupModel.chosenAgentKey)
                Task { await model.buildBase(agentId: chosen) }
            }
            .buttonStyle(.primaryPill(busy: model.isBuilding))
            .disabled(!model.isBuilding && !model.service.isRunning)
            .help(model.isBuilding ? "" : model.serviceAwayReason ?? "")
            if model.showsAutoRebuildOff {
                // The app starts no base build by itself when the key is off.
                Text(AppModel.autoRebuildOffText)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .multilineTextAlignment(.center)
            }
            if let free = model.freeDiskBytes {
                Text("\(Formatting.byteSize(free)) free")
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
            }
        }
        .fillsPage()
    }

    // MARK: Base image

    private var baseCard: some View {
        SectionCard("Base image") {
            VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                if let state = model.baseState {
                    BaseStateLabel(
                        state: state, version: model.baseImage.flatMap { versionText($0.version) })
                } else if let base = model.baseImage {
                    ImageStatusBadge(shownStatus(base), version: versionText(base.version))
                } else {
                    ImageStatusBadge(model.isBuilding ? .building : .missing)
                }
                if let reason = model.automaticBuildReason {
                    Text(BaseBuildText.automatic(reason))
                        .avStyle("body")
                        .foregroundStyle(Color.av.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if model.showsAutoRebuildOff {
                    // The app starts no base build by itself when the key is off.
                    Text(AppModel.autoRebuildOffText)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                }
                if let base = model.baseImage, base.version > 0 { imageTable(base) }
                if model.baseImageAgents.count > 1 { baseImagesPerAgent }
                // The action ends with one line that says what happened.
                if let error = model.baseBuildError {
                    ResultLine(text: error, tone: .failure, kept: Self.keptSentence)
                }
                if let ended = lastBuild {
                    ResultLine(text: ended.text, tone: ended.tone)
                }
            }
        }
    }

    /// One line per agent with a base image. A base row with no agent is
    /// shown under claude-code (`AppModel.baseFallbackAgent`).
    private var baseImagesPerAgent: some View {
        let lines = model.baseImages
        return VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Text("Base images per agent")
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
            ForEach(model.baseImageAgents, id: \.self) { agent in
                if let image = lines[agent] {
                    HStack(spacing: Tokens.Spacing.s) {
                        Text(verbatim: RunsRowMapper.agentName(agent))
                            .avStyle("body")
                            .foregroundStyle(Color.av.textPrimary)
                            .lineLimit(1)
                        Spacer(minLength: Tokens.Spacing.s)
                        ImageStatusBadge(
                            agentStatus(image, agent: agent), version: versionText(image.version))
                    }
                }
            }
        }
    }

    /// The status of an agent's base: Building only for the base the app follows.
    private func agentStatus(_ image: ImageSummary, agent: String) -> ImageStatus {
        shownStatus(image, followed: agent == model.baseImage?.agentId)
    }

    /// How the last build ended, with the tone of its result line.
    private var lastBuild: (text: String, tone: ResultLine.Tone)? {
        guard !model.isBuilding, let build = model.baseBuild else { return nil }
        let tone: ResultLine.Tone
        switch build.state {
        case .succeeded: tone = .success
        case .failed, .interrupted: tone = .failure
        case .cancelled, .queued, .running: tone = .neutral
        }
        return (BaseBuildText.ended(build), tone)
    }

    // MARK: Project images

    private var projectList: some View {
        SectionCard("Project images") {
            if model.projectImages.isEmpty {
                // The text. Project images are built at run start.
                EmptyNote("Project images appear here after a run builds one.")
            } else {
                let names = ProjectNames(model.projectImages.compactMap(\.projectId))
                VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                    ForEach(Array(model.projectImages.enumerated()), id: \.offset) {
                        index, image in
                        if index > 0 { ListRowLine() }
                        projectEntry(image, names: names)
                    }
                }
            }
        }
    }

    private func projectEntry(_ image: ImageSummary, names: ProjectNames) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            HStack(spacing: Tokens.Spacing.s) {
                Text(
                    verbatim: "\(image.projectId.map(names.shown) ?? "Project") · "
                        + RunsRowMapper.agentName(image.agentId)
                )
                .avStyle("bodyStrong")
                .foregroundStyle(Color.av.textPrimary)
                .lineLimit(1)
                .help(image.projectId ?? "")
                Spacer(minLength: Tokens.Spacing.s)
                ImageStatusBadge(shownStatus(image), version: versionText(image.version))
            }
            imageTable(image)
        }
    }

    // MARK: Golden images

    private var goldenList: some View {
        let golden = model.golden
        return SectionCard("Golden images") {
            VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                Text(
                    "Images you prepare by hand in a session, per project and agent. A run of "
                        + "the project uses the newest one unless its Settings say otherwise."
                )
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                if let lock = closed.off(.customImages) {
                    ClosedValue(lock.value, note: lock.by)
                }
                if serviceReachable, let error = golden.error {
                    ResultLine(text: error, tone: .failure)
                } else if let notice = golden.notice {
                    ResultLine(text: notice, tone: .success)
                }
                ForEach(golden.agents(withBase: model.baseImageAgents), id: \.self) { agent in
                    ListRowLine()
                    goldenAgent(agent)
                }
            }
        }
    }

    private func goldenAgent(_ agent: String) -> some View {
        let images = model.golden.images(of: agent)
        return VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            HStack(spacing: Tokens.Spacing.s) {
                Text(verbatim: RunsRowMapper.agentName(agent))
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(agent)
                if let base = model.baseImages[agent] {
                    ImageStatusBadge(
                        agentStatus(base, agent: agent), version: versionText(base.version)
                    )
                    .fixedSize()
                }
                Spacer(minLength: Tokens.Spacing.s)
                if closed.off(.customImages) == nil {
                    Button("New Golden Image…") { chooseProject(agent: agent) }
                        .buttonStyle(.secondaryPill)
                        .fixedSize()
                        .disabled(!model.service.isRunning || !model.golden.hasClient)
                        .help(
                            model.serviceAwayReason
                                ?? "Choose a project folder and open a session from the base image."
                        )
                }
            }
            if images.isEmpty {
                EmptyNote("No golden images for this agent.")
            } else {
                ForEach(images, id: \.id) { image in
                    GoldenImageRow(
                        image: image, golden: model.golden, enabled: model.service.isRunning)
                }
            }
        }
    }

    /// Asks for the project folder of a New session. The daemon refuses a folder that is not a
    /// registered project.
    private func chooseProject(agent: String) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose the project folder of the golden image."
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.golden.startNew(projectRoot: url.path, agentId: agent)
    }

    // MARK: Shared pieces

    private func imageTable(_ image: ImageSummary) -> some View {
        var rows = [KeyValueRow(key: "Agent", value: RunsRowMapper.agentName(image.agentId))]
        if image.kind == .project {
            // The base a project image is built on: the agent's base image.
            let base = model.baseImages[image.agentId].flatMap { versionText($0.version) }
            rows.append(KeyValueRow(key: "Base", value: base.map { "Base image \($0)" } ?? "None"))
        }
        rows.append(
            KeyValueRow(key: "Runs", value: VMImageRuns.text(image, runs: model.runs)))
        rows.append(
            KeyValueRow(
                key: "Size", value: image.sizeBytes.map { Formatting.byteSize($0) } ?? "Not known"))
        rows.append(
            KeyValueRow(
                key: "Built", value: image.builtAt.map { Formatting.timestamp($0) } ?? "Not built"))
        rows.append(
            KeyValueRow(
                key: "Digest",
                value: image.digest.map { Formatting.shortDigest($0) } ?? "Not known",
                monospaced: true))
        if image.kind == .base {
            rows.append(
                KeyValueRow(
                    key: "Free disk",
                    value: model.freeDiskBytes.map { Formatting.byteSize($0) } ?? "Not known"))
        }
        return KeyValueTable(rows: rows)
    }

    private func versionText(_ version: Int) -> String? { version > 0 ? "v\(version)" : nil }

    /// The base image shows Building while the app follows its build; `followed` is false for
    /// the base of another agent.
    private func shownStatus(_ image: ImageSummary, followed: Bool = true) -> ImageStatus {
        if image.kind == .base && followed && model.isBuilding { return .building }
        switch image.status {
        case .ready: return .ready
        case .building: return .building
        case .outdated: return .outdated
        case .buildFailed: return .buildFailed
        case .missing: return .missing
        case .inUse: return .inUse
        }
    }
}

/// The button that builds the base image, beside the page's title. A run may be active.
/// While a build runs it takes no click: the daemon has no cancel call in this client, and a second
/// request would only join the running build.
struct BaseBuildButton: View {
    let model: AppModel

    private var title: String {
        if let base = model.baseImage, base.status != .missing { return "Rebuild Base Image" }
        return "Build Base Image"
    }

    var body: some View {
        // A busy pill takes no second click and keeps its full colour.
        Button(title) { Task { await model.buildBase() } }
            .buttonStyle(.primaryPill(busy: model.isBuilding))
            .disabled(!model.isBuilding && !model.service.isRunning)
            .help(model.isBuilding ? "" : model.serviceAwayReason ?? "")
    }
}
