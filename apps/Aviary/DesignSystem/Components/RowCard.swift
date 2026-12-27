import SwiftUI

/// The sizes a row reads: radius 10, 40 pt high with one line and 52 pt with two.
enum RowCardMetrics {
    static let radius = Tokens.Radius.row
    static let horizontalPadding = Tokens.Spacing.m
    static let verticalPadding = Tokens.Spacing.s
    static let minHeight = CardPartMetrics.rowHeight
    static let slotSpacing = Tokens.Spacing.s

    /// The fill of a row: `chosen` when chosen, `quietHover` under the pointer when the row takes a
    /// click, otherwise none.
    static func fillToken(selected: Bool, hovered: Bool, interactive: Bool) -> String? {
        if selected { return "chosen" }
        if hovered && interactive { return "quietHover" }
        return nil
    }
}

/// The frame of a row inside a card or a list: radius 10, a quiet fill under the pointer, and
/// the ground `chosen` when it is chosen. A row that takes no click
/// (`interactive: false`) does not light up, so the light never promises a click.
struct RowCardFrame: ViewModifier {
    let selected: Bool
    let interactive: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func body(content: Content) -> some View {
        RowHeightLayout {
            content
                .padding(.horizontal, RowCardMetrics.horizontalPadding)
                .padding(.vertical, RowCardMetrics.verticalPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(RowGround(selected: selected, hovered: hovered, interactive: interactive))
        .contentShape(RoundedRectangle(cornerRadius: RowCardMetrics.radius, style: .continuous))
        .onHover { hovered = $0 }
        .animation(.av(Tokens.Motion.hover, reduceMotion: reduceMotion), value: hovered)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension View {
    /// Frames any row as a `RowCard`: radius 10, its height, hover and an optional chosen state.
    public func rowCardFrame(selected: Bool = false, interactive: Bool = true) -> some View {
        modifier(RowCardFrame(selected: selected, interactive: interactive))
    }
}

/// A row for use inside a card or a list: a leading view such as a symbol, the title with
/// an optional line under it, and a trailing view. With `state` that line begins with the icon
/// of the run's state. VoiceOver reads it as one sentence.
public struct RowCard<Leading: View, Trailing: View>: View {
    let title: String
    let subtitle: String?
    let state: RunState?
    let selected: Bool
    let interactive: Bool
    let leading: Leading
    let trailing: Trailing

    public init(
        _ title: String, subtitle: String? = nil, state: RunState? = nil, selected: Bool = false,
        interactive: Bool = true, @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.title = title
        self.subtitle = subtitle
        self.state = state
        self.selected = selected
        self.interactive = interactive
        self.leading = leading()
        self.trailing = trailing()
    }

    public var body: some View {
        HStack(spacing: RowCardMetrics.slotSpacing) {
            leading
            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .avTextStyle(selected ? "bodyStrong" : "body")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
                if let subtitle, let state {
                    RunStateLine(state, subtitle)
                } else if let subtitle {
                    Text(subtitle)
                        .avTextStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: RowCardMetrics.slotSpacing)
            trailing
        }
        .rowCardFrame(selected: selected, interactive: interactive)
        .accessibilityElement(children: .combine)
    }
}

extension RowCard where Leading == EmptyView {
    public init(
        _ title: String, subtitle: String? = nil, state: RunState? = nil, selected: Bool = false,
        interactive: Bool = true, @ViewBuilder trailing: () -> Trailing
    ) {
        self.init(
            title, subtitle: subtitle, state: state, selected: selected, interactive: interactive,
            leading: { EmptyView() }, trailing: trailing)
    }
}

extension RowCard where Leading == EmptyView, Trailing == EmptyView {
    public init(
        _ title: String, subtitle: String? = nil, state: RunState? = nil, selected: Bool = false,
        interactive: Bool = true
    ) {
        self.init(
            title, subtitle: subtitle, state: state, selected: selected, interactive: interactive,
            leading: { EmptyView() }, trailing: { EmptyView() })
    }
}

#Preview("RowCard · Dark") {
    PreviewPanel(scheme: .dark) { RowCardGallery().pageCard() }
}

#Preview("RowCard · Light") {
    PreviewPanel(scheme: .light) { RowCardGallery().pageCard() }
}

private struct RowCardGallery: View {
    var body: some View {
        VStack(spacing: Tokens.Spacing.xs) {
            RowCard(
                "dutch-learning", subtitle: "Running · 12m 34s", state: .running, selected: true
            ) {
                CardLink("Open") {}
            }
            RowCard("aviary", subtitle: "Completed · 38 min ago", state: .completed)
            RowCard("A fact, no click", interactive: false)
        }
    }
}
