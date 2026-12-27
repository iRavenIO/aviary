import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The two tabs of the Images page.
enum ImagesTab: String, CaseIterable, Hashable, Sendable {
    case vm, container

    var title: String {
        switch self {
        case .vm: return "VM images"
        case .container: return "Container images"
        }
    }

    var symbol: String {
        switch self {
        case .vm: return "shippingbox"
        case .container: return "shippingbox.circle"
        }
    }
}

/// The Images page: the title, then two
/// tabs. VM images holds the base, project and golden images (`VMImagesTab`); Container images
/// holds the Mac's container image cache (`ContainerImagesTab`). The golden image sheet and its
/// delete confirm belong to the page, so they work from either tab.
struct ImagesPage: View {
    let model: AppModel
    @State private var tab: ImagesTab
    @State private var containers: ContainerImagesModel

    init(model: AppModel, tab: ImagesTab = .vm, containers: ContainerImagesModel? = nil) {
        self.model = model
        _tab = State(initialValue: tab)
        _containers = State(
            initialValue: containers
                ?? ContainerImagesModel(client: model.changesClient as? any ContainerImagesClient))
    }

    var body: some View {
        // No scroll view while the page fits: the render tests cannot draw one.
        ViewThatFits(in: .vertical) {
            content.frame(maxHeight: .infinity, alignment: .top)
            ScrollView { content }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .toast(model.actionError)
        .task { await model.golden.load() }
        .task(id: tab) { if tab == .container { await containers.load() } }
        .sheet(item: sessionBinding) { session in
            ImageSessionSheet(golden: model.golden, session: session)
                .interactiveDismissDisabled()
        }
        .alert(
            deleteTitle, isPresented: deleteBinding, presenting: model.golden.pendingDelete
        ) { image in
            Button("Delete image", role: .destructive) {
                Task { await model.golden.delete(image) }
            }
            Button("Cancel", role: .cancel) { model.golden.cancelDelete() }
                .keyboardShortcut(.defaultAction)
        } message: { image in
            Text(verbatim: Self.deleteMessage(image))
        }
        .alert("Clear the container image cache?", isPresented: clearBinding) {
            Button("Remove all images", role: .destructive) { Task { await containers.clearAll() } }
            Button("Cancel", role: .cancel) { containers.cancelClear() }
                .keyboardShortcut(.defaultAction)
        } message: {
            Text(verbatim: containers.clearMessage)
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.cardGap) {
            PageTitleRow("Images", subtitle: subtitle) {
                if tab == .vm, !VMImagesTab.showsEmptyState(model) { BaseBuildButton(model: model) }
            }
            PillTabBar(
                tabs: ImagesTab.allCases.map {
                    PillTab(id: $0, title: $0.title, symbol: $0.symbol)
                },
                selection: $tab)
            switch tab {
            case .vm: VMImagesTab(model: model)
            case .container: ContainerImagesTab(model: model, images: containers)
            }
        }
        .pageColumn()
    }

    private var subtitle: String {
        switch tab {
        case .vm:
            return
                "The machines that runs start from. Aviary builds a project image when a run needs "
                + "one."
        case .container:
            return "The container images that runs pulled, kept on this Mac."
        }
    }

    // MARK: Golden image sheet and confirms

    private var sessionBinding: Binding<ImageSessionModel?> {
        Binding(
            get: { model.golden.session },
            set: { value in
                if value == nil { Task { await model.golden.closeSession() } }
            })
    }

    private var deleteBinding: Binding<Bool> {
        Binding(
            get: { model.golden.pendingDelete != nil },
            set: { if !$0 { model.golden.cancelDelete() } })
    }

    private var clearBinding: Binding<Bool> {
        Binding(
            get: { containers.confirmingClear },
            set: { if !$0 { containers.cancelClear() } })
    }

    private var deleteTitle: String {
        let version = model.golden.pendingDelete.map { GoldenImagesModel.plain($0.version) } ?? ""
        return "Delete golden image \(version)?"
    }

    static func deleteMessage(_ image: CustomImageSummary) -> String {
        let tag = image.tag.map { " (\($0.rawValue))" } ?? ""
        return "\(RunsRowMapper.agentName(image.agentId))\(tag), \(image.projectPath). "
            + "It frees \(Formatting.byteSize(image.sizeBytes)) and cannot be undone."
    }
}

/// The base image's state in the words ("Not built", "Up to date", "Out of date",
/// "Building"), with its version. The Images page and the Dashboard both show it.
struct BaseStateLabel: View {
    let state: BaseImageState
    var version: String?

    var body: some View {
        HStack(spacing: Tokens.Spacing.s) {
            if state == .building {
                // A symbol, not a ProgressView: the render tests cannot draw an AppKit control.
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.av(symbol: Tokens.SymbolSize.regular))
                    .foregroundStyle(Color.av.textSecondary)
            } else {
                LineIcon(Self.symbol(state)).foregroundStyle(Self.colour(state))
                    .accessibilityHidden(true)
            }
            Text(BaseBuildText.words(state))
                .avStyle("bodyStrong")
                .foregroundStyle(Color.av.textPrimary)
            if let version {
                Text(version).avStyle("caption").foregroundStyle(Color.av.textSecondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    static func symbol(_ state: BaseImageState) -> String {
        switch state {
        case .missing: Tokens.Icons.State.failed.symbol
        case .outOfDate: "exclamationmark.triangle"
        case .current: "checkmark.circle"
        case .building: "arrow.triangle.2.circlepath"
        }
    }

    static func colour(_ state: BaseImageState) -> Color {
        state == .current ? Color.av.stateRunning : Color.av.tone(tone(state))
    }

    /// Missing is bad, out of date a warning, the rest neutral.
    static func tone(_ state: BaseImageState) -> PostureTone {
        switch state {
        case .missing: return .degraded
        case .outOfDate: return .relaxed
        case .current, .building: return .neutral
        }
    }
}
