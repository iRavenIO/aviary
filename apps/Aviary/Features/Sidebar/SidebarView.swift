import AviaryAppCore
import AviaryDesignSystem
import SwiftUI

/// The groups of the sidebar, top to bottom. ALL AGENTS sits between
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

/// The pages of the sidebar, top to bottom: Dashboard, Runs,
/// Review, Activity, Network, Context, Memory, Images, Settings. All are real pages. "Work"
/// holds Dashboard and Runs; Review heads "All agents", above Activity, Network, Context
/// and Memory.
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

    /// The page's icon, from the one list of icons.
    var symbol: String {
        let thing: Tokens.Icons.Thing =
            switch self {
            case .dashboard: .dashboard
            case .runs: .runs
            case .review: .review
            case .activity: .activity
            case .network: .network
            case .context: .context
            case .memory: .memory
            case .images: .images
            case .settings: .settings
            }
        return thing.symbol
    }

    var group: SidebarGroup {
        switch self {
        case .dashboard, .runs: .work
        case .review, .activity, .network, .context, .memory: .allAgents
        case .images: .environment
        case .settings: .footer
        }
    }
}

/// The numbers beside the places, only where the app knows one. A zero shows nothing.
struct SidebarCounts: Equatable {
    var activeRuns = 0
    var runsToReview = 0

    func count(_ page: SidebarPage) -> Int {
        switch page {
        case .runs: activeRuns
        case .review: runsToReview
        default: 0
        }
    }

    /// What the number counts, for VoiceOver: "Runs, 2 active", "Review, 1 run to review".
    func word(_ page: SidebarPage) -> String {
        guard page == .review else { return "active" }
        return runsToReview == 1 ? "run to review" : "runs to review"
    }
}

/// The keys of the sidebar: up and down go to the place before and after, Home and End to the
/// first and the last, across the groups. It stops at both ends.
enum SidebarKeys {
    static let keys: Set<KeyEquivalent> = [.upArrow, .downArrow, .home, .end]
    /// The places as they stand, top to bottom.
    static var places: [SidebarPage] { SidebarGroup.ordered.flatMap(\.pages) }

    static func page(after key: KeyEquivalent, from page: SidebarPage) -> SidebarPage? {
        guard let index = places.firstIndex(of: page) else { return nil }
        let next: Int
        switch key {
        case .upArrow: next = index - 1
        case .downArrow: next = index + 1
        case .home: next = 0
        case .end: next = places.count - 1
        default: return nil
        }
        return next != index && places.indices.contains(next) ? places[next] : nil
    }
}

/// Makes the sidebar one stop of the keyboard, as a list is: Tab comes to it, the arrow keys
/// choose. A click brings the keyboard too, but shows no ring.
private struct SidebarKeyboard: ViewModifier {
    @Binding var selection: SidebarPage
    @Binding var ringShown: Bool
    @FocusState.Binding var focused: Bool

    func body(content: Content) -> some View {
        content
            .focusable(interactions: .edit)
            .focused($focused)
            .focusEffectDisabled()
            .onKeyPress(keys: SidebarKeys.keys) { press in
                ringShown = true
                guard let next = SidebarKeys.page(after: press.key, from: selection) else {
                    return .handled
                }
                selection = next
                return .handled
            }
            .onChange(of: focused) { _, now in if !now { ringShown = true } }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Sidebar")
    }
}

/// Top to bottom: the raven and "Aviary", then the groups of pages with
/// a small header and a line icon per row, and Settings pinned at the bottom. A place shows
/// its count (`SidebarCounts`) and hides it at zero.
struct SidebarView: View {
    @Binding var selection: SidebarPage
    var counts = SidebarCounts()
    /// The app's version, shown beside the name.
    var version: String?
    var lock: ActionLockModel?
    @Namespace private var namespace
    @FocusState private var focused: Bool
    @State private var ringShown = true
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
                        .lineLimit(1)
                        .accessibilityLabel("Version \(version)")
                }
            }
            .padding(.horizontal, Tokens.Spacing.s)
            .padding(.bottom, Tokens.Spacing.s)

            ForEach(SidebarGroup.ordered.filter { !$0.isPinnedToBottom }, id: \.self) { group in
                groupView(group)
            }

            Spacer(minLength: 0)

            if let lock, lock.state != nil {
                SidebarLock(lock: lock, namespace: namespace) { selection = .settings }
            }
            ForEach(SidebarGroup.ordered.filter(\.isPinnedToBottom), id: \.self) { group in
                groupView(group)
            }
        }
        .animation(.av(Tokens.Motion.hover, reduceMotion: reduceMotion), value: selection)
        .modifier(
            SidebarKeyboard(selection: $selection, ringShown: $ringShown, focused: $focused)
        )
        .padding(Tokens.Spacing.m)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.av.bgSidebar.ignoresSafeArea())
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
                        title: page.title, symbol: page.symbol,
                        selected: selection == page, badge: counts.count(page),
                        badgeWord: counts.word(page),
                        focused: focused && ringShown && selection == page, namespace: namespace
                    ) {
                        ringShown = false
                        selection = page
                        focused = true
                    }
                }
            }
        }
    }
}

/// The sidebar of a narrow window: a rail of icons, 48 pt wide, in the same
/// order as the open sidebar, a thin line between groups and Settings at the bottom. The raven
/// sits on top. A place says its name under the pointer.
struct SidebarRail: View {
    @Binding var selection: SidebarPage
    var counts = SidebarCounts()
    var lock: ActionLockModel?
    @Namespace private var namespace
    @FocusState private var focused: Bool
    @State private var ringShown = true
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
                    Color.av.separator
                        .frame(
                            width: Tokens.RowHeight.sidebarRail / 2,
                            height: ShellPanelMetrics.edgeWidth
                        )
                        .padding(.vertical, Tokens.Spacing.xs)
                        .accessibilityHidden(true)
                }
                tiles(group)
            }
            Spacer(minLength: 0)
            if let lock, lock.state != nil {
                SidebarLock(lock: lock, isRail: true, namespace: namespace) {
                    selection = .settings
                }
            }
            ForEach(groups.filter(\.isPinnedToBottom), id: \.self) { group in
                tiles(group)
            }
        }
        .animation(.av(Tokens.Motion.hover, reduceMotion: reduceMotion), value: selection)
        .modifier(
            SidebarKeyboard(selection: $selection, ringShown: $ringShown, focused: $focused)
        )
        .padding(.vertical, Tokens.Spacing.s)
        .frame(width: Tokens.RowHeight.sidebarRail)
        .frame(maxHeight: .infinity)
        .background(Color.av.bgSidebar.ignoresSafeArea())
    }

    private func tiles(_ group: SidebarGroup) -> some View {
        ForEach(group.pages) { page in
            SidebarRailItem(
                title: page.title, symbol: page.symbol,
                selected: selection == page, badge: counts.count(page),
                badgeWord: counts.word(page),
                focused: focused && ringShown && selection == page, namespace: namespace
            ) {
                ringShown = false
                selection = page
                focused = true
            }
        }
    }
}
