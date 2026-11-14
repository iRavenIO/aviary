import AviaryDesignSystem
import SwiftUI

/// The pages of the first version (ruling Q12: History, Agents and Virtual Machines are
/// hidden, not disabled).
enum SidebarPage: String, CaseIterable, Hashable, Identifiable {
    case runs = "Runs"
    case projects = "Projects"
    case settings = "Settings"

    var id: String { rawValue }
    var title: String { rawValue }

    /// Symbol from the table of spec 4.7.
    var symbol: String {
        Tokens.Icons.sidebar.first { $0.item == rawValue }?.symbol ?? "questionmark"
    }
}

/// Spec 5.1, top to bottom: the app icon (32 pt) and "Aviary" in brand style, the items, the
/// ACTIVE (n) section and the RECENT section. Both sections are empty in M0.
struct SidebarView: View {
    @Binding var selection: SidebarPage

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            HStack(spacing: Tokens.Spacing.s) {
                AviaryMark()
                    .frame(width: 32, height: 32)
                Text("Aviary")
                    .avStyle("brand")
                    .foregroundStyle(Color.av.textPrimary)
            }
            .padding(.horizontal, Tokens.Spacing.s)

            VStack(alignment: .leading, spacing: 0) {
                ForEach(SidebarPage.allCases) { page in
                    PrivateSidebarRow(
                        page: page, isSelected: selection == page
                    ) {
                        selection = page
                    }
                }
            }

            SidebarSectionHeader(title: "ACTIVE (0)")
            SidebarSectionHeader(title: "RECENT")

            Spacer(minLength: 0)
        }
        .padding(Tokens.Spacing.m)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.av.bgSidebar)
    }
}

private struct SidebarSectionHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .avStyle("section")
            .foregroundStyle(Color.av.textTertiary)
            .padding(.horizontal, Tokens.Spacing.s)
            .accessibilityAddTraits(.isHeader)
    }
}

// Replace with the SidebarItem component of task 21
private struct PrivateSidebarRow: View {
    let page: SidebarPage
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Tokens.Spacing.s) {
                Image(systemName: page.symbol)
                    .frame(width: 18)
                    .foregroundStyle(
                        isSelected ? Color.av.textPrimary : Color.av.textSecondary)
                Text(page.title)
                    .avStyle(isSelected ? "bodyStrong" : "body")
                    .foregroundStyle(
                        isSelected ? Color.av.textPrimary : Color.av.textSecondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Tokens.Spacing.s)
            .frame(height: Tokens.RowHeight.sidebarItem)
            .background(
                isSelected ? Color.av.accentMuted : Color.clear,
                in: RoundedRectangle(cornerRadius: Tokens.Radius.pill)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(page.title)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

/// The app icon of spec 4.7 drawn in SwiftUI: a white rounded square holding a 2 x 2 grid of
/// rounded tiles in red, blue, yellow and green. The square is the light `bgWindow` value
/// (white) in both appearances, as the icon is the same in both.
struct AviaryMark: View {
    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            let pad = side * 0.17
            let gap = side * 0.07
            let tile = (side - 2 * pad - gap) / 2
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: side * 0.225)
                    .fill(Color.av.bgWindow)
                    .environment(\.colorScheme, .light)
                ForEach(0..<4, id: \.self) { index in
                    RoundedRectangle(cornerRadius: tile * 0.28)
                        .fill(Self.tileColors[index])
                        .frame(width: tile, height: tile)
                        .offset(
                            x: pad + CGFloat(index % 2) * (tile + gap),
                            y: pad + CGFloat(index / 2) * (tile + gap))
                }
            }
            .frame(width: side, height: side)
        }
        .accessibilityHidden(true)
    }

    // Red, blue, yellow, green in the order top left, top right, bottom left, bottom right.
    // Spec is silent: the four hues are not named tokens; the closest tokens are used
    // (degraded, agentCodex, relaxed, agentClaudeCode).
    private static let tileColors: [Color] = [
        Color.av.degraded, Color.av.agentCodex, Color.av.relaxed, Color.av.agentClaudeCode,
    ]
}
