import AviaryDesignSystem
import SwiftUI

/// The groups of the sidebar, top to bottom (premium plan G2). ALL AGENTS (phase C) sits between
/// WORK and ENVIRONMENT. The footer has no header and is pinned to the bottom.
enum SidebarGroup: CaseIterable, Hashable {
    case work
    case allAgents
    case environment
    case footer

    /// The small header, or nil for the footer.
    var title: String? {
        switch self {
        case .work: "Work"
        case .allAgents: "All agents"
        case .environment: "Environment"
        case .footer: nil
        }
    }

    /// The place of the group, top to bottom. Gaps leave room for more groups.
    var order: Int {
        switch self {
        case .work: 10
        case .allAgents: 20
        case .environment: 30
        case .footer: 100
        }
    }

    /// The footer sits at the bottom of the sidebar and of the rail.
    var isPinnedToBottom: Bool { self == .footer }

    /// The groups in their order.
    static var ordered: [SidebarGroup] { allCases.sorted { $0.order < $1.order } }

    /// The pages of the group, in the order of `SidebarPage`.
    var pages: [SidebarPage] { SidebarPage.allCases.filter { $0.group == self } }
}

/// The pages of the sidebar, top to bottom (premium plan G2, C2 and C3): Dashboard, Runs,
/// Review, Activity, Network, Context, Memory, Images, Settings. All are real pages. "Work"
/// holds Dashboard and Runs; Review heads "All agents", above Activity, Network (C64), Context
/// (C71, point 19) and Memory (C72, point 20).
enum SidebarPage: String, CaseIterable, Hashable, Identifiable {
    case dashboard = "Dashboard"
    case runs = "Runs"
    case review = "Review"
    case activity = "Activity"
    case network = "Network"
    case context = "Context"
    case memory = "Memory"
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
        case .activity: return "waveform.path.ecg"
        case .network: return "globe"
        case .context: return "puzzlepiece.extension"
        case .memory: return "brain"
        }
    }

    var group: SidebarGroup {
        switch self {
        case .dashboard, .runs: .work
        case .review, .activity, .network, .context, .memory: .allAgents
        case .images: .environment
        case .settings: .footer
        }
    }

    /// The tile's colour (design refresh plan 3.2). The plan's green for Runs is not a
    /// category tint; teal is the nearest one.
    var tint: CategoryTint {
        switch self {
        case .dashboard: .violet
        case .runs: .teal
        case .review: .orange
        case .activity: .pink
        case .network: .sky
        case .context: .indigo
        case .memory: .amber
        case .images: .blue
        case .settings: .slate
        }
    }
}

/// The sidebar's ground (owner's test, 6 December 2026): a sheet of frosted glass over the
/// window's one ground (`WindowBackdrop`), a shade darker, so the glow shows through blurred.
/// A soft shadow on the page at its trailing edge parts the two, not a second colour with a hard
/// edge. The material blends within the window only, so it never takes its colour from what lies
/// behind the window. Under Reduce Transparency it is the opaque `bgSidebar` with the hairline.
private struct SidebarGround: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    /// How far the shadow reaches onto the page.
    static let shadowWidth = 12.0
    /// How much of `sidebarTint` darkens the glass.
    static let tintShare = 0.4

    var body: some View {
        Group {
            if reduceTransparency {
                Color.av.bgSidebar
                    .overlay(alignment: .trailing) {
                        Rectangle().fill(Color.av.separator).frame(width: 1)
                    }
            } else {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .overlay(Color.av.sidebarTint.opacity(Self.tintShare))
                    .overlay(alignment: .trailing) {
                        LinearGradient(
                            colors: [Color.av.cardShadow, .clear], startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: Self.shadowWidth)
                        .offset(x: Self.shadowWidth)
                        .allowsHitTesting(false)
                    }
            }
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

/// Spec 5.1 and plan 3.2, top to bottom: the raven and "Aviary", then the groups of pages with
/// a small header and a coloured tile per row, and Settings pinned at the bottom. The Runs row
/// shows the count of active runs and hides it at zero.
struct SidebarView: View {
    @Binding var selection: SidebarPage
    var activeRunCount: Int = 0
    /// The app's version, shown beside the name (owner's request, 8 December 2026).
    var version: String?
    @Namespace private var namespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Tokens.Spacing.s) {
                RavenMark()
                    .frame(width: 32, height: 32)
                Text("Aviary")
                    .avStyle("brand")
                    .foregroundStyle(Color.av.textPrimary)
                if let version {
                    Text(verbatim: "v\(version)")
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                        .accessibilityLabel("Version \(version)")
                }
            }
            .padding(.horizontal, Tokens.Spacing.s)
            .padding(.bottom, Tokens.Spacing.xs)

            ForEach(SidebarGroup.ordered.filter { !$0.isPinnedToBottom }, id: \.self) { group in
                groupView(group)
            }

            Spacer(minLength: 0)

            ForEach(SidebarGroup.ordered.filter(\.isPinnedToBottom), id: \.self) { group in
                groupView(group)
            }
        }
        .animation(.av(Tokens.Motion.hover, reduceMotion: reduceMotion), value: selection)
        .padding(Tokens.Spacing.m)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(SidebarGround())
    }

    /// A group draws nothing when it has no pages.
    @ViewBuilder private func groupView(_ group: SidebarGroup) -> some View {
        let pages = group.pages
        if !pages.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                if let title = group.title {
                    SidebarGroupHeader(title)
                }
                ForEach(pages) { page in
                    SidebarRow(
                        title: page.title, symbol: page.symbol, tint: page.tint,
                        selected: selection == page,
                        badge: page == .runs ? activeRunCount : 0, namespace: namespace
                    ) {
                        selection = page
                    }
                }
            }
        }
    }
}

/// The closed sidebar (plan 3.2, ruling G2): a rail of tiles, 48 pt wide, in the same order as
/// the open sidebar, a thin divider between groups and Settings at the bottom. The raven sits on
/// top. The rail starts below the window's top strip, so the window's buttons stay clear.
struct SidebarRail: View {
    @Binding var selection: SidebarPage
    var activeRunCount: Int = 0
    @Namespace private var namespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let groups = SidebarGroup.ordered.filter { !$0.pages.isEmpty }
        let top = groups.filter { !$0.isPinnedToBottom }
        VStack(spacing: Tokens.Spacing.xs) {
            RavenMark()
                .frame(width: 24, height: 24)
                .padding(.bottom, Tokens.Spacing.xs)
            ForEach(Array(top.enumerated()), id: \.element) { index, group in
                if index > 0 {
                    Divider()
                        .frame(width: Tokens.RowHeight.sidebarRail / 2)
                        .padding(.vertical, Tokens.Spacing.xs)
                }
                tiles(group)
            }
            Spacer(minLength: 0)
            ForEach(groups.filter(\.isPinnedToBottom), id: \.self) { group in
                tiles(group)
            }
        }
        .animation(.av(Tokens.Motion.hover, reduceMotion: reduceMotion), value: selection)
        .padding(.vertical, Tokens.Spacing.s)
        .frame(width: Tokens.RowHeight.sidebarRail)
        .frame(maxHeight: .infinity)
        .background(SidebarGround())
    }

    private func tiles(_ group: SidebarGroup) -> some View {
        ForEach(group.pages) { page in
            SidebarRailTile(
                title: page.title, symbol: page.symbol, tint: page.tint,
                selected: selection == page,
                badge: page == .runs ? activeRunCount : 0, namespace: namespace
            ) {
                selection = page
            }
        }
    }
}
