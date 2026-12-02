import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The first screen of the preview (ruling S2), top to bottom: the preview notice, the state of
/// the background service, the base image, the active runs, and how to start a run. This is
/// not the per-run Dashboard tab of spec 5.6.
struct DashboardPage: View {
    let model: AppModel
    /// Opens another page of the window (the base image action lives on Images).
    var open: (SidebarPage) -> Void = { _ in }

    /// Exact words of ruling S3.
    static let noticeTitle = "Preview build"
    static let noticeBody =
        "This build does not keep Aviary's main security promise. The network of a run is not controlled, and your keys are not kept out of the VM. Use it only with projects and keys you would give the agent directly."

    var body: some View {
        // No scroll view while the page fits: the render tests cannot draw one.
        ViewThatFits(in: .vertical) {
            content.frame(maxHeight: .infinity, alignment: .top)
            ScrollView { content }
        }
        .background(Color.av.bgWindow)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.cardGap) {
            PageHeader(title: "Dashboard")
                .padding(.bottom, Tokens.Spacing.s)
            notice
            serviceCard
            baseImageCard
            runsCard
            startCard
        }
        .padding(Tokens.Spacing.contentPadding)
        .frame(maxWidth: 760, alignment: .topLeading)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    // MARK: Notice

    // Always visible and has no close control (ruling S3).
    private var notice: some View {
        HStack(alignment: .top, spacing: Tokens.Spacing.m) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(Color.av.relaxed)
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                Text(Self.noticeTitle)
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                Text(Self.noticeBody)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .cardStyle(border: Color.av.relaxed)
        .accessibilityElement(children: .combine)
    }

    // MARK: Service

    private var serviceCard: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            CardTitle("Background service")
            HStack(spacing: Tokens.Spacing.s) {
                Circle().fill(serviceTone).frame(width: 8, height: 8)
                Text(serviceHeadline)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
            }
            if let detail = serviceDetail {
                Text(detail)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
            }
        }
        .cardStyle()
        .accessibilityElement(children: .combine)
    }

    private var serviceHeadline: String {
        switch model.service {
        case .starting: return "Starting"
        case .running: return "Running"
        case .unreachable: return "Not reachable"
        case .building: return "Building the base image"
        }
    }

    private var serviceDetail: String? {
        switch model.service {
        case .running(let daemonVersion, let protocolVersion):
            return "Version \(daemonVersion), protocol \(protocolVersion)"
        case .unreachable(let message): return message
        case .building: return "The service is stopped while the image builds."
        case .starting: return nil
        }
    }

    private var serviceTone: Color {
        switch model.service {
        case .running: return Color.av.stateRunning
        case .unreachable: return Color.av.degraded
        case .starting, .building: return Color.av.relaxed
        }
    }

    // MARK: Base image

    private var baseImageCard: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            CardTitle("Base image")
            Text(baseImageSentence)
                .avStyle("body")
                .foregroundStyle(Color.av.textPrimary)
            if let action = baseImageAction {
                Button {
                    open(.images)
                } label: {
                    Text(action)
                        .avStyle("bodyStrong")
                        .foregroundStyle(Color.av.accentChart)
                }
                .buttonStyle(.plain)
            }
        }
        .cardStyle()
    }

    private var baseImageSentence: String {
        if case .unreachable = model.service {
            return "The state of the base image is not known while the service is unreachable."
        }
        guard let base = model.baseImage else {
            return "The base image state has not arrived yet."
        }
        switch base.status {
        case .ready, .inUse:
            var parts = ["Ready, version \(base.version)"]
            if let size = base.sizeBytes { parts.append(Formatting.byteSize(size)) }
            return parts.joined(separator: ", ")
        case .building: return "Building."
        case .outdated: return "Outdated, version \(base.version). A rebuild is advised."
        case .buildFailed: return "The last build failed."
        case .missing: return "Not built yet. A run needs the base image."
        }
    }

    private var baseImageAction: String? {
        if case .unreachable = model.service { return nil }
        guard let base = model.baseImage else { return nil }
        switch base.status {
        case .missing, .buildFailed: return "Build the base image on the Images page"
        case .outdated: return "Rebuild the base image on the Images page"
        case .ready, .inUse, .building: return nil
        }
    }

    // MARK: Runs

    private var runsCard: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            CardTitle("Active runs")
            Text(runCountSentence)
                .avStyle("body")
                .foregroundStyle(Color.av.textPrimary)
            ForEach(Array(model.activeRuns.prefix(3)), id: \.id) { run in
                HStack(spacing: Tokens.Spacing.s) {
                    Text(
                        RunTitle.title(
                            agent: Self.agentName(run.agentId), project: run.projectId)
                    )
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                    Spacer(minLength: 0)
                    Text(
                        [Self.stateWord(run.state), model.duration(of: run)]
                            .compactMap { $0 }.joined(separator: ", ")
                    )
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .cardStyle()
    }

    private var runCountSentence: String {
        switch model.activeRunCount {
        case 0: return "No run is active."
        case 1: return "1 run is active."
        case let n: return "\(n) runs are active."
        }
    }

    static func agentName(_ id: String) -> String {
        id == "claude-code" ? "Claude Code" : id
    }

    static func stateWord(_ state: AviaryKit.RunState) -> String {
        switch state {
        case .queued: return "Queued"
        case .starting: return "Starting"
        case .running: return "Running"
        case .paused: return "Paused"
        case .completed: return "Completed"
        case .failed: return "Failed"
        case .interrupted: return "Interrupted"
        }
    }

    // MARK: Start a run

    private var startCard: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            CardTitle("Start a run")
            Text("Open a terminal in a project folder and type:")
                .avStyle("body")
                .foregroundStyle(Color.av.textPrimary)
            HStack(spacing: Tokens.Spacing.m) {
                Text(model.displayCommand)
                    .avStyle("mono")
                    .foregroundStyle(Color.av.textPrimary)
                    .textSelection(.enabled)
                Spacer(minLength: 0)
                Button {
                    let board = NSPasteboard.general
                    board.clearContents()
                    board.setString(model.displayCommand, forType: .string)
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                        .avStyle("bodyStrong")
                        .foregroundStyle(Color.av.accentChart)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Copy the command")
            }
            .padding(Tokens.Spacing.s)
            .background(
                Color.av.bgRaised, in: RoundedRectangle(cornerRadius: Tokens.Radius.pill))
        }
        .cardStyle()
    }
}

private struct CardTitle: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .avStyle("section")
            .foregroundStyle(Color.av.textTertiary)
            .accessibilityAddTraits(.isHeader)
    }
}

extension View {
    /// A card of the Dashboard: padded, on `bgCard`, with an optional coloured edge.
    fileprivate func cardStyle(border: Color? = nil) -> some View {
        self
            .padding(Tokens.Spacing.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color.av.bgCard, in: RoundedRectangle(cornerRadius: Tokens.Radius.card)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Tokens.Radius.card)
                    .strokeBorder(border ?? Color.av.separator, lineWidth: border == nil ? 1 : 1.5)
            )
    }
}
