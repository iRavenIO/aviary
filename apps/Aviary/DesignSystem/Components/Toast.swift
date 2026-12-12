import SwiftUI

/// A short message that rises from the bottom of a page in a small box and goes away by itself
/// (owner's request, 6 December 2026). A page's failures and warnings no longer stand as red
/// lines at its top.
public struct ToastView: View {
    let text: String
    let tone: ResultLine.Tone

    public init(text: String, tone: ResultLine.Tone = .failure) {
        self.text = text
        self.tone = tone
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
            Image(systemName: ResultLine.symbol(tone))
                .foregroundStyle(Color.av.named(ResultLine.colourToken(tone)))
                .accessibilityHidden(true)
            Text(text)
                .font(Font.av(Tokens.textStyle("caption")))
                .foregroundStyle(Color.av.textPrimary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, Tokens.Spacing.m)
        .padding(.vertical, Tokens.Spacing.s)
        .frame(maxWidth: 420)
        .background(
            RoundedRectangle(cornerRadius: Tokens.Radius.row, style: .continuous)
                .fill(Color.av.bgPopover)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Tokens.Radius.row, style: .continuous)
                .strokeBorder(Color.av.edge, lineWidth: 1)
        )
        .shadow(
            color: Color.av.cardShadow, radius: Tokens.Elevation.card.radius,
            y: Tokens.Elevation.card.y
        )
        .accessibilityElement(children: .combine)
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
                        .padding(.bottom, Tokens.Spacing.l)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .onTapGesture { dismiss() }
                }
            }
            .animation(Animation.av(0.25, reduceMotion: reduceMotion), value: shown)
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
