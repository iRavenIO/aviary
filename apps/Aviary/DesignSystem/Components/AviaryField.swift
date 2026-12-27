import SwiftUI

/// The sizes every field reads: 32 pt high, a corner of 10 and a line all around.
enum FieldMetrics {
    static let radius = Tokens.Radius.field
    static let minHeight = Tokens.Control.height
    static let borderWidth = 1.0
    // The line of a field with a wrong value is stronger than at rest.
    static let errorBorderWidth = 1.5
    static let focusRingWidth = FocusRingMetrics.width
    static let horizontalPadding = Tokens.Spacing.m
    static let verticalPadding = Tokens.Spacing.xs + ComponentMetrics.tightPadding
    static let borderToken = "fieldBorder"
    static let focusToken = "focusRing"
    static let errorToken = "degraded"
}

/// What a field shows in one state, apart from the drawing. Tests read it. The keyboard focus is
/// a ring outside the line, so a wrong field that has the focus shows both.
struct FieldLook: Equatable {
    var enabled = true
    var wrong = false
    var increasedContrast = false

    var fillToken: String { enabled ? "field" : "quiet" }
    var textToken: String { enabled ? "textPrimary" : "textSecondary" }
    var lineToken: String {
        if wrong { return FieldMetrics.errorToken }
        if increasedContrast { return "textPrimary" }
        return enabled ? FieldMetrics.borderToken : "separator"
    }
    var lineWidth: Double { wrong ? FieldMetrics.errorBorderWidth : FieldMetrics.borderWidth }
}

/// The ground and the line of a field, round whatever stands in it.
private struct FieldBox: ViewModifier {
    let look: FieldLook
    let focused: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: FieldMetrics.radius, style: .continuous)
        content
            .foregroundStyle(Color.av.named(look.textToken))
            .padding(.horizontal, FieldMetrics.horizontalPadding)
            .padding(.vertical, FieldMetrics.verticalPadding)
            .frame(minHeight: FieldMetrics.minHeight)
            .background(Color.av.named(look.fillToken), in: shape)
            .overlay(shape.strokeBorder(Color.av.named(look.lineToken), lineWidth: look.lineWidth))
            .controlFocusRing(shape, shown: focused)
    }
}

/// The frame of a text field, with the sentence of what is wrong below it.
struct AviaryFieldFrame: ViewModifier {
    let error: String?
    @FocusState private var hasFocus: Bool
    private var reading = ControlReading()

    init(error: String? = nil) { self.error = error }

    func body(content: Content) -> some View {
        let focused = reading.focused(own: hasFocus)
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            content
                .textFieldStyle(.plain)
                .avTextStyle("body")
                .focused($hasFocus)
                .accessibilityHint(error ?? "")
                .modifier(
                    FieldBox(
                        look: FieldLook(
                            enabled: reading.enabled, wrong: error != nil,
                            increasedContrast: reading.increasedContrast),
                        focused: focused))
            if let error {
                HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.xs) {
                    Image(systemName: "exclamationmark.circle.fill").accessibilityHidden(true)
                    Text(verbatim: error).fixedSize(horizontal: false, vertical: true)
                }
                .avTextStyle("caption")
                .foregroundStyle(Color.av.named(FieldMetrics.errorToken))
            }
        }
        .animation(reading.animation, value: focused)
        .onChange(of: error) { _, new in
            if let new { AccessibilityNotification.Announcement(new).post() }
        }
    }
}

extension View {
    /// Gives a `TextField` or `SecureField` the field frame in one line:
    /// `TextField("Host", text: $host).aviaryField()`.
    public func aviaryField() -> some View {
        modifier(AviaryFieldFrame())
    }

    /// As `aviaryField()`; `error` says in a sentence what is wrong with the value, or is nil.
    public func aviaryField(error: String?) -> some View {
        modifier(AviaryFieldFrame(error: error))
    }

    /// Gives the label of a menu the look of a field, with a chevron at its end. `fills` makes it
    /// as wide as its place.
    public func aviaryMenuField(fills: Bool = false) -> some View {
        modifier(MenuFieldFrame(fills: fills))
    }
}

private struct MenuFieldFrame: ViewModifier {
    let fills: Bool
    private var reading = ControlReading()

    init(fills: Bool) { self.fills = fills }

    func body(content: Content) -> some View {
        HStack(spacing: Tokens.Spacing.s) {
            content.avTextStyle("body").lineLimit(1)
            if fills { Spacer(minLength: 0) }
            Image(systemName: "chevron.down")
                .font(.system(size: ComponentMetrics.chipSymbolSize, weight: .semibold))
                .foregroundStyle(Color.av.textSecondary)
                .accessibilityHidden(true)
        }
        .modifier(
            FieldBox(
                look: FieldLook(
                    enabled: reading.enabled, increasedContrast: reading.increasedContrast),
                focused: reading.focused)
        )
        .contentShape(Rectangle())
    }
}

/// A fixed (read-only) value in the same frame as a field, so a value the user
/// cannot change still reads as a field and not as loose text. It can be selected and copied.
/// It takes no keyboard focus. Each line of the value has its own line; one that is too long is cut
/// in the middle and is whole under the pointer.
public struct FixedValueField: View {
    let value: String
    let monospaced: Bool
    private var reading = ControlReading()

    public init(_ value: String, monospaced: Bool = false) {
        self.value = value
        self.monospaced = monospaced
    }

    static func lineCount(_ value: String) -> Int {
        max(1, value.split(separator: "\n", omittingEmptySubsequences: false).count)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(value)
                .avTextStyle(monospaced ? "mono" : "body")
                .foregroundStyle(Color.av.textSecondary)
                .lineLimit(Self.lineCount(value))
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .modifier(
            FieldBox(
                look: FieldLook(increasedContrast: reading.increasedContrast), focused: false)
        )
        .help(value)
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
            TextField("Allow host", text: .constant("exa mple")).aviaryField(
                error: "A host name has no spaces. Write it as example.com.")
            FixedValueField("~/Sites/aviary", monospaced: true)
        }
    }
}
