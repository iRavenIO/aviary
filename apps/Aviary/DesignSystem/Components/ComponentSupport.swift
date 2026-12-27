import SwiftUI

// Shared helpers for the components: the text style modifier, sizes that Tokens.swift
// does not hold, and the dark and light preview host.

enum ComponentMetrics {
    // Fixed width of the type badge so rows align. The longest word, CHECKPOINT, is
    // 80 pt wide and has 4 pt at each side.
    static let typeBadgeWidth = 88.0
    // Icon button is a 32 pt square with a 1 pt border and a 14 pt symbol.
    static let iconButtonSize = Tokens.Control.height
    static let iconButtonBorder = 1.0
    static let iconButtonSymbolSize = Tokens.SymbolSize.large
    // The ground of a state is 10 percent of its colour.
    static let stateGround = 0.1
    // Sizes of the status dot and the filter chip symbol.
    static let pillDotSize = 6.0
    static let chipSymbolSize = Tokens.SymbolSize.small
    static let tabSymbolSize = Tokens.SymbolSize.regular
    // Token missing: Tokens.Spacing has no 2 pt step; used for tight vertical padding.
    static let tightPadding = 2.0
}

extension View {
    /// Applies a text style of `Tokens.textStyles` by name.
    func avTextStyle(_ name: String) -> some View { font(Font.av(Tokens.textStyle(name))) }
}

/// The ring around the control that has the keyboard focus: 2 pt wide and 2 pt away from it.
enum FocusRingMetrics {
    static let width = 2.0
    static let gap = 2.0
    static var outset: Double { width + gap }
}

extension View {
    /// Draws the focus ring around `shape`. It takes no space and no click. With `inside` it stands
    /// within the shape, for one that touches its neighbours.
    func controlFocusRing<S: InsettableShape>(_ shape: S, shown: Bool, inside: Bool = false)
        -> some View
    {
        overlay {
            if shown {
                shape.inset(by: inside ? 0 : -FocusRingMetrics.outset)
                    .strokeBorder(Color.av.focusRing, lineWidth: FocusRingMetrics.width)
                    .allowsHitTesting(false)
            }
        }
    }
}

/// A state of a control that is given from outside, so a preview or a render test can show what
/// needs a pointer, a keyboard or a setting of the Mac.
struct ShownControlState: Equatable, Sendable {
    var hovered = false
    var pressed = false
    var focused = false
    var reduceMotion = false
    var increasedContrast = false
}

extension EnvironmentValues {
    /// Nil in the app: every control then reads its real state.
    @Entry var shownControlState: ShownControlState? = nil
}

/// The state every control reads: the pointer, the keyboard focus and the settings of the Mac.
struct ControlReading: DynamicProperty {
    @Environment(\.shownControlState) private var shown
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @Environment(\.accessibilityReduceMotion) private var motionIsReduced
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var pointerInside = false

    var enabled: Bool { isEnabled }
    var hovered: Bool { isEnabled && (shown?.hovered ?? pointerInside) }
    var focused: Bool { isEnabled && (shown?.focused ?? isFocused) }
    var reduceMotion: Bool { shown?.reduceMotion ?? motionIsReduced }
    var increasedContrast: Bool { shown?.increasedContrast ?? (contrast == .increased) }
    var animation: Animation? { .av(Tokens.Motion.hover, reduceMotion: reduceMotion) }

    /// For a control that keeps its own focus, such as a text field.
    func focused(own: Bool) -> Bool { isEnabled && (shown?.focused ?? own) }
    func pressed(_ isPressed: Bool) -> Bool { shown?.pressed ?? isPressed }
    func setPointer(inside: Bool) { pointerInside = inside }

    /// The line around a thing: stronger under Increase Contrast.
    var lineToken: String { ControlLine.token(increasedContrast: increasedContrast) }
}

enum ControlLine {
    static func token(increasedContrast: Bool) -> String {
        increasedContrast ? "textSecondary" : "separator"
    }
}

