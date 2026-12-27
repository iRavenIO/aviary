import AviaryDesignSystem
import SwiftUI

/// Loading in the exact shape of what comes: the real view with made-up words, each word drawn as a
/// bar. It takes its place at once, so nothing jumps, and is seen after 400 ms. VoiceOver reads
/// the sentence only, and nothing in it takes a click or the keyboard.
struct ContentShape<Content: View>: View {
    let sentence: String
    @ViewBuilder let content: Content
    @Environment(\.avLoadingDelay) private var delay
    @State private var waited = false

    var body: some View {
        let visible = waited || delay <= 0
        content
            .redacted(reason: .placeholder)
            .allowsHitTesting(false)
            .disabled(true)
            .opacity(visible ? 1 : 0)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(sentence)
            .accessibilityHidden(!visible)
            .task {
                try? await Task.sleep(for: .seconds(max(delay, 0)))
                guard !Task.isCancelled else { return }
                waited = true
            }
    }
}
