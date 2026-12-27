import SwiftUI

/// The sizes a toast reads.
enum ToastMetrics {
    static let radius = Tokens.Radius.card
    static let borderWidth = 1.0
    // Wide enough for a sentence of two lines.
    static let maxWidth = 420.0
}

/// A short message that rises from the bottom of a page in a small box and goes away by itself. A page's failures and warnings no longer stand as red
/// lines at its top.
public struct ToastView: View {
    let text: String
    let tone: ResultLine.Tone

    private var reading = ControlReading()

    public init(text: String, tone: ResultLine.Tone = .failure) {
        self.text = text
        self.tone = tone
    }

    public var body: some View {
        // A short message is as wide as its words; a long one breaks at the greatest width.
        ViewThatFits(in: .horizontal) {
            box.fixedSize(horizontal: true, vertical: false)
            box
        }
        .frame(maxWidth: ToastMetrics.maxWidth)
        .accessibilityElement(children: .combine)
    }

    private var box: some View {
        let shape = RoundedRectangle(cornerRadius: ToastMetrics.radius, style: .continuous)
        return HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
            Image(systemName: ResultLine.symbol(tone))
                .foregroundStyle(Color.av.named(ResultLine.colourToken(tone)))
                .accessibilityHidden(true)
            Text(text)
                .foregroundStyle(Color.av.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .avTextStyle("body")
        .padding(.horizontal, Tokens.Spacing.l)
        .padding(.vertical, Tokens.Spacing.m)
        // The shadow comes from the ground alone, not from the words on it.
        .background { shape.fill(Color.av.bgPopover).floatingShadow() }
        .overlay(
            shape.strokeBorder(
                Color.av.named(reading.lineToken), lineWidth: ToastMetrics.borderWidth)
        )
    }
}

/// How long a toast stays on screen.
public enum ToastTiming {
    public static let seconds: Double = 4
}

extension View {
    /// Shows `text` as a toast at the bottom of this view each time it becomes a new message.
    public func toast(_ text: String?, tone: ResultLine.Tone = .failure) -> some View {
        modifier(ToastHost(text: text, tone: tone, token: 0))
    }

    /// As `toast(_:tone:)`, and shows the text again each time `token` changes, so the same
    /// failure twice in a row is not silent.
    public func toast(_ text: String?, tone: ResultLine.Tone = .failure, token: Int)
        -> some View
    {
        modifier(ToastHost(text: text, tone: tone, token: token))
    }
}

private struct ToastHost: ViewModifier {
    let text: String?
    let tone: ResultLine.Tone
    let token: Int
    @State private var shown: String?
    @State private var hide: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if let shown {
                    ToastView(text: shown, tone: tone)
                        .padding(Tokens.Spacing.l)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .onTapGesture { dismiss() }
                }
            }
            .animation(Animation.av(Tokens.Motion.open, reduceMotion: reduceMotion), value: shown)
            .onChange(of: text, initial: true) { _, new in show(new) }
            .onChange(of: token) { _, _ in show(text) }
            .onDisappear { hide?.cancel() }
    }

    private func show(_ new: String?) {
        guard let new, !new.isEmpty else { return }
        hide?.cancel()
        shown = new
        AccessibilityNotification.Announcement(new).post()
        hide = Task { @MainActor in
            try? await Task.sleep(for: .seconds(ToastTiming.seconds))
            if !Task.isCancelled { shown = nil }
        }
    }

    private func dismiss() {
        hide?.cancel()
        shown = nil
    }
}
