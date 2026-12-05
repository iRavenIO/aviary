import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftTerm
import SwiftUI

/// The terminal of a sign-in setup command (ruling N9), with one line and one "Cancel" button
/// under it (premium plan A3: no other button while the command runs). The model reads the token
/// from the command's output and stores it at once; this view only draws that output. It never
/// shows the token anywhere but in the terminal's own drawing, never copies it to the pasteboard,
/// and ends the command when it goes away while the command still runs.
struct SignInTerminal: View {
    let model: SignInSetupModel
    let way: SignInWay
    /// Closes the terminal; called after "Cancel" ended the command.
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            // Spec is silent: the pseudo terminal never gets fewer than 200 columns, so a long
            // token does not wrap. The terminal is as wide as 200 columns and scrolls sideways.
            ScrollView(.horizontal) {
                SignInTerminalScreen(model: model, way: way)
                    .frame(width: SignInTerminalScreen.minimumWidth, height: 220)
            }
            .background(
                Color.av.bgRaised.opacity(TerminalLook.backgroundOpacity),
                in: RoundedRectangle(cornerRadius: Tokens.Radius.card)
            )
            .accessibilityLabel("Terminal of \(way.title)")
            HStack(spacing: Tokens.Spacing.s) {
                Text("Follow the steps in the terminal.").avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                Button("Cancel") {
                    model.cancel()
                    onCancel()
                }
                .buttonStyle(.secondaryPill)
                .accessibilityLabel("Cancel the sign-in")
            }
        }
        // A token found a moment before keeps its store call: only a running command is ended.
        .onDisappear { model.cancelIfRunning() }
    }
}

/// SwiftTerm's view bound to a `SignInSetupModel`: the model's output is fed to it, the keys go to
/// `send`, the size to `resize`. The command starts once the view has a size.
private struct SignInTerminalScreen: NSViewRepresentable {
    let model: SignInSetupModel
    let way: SignInWay

    /// The columns the pseudo terminal never goes under.
    static let minimumColumns = 200
    static let font = NSFont.monospacedSystemFont(ofSize: TerminalLook.fontSize, weight: .regular)

    /// The width of 200 columns plus the room of the view's scroller.
    static var minimumWidth: CGFloat {
        let cell = ("M" as NSString).size(withAttributes: [.font: font]).width
        return (cell * CGFloat(minimumColumns)).rounded(.up) + 24
    }

    func makeCoordinator() -> Coordinator { Coordinator(model: model, way: way) }

    func makeNSView(context: Context) -> TerminalView {
        let view = TerminalView(frame: .zero)
        view.terminalDelegate = context.coordinator
        view.font = Self.font
        TerminalLook.apply(to: view, scheme: context.environment.colorScheme)
        model.onOutput = { [weak view] data in
            view?.feed(byteArray: [UInt8](data)[...])
        }
        let coordinator = context.coordinator
        // The first size change starts the command; this covers a layout that never changes it.
        Task { @MainActor [weak view] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            if let view { coordinator.startIfNeeded(view) }
        }
        return view
    }

    func updateNSView(_ view: TerminalView, context: Context) {
        TerminalLook.apply(to: view, scheme: context.environment.colorScheme)
    }

    /// The terminal goes away after `stored`, `failed`, an end or a cancel. Its screen may hold
    /// the token, so the cells are overwritten and the buffers dropped before the view is freed:
    /// erase the screen and the scrollback, then reset the terminal to new, empty buffers.
    static func dismantleNSView(_ view: TerminalView, coordinator: Coordinator) {
        view.terminalDelegate = nil
        coordinator.model.onOutput = nil
        coordinator.model.cancelIfRunning()
        view.feed(text: "\u{1B}[2J\u{1B}[3J")
        view.getTerminal().resetToInitialState()
    }

    /// The view's delegate. Everything the command could ask of the Mac is refused here.
    @MainActor final class Coordinator: NSObject, @preconcurrency TerminalViewDelegate {
        let model: SignInSetupModel
        private let way: SignInWay
        private var started = false

        init(model: SignInSetupModel, way: SignInWay) {
            self.model = model
            self.way = way
        }

        func startIfNeeded(_ view: TerminalView) {
            guard !started else { return }
            started = true
            let size = view.getTerminal()
            model.start(
                way: way, columns: max(size.cols, SignInTerminalScreen.minimumColumns),
                rows: max(size.rows, 2))
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            if !started {
                startIfNeeded(source)
            } else {
                model.resize(
                    columns: max(newCols, SignInTerminalScreen.minimumColumns), rows: newRows)
            }
        }

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            model.send(Data(data))
        }

        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
        func bell(source: TerminalView) {}
        // The command may not set the Mac's clipboard: the token must stay out of it.
        func clipboardCopy(source: TerminalView, content: Data) {}
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}
