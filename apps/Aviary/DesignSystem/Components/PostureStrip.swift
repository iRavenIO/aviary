import SwiftUI

/// The four facts of a run's posture (4.3, 4.6).
public enum PostureDimension: String, Sendable, CaseIterable, Identifiable {
    case files, network, guestUser, monitoring

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .files: "Files"
        case .network: "Network"
        case .guestUser: "Guest user"
        case .monitoring: "Monitoring"
        }
    }
}

/// What a segment's popover says: what the value allows, what Aviary still guarantees and
/// where the value came from (4.6). The caller supplies the sentences.
public struct PostureExplanation: Sendable, Hashable {
    public let allows: String
    public let guarantees: String
    public let origin: ConfigOrigin

    public init(allows: String, guarantees: String, origin: ConfigOrigin) {
        self.allows = allows
        self.guarantees = guarantees
        self.origin = origin
    }
}

enum PostureStripText {
    /// "Files: Copy of project". The word already says what the colour repeats.
    static func segmentSpoken(_ dimension: PostureDimension, _ choice: PostureChoice) -> String {
        "\(dimension.title): \(choice.word)"
    }

    static func segmentHint(hasExplanation: Bool) -> String {
        hasExplanation ? "Opens the explanation" : ""
    }
}

/// A bgCard row of four segments, Files, Network, Guest user, Monitoring, each icon plus
/// words, then one plain sentence. Clicking a segment opens its explanation popover (4.6).
public struct PostureStrip: View {
    let choices: [PostureDimension: PostureChoice]
    let sentence: String
    let explanations: [PostureDimension: PostureExplanation]

    @State private var open: PostureDimension?

    public init(
        files: PostureChoice, network: PostureChoice, guestUser: PostureChoice,
        monitoring: PostureChoice, sentence: String,
        explanations: [PostureDimension: PostureExplanation] = [:]
    ) {
        self.choices = [
            .files: files, .network: network, .guestUser: guestUser, .monitoring: monitoring,
        ]
        self.sentence = sentence
        self.explanations = explanations
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                ForEach(Array(PostureDimension.allCases.enumerated()), id: \.element) {
                    index, dimension in
                    if index > 0 {
                        Rectangle().fill(Color.av.separator).frame(width: 1)
                            .padding(.vertical, Tokens.Spacing.s)
                    }
                    if let choice = choices[dimension] {
                        segment(dimension, choice)
                    }
                }
            }
            .frame(height: Tokens.RowHeight.postureStrip)
            Text(sentence)
                .font(Font.av(Tokens.textStyle("body")))
                .foregroundStyle(Color.av.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, Tokens.Spacing.m)
                .padding(.bottom, Tokens.Spacing.m)
                .padding(.top, Tokens.Spacing.xs)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color.av.bgCard, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
        .accessibilityElement(children: .contain)
    }

    private func segment(_ dimension: PostureDimension, _ choice: PostureChoice) -> some View {
        let explanation = explanations[dimension]
        return Button {
            open = dimension
        } label: {
            HStack(spacing: Tokens.Spacing.s) {
                Image(systemName: choice.symbol)
                    .foregroundStyle(Color.av.tone(choice.tone))
                Text(choice.word)
                    .font(Font.av(Tokens.textStyle("body")))
                    .foregroundStyle(Color.av.tone(choice.tone))
                    .lineLimit(1)
            }
            .padding(.horizontal, Tokens.Spacing.m)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(explanation == nil)
        .accessibilityLabel(PostureStripText.segmentSpoken(dimension, choice))
        .accessibilityHint(PostureStripText.segmentHint(hasExplanation: explanation != nil))
        .popover(
            isPresented: Binding(
                get: { open == dimension },
                set: { if !$0, open == dimension { open = nil } })
        ) {
            if let explanation {
                PostureExplanationView(
                    title: dimension.title, choice: choice, explanation: explanation)
            }
        }
    }
}

private struct PostureExplanationView: View {
    let title: String
    let choice: PostureChoice
    let explanation: PostureExplanation

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Text(title).avTextStyle("section").foregroundStyle(Color.av.textTertiary)
            Text(choice.word).font(Font.av(Tokens.textStyle("bodyStrong")))
                .foregroundStyle(Color.av.textPrimary)
            Text(explanation.allows).foregroundStyle(Color.av.textPrimary)
            Text(explanation.guarantees).foregroundStyle(Color.av.textSecondary)
            OriginBadge(explanation.origin)
        }
        .font(Font.av(Tokens.textStyle("body")))
        .frame(width: 280, alignment: .leading)  // Spec is silent: popover width.
        .padding(Tokens.Spacing.l)
        .background(Color.av.bgPopover)
    }
}

#Preview("PostureStrip · Dark") {
    PreviewPanel(scheme: .dark) { PostureStripGallery() }
}

#Preview("PostureStrip · Light") {
    PreviewPanel(scheme: .light) { PostureStripGallery() }
}

private struct PostureStripGallery: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            let strict = ProfileDimensions(
                files: .isolated, network: .allowlist, guestUser: .agent, changes: .manual)
            ProfileLabel(dimensions: strict)
            PostureStrip(
                files: PostureChoices.filesCopy,
                network: PostureChoices.networkAllowlist(rules: 6),
                guestUser: PostureChoices.guestUserAgent,
                monitoring: PostureChoices.monitoringFull,
                sentence: PostureSentence.make(
                    strict, project: "my-project", allowedDestinations: 6))
            let full = ProfileDimensions(
                files: .direct, network: .open, guestUser: .root, changes: .notApplicable)
            ProfileLabel(dimensions: full)
            PostureStrip(
                files: PostureChoices.filesDirect,
                network: PostureChoices.networkOpen,
                guestUser: PostureChoices.guestRoot,
                monitoring: PostureChoices.monitoringGaps(2),
                sentence: PostureSentence.make(full, project: "my-project"))
        }
        .frame(maxWidth: 720)
    }
}