/// Work that goes on inside a control: an open ring that turns, in the colour of the text around
/// it. With Reduce Motion three dots stand still in its place.
struct WorkingRing: View {
    let side: Double
    let reduceMotion: Bool

    // One turn a second, a ring open by a quarter.
    static let share = 0.75
    static let lineWidth = 2.0
    static let framesPerSecond = 30.0

    var body: some View {
        if reduceMotion {
            Image(systemName: "ellipsis")
                .font(.system(size: side, weight: .semibold))
                .accessibilityHidden(true)
        } else {
            TimelineView(.animation(minimumInterval: 1 / Self.framesPerSecond)) { context in
                let turn = context.date.timeIntervalSinceReferenceDate
                    .truncatingRemainder(dividingBy: 1)
                Circle()
                    .inset(by: Self.lineWidth / 2)
                    .trim(from: 0, to: Self.share)
                    .stroke(style: StrokeStyle(lineWidth: Self.lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(turn * 360))
            }
            .frame(width: side, height: side)
            .accessibilityHidden(true)
        }
    }
}

/// A choice among things that stand side by side, as tabs and filters do: the arrow keys and the
/// words for VoiceOver.
enum SideBySideChoice {
    static let keys: Set<KeyEquivalent> = [.leftArrow, .rightArrow, .home, .end]

    /// The place the key leads to, or nil when there is none to go to.
    static func place(after key: KeyEquivalent, from index: Int?, count: Int) -> Int? {
        guard count > 0 else { return nil }
        let next: Int
        switch key {
        case .leftArrow: next = (index ?? 1) - 1
        case .rightArrow: next = (index ?? -1) + 1
        case .home: next = 0
        case .end: next = count - 1
        default: return nil
        }
        return next == index || !(0..<count).contains(next) ? nil : next
    }

    /// "tab, 2 of 9"; VoiceOver adds "selected" for the chosen one by itself.
    static func spokenPlace(kind: String, index: Int, count: Int) -> String {
        "\(kind), \(index + 1) of \(count)"
    }
}

/// Things in a row that go on in the next line when the width ends, so none is cut.
struct WrappingRow: Layout {
    var spacing = Tokens.Spacing.s
    var lineSpacing = Tokens.Spacing.s

    private func lines(_ width: CGFloat?, _ subviews: Subviews) -> [(
        range: Range<Int>, size: CGSize
    )] {
        let limit = width ?? .infinity
        var lines: [(range: Range<Int>, size: CGSize)] = []
        var start = 0
        var size = CGSize.zero
        for index in subviews.indices {
            let item = subviews[index].sizeThatFits(ProposedViewSize(width: width, height: nil))
            if index > start, size.width + spacing + item.width > limit {
                lines.append((start..<index, size))
                start = index
                size = .zero
            }
            size.width += (index > start ? spacing : 0) + item.width
            size.height = max(size.height, item.height)
        }
        if start < subviews.count { lines.append((start..<subviews.count, size)) }
        return lines
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let lines = lines(proposal.width, subviews)
        return CGSize(
            width: lines.map(\.size.width).max() ?? 0,
            height: lines.map(\.size.height).reduce(0, +)
                + CGFloat(max(0, lines.count - 1)) * lineSpacing)
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
        var y = bounds.minY
        // The width that was measured: a line that fitted then fits again, whatever was rounded.
        for line in lines(proposal.width ?? bounds.width, subviews) {
            var x = bounds.minX
            for index in line.range {
                let offer = ProposedViewSize(width: proposal.width, height: nil)
                let item = subviews[index].sizeThatFits(offer)
                subviews[index].place(
                    at: CGPoint(x: x, y: y + (line.size.height - item.height) / 2), proposal: offer)
                x += item.width + spacing
            }
            y += line.size.height + lineSpacing
        }
    }
}

/// A panel with the window background in a fixed colour scheme, used by previews.
struct PreviewPanel<Content: View>: View {
    let scheme: ColorScheme
    @ViewBuilder let content: Content

    var body: some View {
        content
            .padding(Tokens.Spacing.l)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.av.bgWindow)
            .environment(\.colorScheme, scheme)
    }
}
