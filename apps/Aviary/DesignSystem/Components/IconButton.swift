import SwiftUI

/// A round button of 32 pt with an SF Symbol of 14 pt. The label is required: it is the name for
/// VoiceOver and the words shown under the pointer. With `fitted` the symbol fills a box of 16 pt,
/// so its edge can stand on a column. `kind` is `.primary` for the one main action of
/// a view, `.quiet` for one without a ground; `selected` marks a button that stays down.
/// `symbolToken` colours only the symbol: a button that stops something looks as quiet as the one
/// beside it.
public struct IconButton: View {
    let symbol: String
    let label: String
    let kind: PillButtonKind
    let selected: Bool
    let busy: Bool
    let fitted: Bool
    let symbolToken: String?
    let action: () -> Void

    public init(
        symbol: String, label: String, kind: PillButtonKind = .secondary, selected: Bool = false,
        busy: Bool = false, fitted: Bool = false, symbolToken: String? = nil,
        action: @escaping () -> Void
    ) {
        self.symbol = symbol
        self.label = label
        self.kind = kind
        self.selected = selected
        self.busy = busy
        self.fitted = fitted
        self.symbolToken = symbolToken
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            if fitted {
                LineIcon(symbol).foregroundStyle(Color.av.textSecondary)
            } else if let symbolToken {
                symbolImage.foregroundStyle(Color.av.named(symbolToken))
            } else {
                symbolImage
            }
        }
        .buttonStyle(IconButtonStyle(kind: kind, selected: selected, busy: busy))
        .help(label)
        .accessibilityLabel(label)
    }

    private var symbolImage: some View {
        Image(systemName: symbol)
            .font(.system(size: ComponentMetrics.iconButtonSymbolSize, weight: .medium))
    }
}

private struct IconButtonStyle: ButtonStyle {
    let kind: PillButtonKind
    let selected: Bool
    let busy: Bool

    func makeBody(configuration: Configuration) -> some View {
        IconButtonBody(configuration: configuration, kind: kind, selected: selected, busy: busy)
    }
}

/// The states of a pill button, on a circle.
private struct IconButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let kind: PillButtonKind
    let selected: Bool
    let busy: Bool
    private var reading = ControlReading()

    init(
        configuration: ButtonStyleConfiguration, kind: PillButtonKind, selected: Bool, busy: Bool
    ) {
        self.configuration = configuration
        self.kind = kind
        self.selected = selected
        self.busy = busy
    }

    private var look: PillButtonLook {
        PillButtonLook(
            kind: kind, selected: selected, busy: busy, enabled: reading.enabled,
            hovered: reading.hovered && !busy, pressed: reading.pressed(configuration.isPressed),
            reduceMotion: reading.reduceMotion, increasedContrast: reading.increasedContrast)
    }

    var body: some View {
        let look = look
        let ink = Color.av.named(look.textToken)
        let side = ComponentMetrics.iconButtonSize
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.iconButton)
        configuration.label
            .foregroundStyle(look.labelDrawn ? ink : Color.clear)
            .frame(width: side, height: side)
            .overlay {
                if look.showsSpinner {
                    WorkingRing(
                        side: ComponentMetrics.iconButtonSymbolSize, reduceMotion: look.reduceMotion
                    )
                    .foregroundStyle(ink)
                }
            }
            .background {
                if let fill = look.fill {
                    shape.fill(Color.av.named(fill.token).opacity(fill.opacity))
                }
            }
            .overlay {
                if let line = look.lineToken {
                    shape.strokeBorder(
                        Color.av.named(line), lineWidth: ComponentMetrics.iconButtonBorder)
                }
            }
            .controlFocusRing(shape, shown: reading.focused)
            .contentShape(Rectangle())
            .scaleEffect(look.scale)
            .opacity(look.opacity)
            .allowsHitTesting(look.takesClick)
            .onHover { reading.setPointer(inside: $0) }
            // Not when work starts or ends: the word and the ring would show through each other.
            .animation(reading.animation, value: look.hovered)
            .animation(reading.animation, value: look.pressed)
            .animation(reading.animation, value: look.selected)
            .focusEffectDisabled()
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityValue(busy ? "Working" : "")
    }
}

#Preview("IconButton · Dark") {
    PreviewPanel(scheme: .dark) { IconButtonGallery() }
}

#Preview("IconButton · Light") {
    PreviewPanel(scheme: .light) { IconButtonGallery() }
}

private struct IconButtonGallery: View {
    var body: some View {
        HStack(spacing: Tokens.Spacing.s) {
            ForEach(Tokens.Icons.runHeader, id: \.item) { icon in
                IconButton(symbol: icon.symbol, label: icon.item) {}
            }
            IconButton(symbol: "plus", label: "New Run", kind: .primary) {}
            IconButton(symbol: "arrow.clockwise", label: "Refresh", busy: true) {}
        }
    }
}
