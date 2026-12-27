import AppKit
import AviaryDesignSystem
import SwiftUI
import Testing

/// The ground of every terminal is the solid dark field in both appearances, and the
/// text keeps the design system's contrast of at least 4.5:1 on it, also where it is selected.
@MainActor @Suite struct TerminalBackgroundTests {
    private func dark(_ name: String) throws -> HexColor {
        try #require(Tokens.allColors.first(where: { $0.name == name })).darkColor
    }

    @Test func theGroundIsSolid() throws {
        let ground = try #require(NSColor(TerminalLook.ground).usingColorSpace(.sRGB))
        #expect(ground.alphaComponent == 1)
    }

    @Test func theTextKeepsItsContrast() throws {
        let ground = try dark("field")
        let text = try dark("textPrimary")
        #expect(HexColor.contrast(text, ground) >= 4.5)
        #expect(HexColor.contrast(try dark("mark"), ground) >= 3)
        // The selection is laid over the ground; its full colour is the lightest it can be.
        let line = try dark("fieldBorder")
        let part = TerminalLook.selectionStrength
        func mixed(_ a: Int, _ b: Int) -> Int {
            Int((Double(a) * part + Double(b) * (1 - part)).rounded())
        }
        let selected = HexColor(
            red: mixed(line.red, ground.red), green: mixed(line.green, ground.green),
            blue: mixed(line.blue, ground.blue))
        #expect(HexColor.contrast(text, selected) >= 4.5)
        #expect(HexColor.contrast(selected, ground) >= 1.5)
    }
}
