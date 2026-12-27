import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The next request takes the place of an answered one at once, with its buttons in the same spot.
/// The rest of the press that answered the first must not answer the second.
enum AccessAnswerGuard {
    /// The event of a press is this young. The app can still hold an older one when an answer comes
    /// another way, as from VoiceOver.
    static let freshFor: TimeInterval = 0.5

    /// True for a key that is held down and for the second click of a double click.
    static func isLeftOver(
        _ event: NSEvent?, now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        guard let event, now - event.timestamp <= freshFor else { return false }
        switch event.type {
        case .keyDown: return event.isARepeat
        case .leftMouseDown, .leftMouseUp: return event.clickCount > 1
        default: return false
        }
    }

    /// Whether a press counts for an answer. Refusing never waits and is never held back.
    static func counts(
        allows: Bool, event: NSEvent?, now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        !allows || !isLeftOver(event, now: now)
    }
}

/// Tells the gate of a question when its window can be read and when not. The time starts again
/// each time the window comes back: shown again, uncovered, or with the keyboard again.
private struct ReadingSight: NSViewRepresentable {
    let gate: ReadingGate
    let clock: ReadingGate.Clock
    let needsKey: Bool
    let isSeen: @MainActor (NSWindow, Bool) -> Bool

    func makeNSView(context: Context) -> Probe { Probe(sight: self) }
    func updateNSView(_ view: Probe, context: Context) {}

    final class Probe: NSView {
        private let sight: ReadingSight

        init(sight: ReadingSight) {
            self.sight = sight
            super.init(frame: .zero)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            if let window {
                for name in [
                    NSWindow.didChangeOcclusionStateNotification,
                    NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                    .aviaryWindowShownOrHidden,
                ] {
                    center.addObserver(self, selector: #selector(look), name: name, object: window)
                }
            }
            look()
        }

        @objc private func look() {
            let seen = window.map { sight.isSeen($0, sight.needsKey) } ?? false
            sight.gate.seen(seen, sight.clock)
        }
    }
}

extension Notification.Name {
    /// Sent by who orders a window in or out, so its gate knows at once. The notice of the system
    /// comes later.
    static let aviaryWindowShownOrHidden = Notification.Name("aviaryWindowShownOrHidden")
}

private struct ReadingSightModifier: ViewModifier {
    let gate: ReadingGate
    let needsKey: Bool
    @Environment(\.readingClock) private var clock
    @Environment(\.readingSeen) private var isSeen

    func body(content: Content) -> some View {
        content.background {
            ReadingSight(gate: gate, clock: clock, needsKey: needsKey, isSeen: isSeen)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
    }
}

extension View {
    /// Runs the gate of a question by what can be seen of its window.
    func reads(_ gate: ReadingGate, needsKey: Bool) -> some View {
        modifier(ReadingSightModifier(gate: gate, needsKey: needsKey))
    }
}

/// A button of a question that widens what the agent may do, or refuses it. An answer that allows
/// waits for the gate of its question and looks disabled until then; its place and size stay the
/// same. The action asks the gate again, as a key can press what a click cannot.
struct GuardedAnswerButton: View {
    let title: String
    let allows: Bool
    var main = false
    let gate: ReadingGate
    let action: () -> Void
    @Environment(\.readingClock) private var clock

    var body: some View {
        Button(title) {
            guard gate.takes(allows: allows, clock),
                AccessAnswerGuard.counts(allows: allows, event: NSApp.currentEvent)
            else { return }
            action()
        }
        .buttonStyle(AviaryPillButtonStyle(kind: main ? .primary : .secondary))
        .disabled(allows && !gate.isOpen)
    }
}

/// The line of a request that gives more than it seems to.
struct AccessWarning: View {
    let text: String
    @Environment(\.dialogWords) private var words

