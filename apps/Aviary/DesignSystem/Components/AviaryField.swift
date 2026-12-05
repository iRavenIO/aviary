import SwiftUI

/// The sizes every field reads (ruling G11: no field without a border).
enum FieldMetrics {
    static let radius = Tokens.Radius.field
    static let borderWidth = 1.0
    // Spec is silent: Preen's focus ring is 2 pt.
    static let focusRingWidth = 2.0
    static let horizontalPadding = Tokens.Spacing.s
    static let verticalPadding = Tokens.Spacing.xs + ComponentMetrics.tightPadding
    static let borderToken = "fieldBorder"
    static let focusToken = "focusRing"

    /// The colour of the edge: the focus ring while the field has the keyboard focus, the
    /// field border otherwise. A field always has one of the two.
    static func edgeToken(focused: Bool) -> String { focused ? focusToken : borderToken }
    static func edgeWidth(focused: Bool) -> Double { focused ? focusRingWidth : borderWidth }
}

/// The frame of a text field (ruling G11): an inset fill, the `fieldBorder` edge of radius
/// `field`, and the `focusRing` while the field has the keyboard focus.
struct AviaryFieldFrame: ViewModifier {
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: FieldMetrics.radius, style: .continuous)
        content
            .textFieldStyle(.plain)
            .avTextStyle("body")
            .focused($focused)
            .padding(.horizontal, FieldMetrics.horizontalPadding)
            .padding(.vertical, FieldMetrics.verticalPadding)
            .background(Color.av.bgWindow, in: shape)
            .overlay(
                shape.strokeBorder(
                    Color.av.named(FieldMetrics.edgeToken(focused: focused)),
                    lineWidth: FieldMetrics.edgeWidth(focused: focused))
            )
            .animation(.av(Tokens.Motion.hover, reduceMotion: reduceMotion), value: focused)
    }
}

extension View {
    /// Gives a `TextField` or `SecureField` the field frame of the refresh in one line:
    /// `TextField("Host", text: $host).aviaryField()`.
    public func aviaryField() -> some View {
        modifier(AviaryFieldFrame())
    }
}

/// A fixed (read-only) value in the same frame as a field (ruling G11), so a value the user
/// cannot change still reads as a field and not as loose text. It can be selected and copied.
/// It takes no keyboard focus, so it shows the border only.
public struct FixedValueField: View {
    let value: String
    let monospaced: Bool

    public init(_ value: String, monospaced: Bool = false) {
        self.value = value
        self.monospaced = monospaced
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: FieldMetrics.radius, style: .continuous)
        Text(value)
            .avTextStyle(monospaced ? "mono" : "body")
            .foregroundStyle(Color.av.textSecondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
            .padding(.horizontal, FieldMetrics.horizontalPadding)
            .padding(.vertical, FieldMetrics.verticalPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.av.bgWindow, in: shape)
            .overlay(
                shape.strokeBorder(
                    Color.av.named(FieldMetrics.borderToken),
                    lineWidth: FieldMetrics.borderWidth)
            )
    }
}

#Preview("Fields · Dark") {
    PreviewPanel(scheme: .dark) { AviaryFieldGallery().pageCard() }
}

#Preview("Fields · Light") {
    PreviewPanel(scheme: .light) { AviaryFieldGallery().pageCard() }
}

private struct AviaryFieldGallery: View {
    @State private var host = ""

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            TextField("Allow host", text: $host).aviaryField()
            FixedValueField("~/Sites/aviary", monospaced: true)
        }
    }
}
