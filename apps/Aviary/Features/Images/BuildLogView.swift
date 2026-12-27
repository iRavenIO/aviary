import AviaryDesignSystem
import SwiftUI

/// The output of a base image build: the last lines, in mono, scrolled to the newest line.
/// The view has a fixed height and scrolls inside it, so a long log never makes the page
/// longer.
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
        .background(Color.av.well)
        .clipShape(RoundedRectangle(cornerRadius: Tokens.Radius.row, style: .continuous))
        // A label that reaches a selectable text without an element between them ends the app when a
        // reader looks at it: SwiftUI asks the text for its label without end.
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Build log")
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: 2) {
            if lines.isEmpty {
                Text("Waiting for output...")
                    .foregroundStyle(Color.av.textSecondary)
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
