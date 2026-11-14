import SwiftUI

/// A run in the sidebar (5.1). ACTIVE: dot in the agent colour, agent name, project below,
/// elapsed time at the right. RECENT: a state icon instead of the dot, and the age at the
/// right. The selected item has a bgRaised card behind it.
public struct SidebarRunItem: View {
    let model: RunRowModel
    let selected: Bool

    public init(_ model: RunRowModel, selected: Bool = false) {
        self.model = model
        self.selected = selected
    }

    private var trailing: String {
        RunRowText.sidebarTrailing(
            state: model.state, elapsed: model.elapsed, endedAgo: model.endedAgo)
    }

    public var body: some View {
        HStack(spacing: Tokens.Spacing.s) {
            leading
                .frame(width: ComponentMetrics.sidebarLeadingWidth)
            VStack(alignment: .leading, spacing: ComponentMetrics.tightPadding) {
                Text(model.agentName)
                    .avTextStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
                Text(model.projectName)
                    .avTextStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: Tokens.Spacing.xs)
            Text(trailing)
                .avTextStyle("caption")
                .foregroundStyle(Color.av.textTertiary)
                .lineLimit(1)
        }
        .padding(.horizontal, Tokens.Spacing.s)
        .frame(height: Tokens.RowHeight.sidebarActiveRun)
        .background(
            selected ? Color.av.bgRaised : Color.clear,
            in: RoundedRectangle(cornerRadius: Tokens.Radius.pill)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            RunRowText.sidebarSpoken(
                agent: model.agentName, project: model.projectName, state: model.state,
                trailing: trailing)
        )
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private var leading: some View {
        if RunRowText.isActive(model.state) {
            Circle().fill(model.agentColor)
                .frame(width: ComponentMetrics.pillDotSize, height: ComponentMetrics.pillDotSize)
        } else {
            Image(systemName: RunRowText.recentSymbol(model.state))
                .font(.system(size: ComponentMetrics.chipSymbolSize))
                .foregroundStyle(Color.av.square(for: model.state, agent: model.agentColor))
        }
    }
}

extension ComponentMetrics {
    // Spec is silent: width of the column that holds the dot or the state icon.
    fileprivate static let sidebarLeadingWidth = 12.0
}

#Preview("SidebarRunItem · Dark") {
    PreviewPanel(scheme: .dark) { SidebarRunItemGallery() }
}

#Preview("SidebarRunItem · Light") {
    PreviewPanel(scheme: .light) { SidebarRunItemGallery() }
}

private struct SidebarRunItemGallery: View {
    var body: some View {
        VStack(spacing: Tokens.Spacing.xs) {
            ForEach(RunRowModel.fixtures) { SidebarRunItem($0, selected: $0.id == "r1") }
        }
        .frame(width: Tokens.Sidebar.width)
    }
}
