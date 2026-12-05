import AviaryDesignSystem
import SwiftUI

/// The output of a base image build: the last lines, in mono, scrolled to the newest line.
/// The view has a fixed height and scrolls inside it, so a long log never makes the page
/// longer (owner's test of 5 December 2026).
struct BuildLogView: View {
    let lines: [String]
    var height: CGFloat = 320

    var body: some View {
        ScrollViewReader { proxy in
            // No scroll view while the lines fit: the render tests cannot draw one.
            ViewThatFits(in: .vertical) {
                text.frame(maxHeight: .infinity, alignment: .top)
                ScrollView { text }
            }
            .onAppear {
                if !lines.isEmpty { proxy.scrollTo(lines.count - 1, anchor: .bottom) }
            }
            .onChange(of: lines.count) { _, count in
                if count > 0 { proxy.scrollTo(count - 1, anchor: .bottom) }
            }
        }
        .frame(height: height)
        .clipShape(RoundedRectangle(cornerRadius: Tokens.Radius.card))
        .background(
            Color.av.bgCard, in: RoundedRectangle(cornerRadius: Tokens.Radius.card)
        )
        .accessibilityLabel("Build log")
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: 2) {
            if lines.isEmpty {
                Text("Waiting for output...")
                    .foregroundStyle(Color.av.textTertiary)
            }
            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                Text(line)
                    .foregroundStyle(Color.av.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .id(index)
            }
        }
        .avStyle("mono")
        .textSelection(.enabled)
        .padding(Tokens.Spacing.m)
    }
}
