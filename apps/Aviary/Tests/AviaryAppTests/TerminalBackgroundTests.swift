import AviaryDesignSystem
import Testing

/// Ruling H3: the terminal's background lets the window show through a little, and the text
/// keeps the design system's contrast of at least 4.5:1 on it.
@MainActor @Suite struct TerminalBackgroundTests {
    private func token(_ name: String) throws -> (dark: HexColor, light: HexColor) {
        let found = try #require(Tokens.allColors.first(where: { $0.name == name }))
        return (found.darkColor, found.lightColor)
    }

    @Test func theBackgroundIsSeeThroughButNotGone() {
        #expect(TerminalLook.backgroundOpacity < 1)
        #expect(TerminalLook.backgroundOpacity >= 0.5)
    }

    @Test func theTextKeepsItsContrastOnTheBlend() throws {
        let raised = try token("bgRaised")
        let window = try token("bgWindow")
        let text = try token("textPrimary")
        let opacity = TerminalLook.backgroundOpacity
        let dark = raised.dark.over(window.dark, opacity: opacity)
        let light = raised.light.over(window.light, opacity: opacity)
        #expect(HexColor.contrast(text.dark, dark) >= 4.5)
        #expect(HexColor.contrast(text.light, light) >= 4.5)
    }
}
