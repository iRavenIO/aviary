import AppKit
import Testing

@testable import AviaryDesignSystem

/// Resolves every colour asset in both appearances. `swift test` copies the catalogue
/// without compiling it, so named colours cannot resolve there; the test then prints a
/// message and returns. Under `xcodebuild test` the catalogue is compiled (Assets.car is in
/// the bundle) and every token must resolve to the table's value.
@Suite struct NamedColorTests {
    private func rgb(_ name: String, darkAppearance: Bool, bundle: Bundle) -> HexColor? {
        guard let color = NSColor(named: NSColor.Name(name), bundle: bundle),
            let appearance = NSAppearance(named: darkAppearance ? .darkAqua : .aqua)
        else { return nil }
        var result: HexColor?
        appearance.performAsCurrentDrawingAppearance {
            guard let srgb = color.usingColorSpace(.sRGB) else { return }
            func byte(_ v: CGFloat) -> Int { Int((v * 255).rounded()) }
            result = HexColor(
                red: byte(srgb.redComponent), green: byte(srgb.greenComponent),
                blue: byte(srgb.blueComponent))
        }
        return result
    }

    private func alpha(_ name: String, darkAppearance: Bool, bundle: Bundle) -> Double? {
        guard let color = NSColor(named: NSColor.Name(name), bundle: bundle),
            let appearance = NSAppearance(named: darkAppearance ? .darkAqua : .aqua)
        else { return nil }
        var result: Double?
        appearance.performAsCurrentDrawingAppearance {
            result = color.usingColorSpace(.sRGB).map { Double($0.alphaComponent) }
        }
        return result
    }

    /// The colours of the design refresh (plan section 3.1) and ruling G11 are in the table,
    /// so the check below covers them in both appearances; this pins that they are there.
    @Test func refreshColoursAreInTheCatalogue() {
        let names = Set(Tokens.allColors.map(\.name))
        let wanted =
            [
                "glow", "edge", "edgeFaint", "sidebarTint", "rowHover", "selection", "fieldBorder",
                "focusRing",
            ]
            + CategoryTint.allCases.map(\.tokenName) + (0...4).map { "effortLevel\($0)" }
        for name in wanted { #expect(names.contains(name), "\(name) missing") }
    }

    @Test func everyTokenResolvesInBothAppearances() {
        let bundle = AviaryColors.resourceBundle
        guard bundle.url(forResource: "Assets", withExtension: "car") != nil else {
            print(
                "NamedColorTests skipped: the colour catalogue is not compiled here (run make test-xcode)"
            )
            return
        }
        for token in Tokens.allColors {
            #expect(
                rgb(token.name, darkAppearance: true, bundle: bundle) == token.darkColor,
                "\(token.name) dark")
            #expect(
                rgb(token.name, darkAppearance: false, bundle: bundle) == token.lightColor,
                "\(token.name) light")
            for dark in [true, false] {
                let want = dark ? token.darkAlpha : token.lightAlpha
                let got = alpha(token.name, darkAppearance: dark, bundle: bundle) ?? -1
                #expect(abs(got - want) < 0.002, "\(token.name) opacity, dark \(dark)")
            }
        }
    }
}
