import SwiftUI

/// The sizes a row card reads (design refresh plan, section 3.1): radius 10, the content's
/// own density inside.
enum RowCardMetrics {
    static let radius = Tokens.Radius.row
    static let horizontalPadding = Tokens.Spacing.m
    static let verticalPadding = Tokens.Spacing.s
    static let minHeight = Tokens.RowHeight.tableRow
    static let slotSpacing = Tokens.Spacing.s

    /// The fill of a row: `selection` when chosen, `rowHover` under the pointer when the row
    /// takes a click, otherwise none.
    static func fillToken(selected: Bool, hovered: Bool, interactive: Bool) -> String? {
        if selected { return "selection" }
        if hovered && interactive { return "rowHover" }
        return nil
    }
}

/// The frame of a row inside a card or a list: radius 10, a quiet fill under the pointer and
/// a fill when it is selected. A row that takes no click (`interactive: false`) does not light
/// up, so the light never promises a click.
struct RowCardFrame: ViewModifier {
    let selected: Bool
    let interactive: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: RowCardMetrics.radius, style: .continuous)
        let token = RowCardMetrics.fillToken(
            selected: selected, hovered: hovered, interactive: interactive)
        content
            .padding(.horizontal, RowCardMetrics.horizontalPadding)
            .padding(.vertical, RowCardMetrics.verticalPadding)
            .frame(minHeight: RowCardMetrics.minHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(token.map { Color.av.named($0) } ?? Color.clear, in: shape)
            .contentShape(shape)
            .onHover { hovered = $0 }
            .animation(.av(Tokens.Motion.hover, reduceMotion: reduceMotion), value: hovered)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension View {
    /// Frames any row as a `RowCard`: radius 10, hover and an optional selected state.
    public func rowCardFrame(selected: Bool = false, interactive: Bool = true) -> some View {
        modifier(RowCardFrame(selected: selected, interactive: interactive))
    }
}

/// A row for use inside a card or a list (design refresh plan, section 3.1): a leading view
/// (a symbol or a square), the title with an optional line under it, and a trailing view.
public struct RowCard<Leading: View, Trailing: View>: View {
    let title: String
    let subtitle: String?
    let selected: Bool
    let interactive: Bool
    let leading: Leading
    let trailing: Trailing

    public init(
        _ title: String, subtitle: String? = nil, selected: Bool = false,
        interactive: Bool = true, @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.title = title
        self.subtitle = subtitle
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
                    .avTextStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
                if let subtitle {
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
    }
}

extension RowCard where Leading == EmptyView {
    public init(
        _ title: String, subtitle: String? = nil, selected: Bool = false,
        interactive: Bool = true, @ViewBuilder trailing: () -> Trailing
    ) {
        self.init(
            title, subtitle: subtitle, selected: selected, interactive: interactive,
            leading: { EmptyView() }, trailing: trailing)
    }
}

extension RowCard where Leading == EmptyView, Trailing == EmptyView {
    public init(
        _ title: String, subtitle: String? = nil, selected: Bool = false,
        interactive: Bool = true
    ) {
        self.init(
            title, subtitle: subtitle, selected: selected, interactive: interactive,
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
            RowCard("dutch-learning", subtitle: "Running · 12m 34s", selected: true) {
                StatusSquare(state: .running, agent: Color.av.agentClaudeCode)
            } trailing: {
                CardLink("Open") {}
            }
            RowCard("aviary", subtitle: "Completed · 38m ago")
            RowCard("A fact, no click", interactive: false)
        }
    }
}