    var body: some View {
        Label {
            Text(verbatim: words(text))
                .avStyle("bodyStrong")
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
        }
        .foregroundStyle(Color.av.errorWord)
        .accessibilityElement(children: .combine)
    }
}

/// Text that comes from outside (the target, the agent's reason) in the two request windows. It is
/// plain text, never Markdown or a link. A text higher than `most` scrolls in its own place. So it cannot push the question or the answers away, and marks
/// that stack above a letter cannot paint over them.
struct AccessOutsideText: View {
    let text: String
    var style = "mono"
    /// The most lines, for the one value that may be cut at its end: the comment of a key.
    var lines: Int? = nil
    /// The most height it takes.
    let most: Double
    @Environment(\.dialogWords) private var words

    static let scrollHint = "Scroll to read all of it."

    var body: some View {
        CappedHeight(most: most) {
            ViewThatFits(in: .vertical) {
                whole
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    ScrollView { whole }
                        .scrollIndicators(.visible)
                    Text(verbatim: words(Self.scrollHint))
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                        .fixedSize()
                }
            }
        }
        .clipped()
    }

    private var whole: some View {
        Text(verbatim: text)
            .avStyle(style)
            .foregroundStyle(Color.av.textPrimary)
            .lineLimit(lines)
            .truncationMode(.tail)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// What the agent says, behind a line as a quote has, under words that say whose it is.
struct AccessReason: View {
    let request: AccessRequest
    let most: Double
    @Environment(\.dialogWords) private var words

    var body: some View {
        if let text = AccessRequestPanelText.reason(request) {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                Text(verbatim: words(AccessRequestPanelText.reasonLabel))
                    .avStyle("body")
                    .foregroundStyle(Color.av.textSecondary)
                AccessOutsideText(text: text, style: "body", most: most)
                    .padding(.leading, Tokens.Spacing.m)
                    .overlay(alignment: .leading) {
                        Rectangle().fill(Color.av.fieldBorder).frame(width: 1)
                    }
            }
            .accessibilityElement(children: .combine)
        } else {
            Text(verbatim: words(AccessRequestPanelText.noReason))
                .avStyle("body")
                .foregroundStyle(Color.av.textSecondary)
        }
    }
}

/// One fact of a request: its name and its value, in two columns of a `Grid`.
struct AccessFact: View {
    let label: String
    let value: String
    var style = "mono"
    var lines: Int? = nil
    let most: Double
    @Environment(\.dialogWords) private var words

    var body: some View {
        // The label stands at the first line, also of a value that scrolls.
        GridRow(alignment: .top) {
            Text(verbatim: words(label) + ":")
                .avStyle("body")
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize()
            AccessOutsideText(text: value, style: style, lines: lines, most: most)
                .help(lines == nil ? "" : value)
        }
    }
}

/// The answers side by side, or one under the other where they do not fit. The first is always
/// first: at the left, or on top.
struct AccessAnswers<Buttons: View>: View {
    @ViewBuilder let buttons: Buttons

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Tokens.Spacing.s) { buttons }
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) { buttons }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Gives its one view the height it asks for, and never more than `most`.
struct CappedHeight: Layout {
    let most: Double

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let view = subviews.first else { return .zero }
        let ideal = view.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: ideal.width, height: min(ideal.height, most))
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

extension EnvironmentValues {
    /// Aviary's own words in the request windows and in New Run, as they are in the app. A picture puts longer ones
    /// in, to show that nothing is cut.
    @Entry var dialogWords: @Sendable (String) -> String = { $0 }

    /// The clock of a question's `ReadingGate`; a test gives its own.
    @Entry var readingClock = ReadingGate.Clock.real

    /// Whether the question in a window can be read; the second value says that it needs the
    /// keyboard. A test gives its own, as its windows are never on the screen.
    @Entry var readingSeen: @MainActor (NSWindow, Bool) -> Bool = { window, needsKey in
        ReadingGate.counts(
            visible: window.isVisible && window.occlusionState.contains(.visible),
            key: window.isKeyWindow, needsKey: needsKey)
    }
}
