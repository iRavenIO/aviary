import AviaryDesignSystem
import SwiftUI

/// The output of a base image build: the last lines, in mono, scrolled to the newest line.
struct BuildLogView: View {
    let lines: [String]

    var body: some View {
        ScrollViewReader { proxy in
            // No scroll view while the lines fit: the render tests cannot draw one.
            ViewThatFits(in: .vertical) {
                text.frame(maxHeight: .infinity, alignment: .top)
                ScrollView { text }
            }
            .onChange(of: lines.count) { _, count in
                if count > 0 { proxy.scrollTo(count - 1, anchor: .bottom) }
            }
        }
        .frame(minHeight: 120, maxHeight: .infinity)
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
