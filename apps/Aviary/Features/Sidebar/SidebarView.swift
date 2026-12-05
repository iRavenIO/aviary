import AviaryDesignSystem
import SwiftUI

/// The pages of the sidebar, top to bottom (premium plan G2): Dashboard, Runs, Review, Images,
/// Settings. All are real pages.
enum SidebarPage: String, CaseIterable, Hashable, Identifiable {
    case dashboard = "Dashboard"
    case runs = "Runs"
    case review = "Review"
    case images = "Images"
    case settings = "Settings"

    var id: String { rawValue }
    var title: String { rawValue }

    /// Symbol from the table of spec 4.7 where it has the item. Spec is silent for the others.
    var symbol: String {
        switch self {
        case .runs, .settings:
            return Tokens.Icons.sidebar.first { $0.item == rawValue }?.symbol ?? "questionmark"
        case .dashboard: return "square.grid.2x2"
        case .images: return "shippingbox"
        case .review: return "checkmark.circle"
        }
    }
}

/// Spec 5.1, top to bottom: the app icon (32 pt) and "Aviary" in brand style, then the pages. The Runs item shows the count of active runs
/// and hides it at zero. ACTIVE and RECENT lists of spec 5.1 are not in the preview.
struct SidebarView: View {
    @Binding var selection: SidebarPage
    var activeRunCount: Int = 0

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            HStack(spacing: Tokens.Spacing.s) {
                RavenMark()
                    .frame(width: 32, height: 32)
                Text("Aviary")
                    .avStyle("brand")
                    .foregroundStyle(Color.av.textPrimary)
            }
            .padding(.horizontal, Tokens.Spacing.s)

            VStack(alignment: .leading, spacing: 0) {
                ForEach(SidebarPage.allCases) { page in
                    PrivateSidebarRow(
                        page: page, isSelected: selection == page,
                        badge: page == .runs ? activeRunCount : 0
                    ) {
                        selection = page
                    }
                }
            }

            Spacer(minLength: 0)
        }
        .padding(Tokens.Spacing.m)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.av.bgSidebar)
    }
}

// Replace with the SidebarItem component of task 21
private struct PrivateSidebarRow: View {
    let page: SidebarPage
    let isSelected: Bool
    let badge: Int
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
                if badge > 0 {
                    Text("\(badge)")
                        .font(Font.av(Tokens.textStyle("caption")))
                        .foregroundStyle(Color.av.textSecondary)
                }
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
        .accessibilityLabel(badge > 0 ? "\(page.title), \(badge) active" : page.title)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}
