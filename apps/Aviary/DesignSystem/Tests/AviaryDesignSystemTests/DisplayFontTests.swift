import CoreText
import Foundation
import SwiftUI
import Testing

@testable import AviaryDesignSystem

/// The font of titles and large numbers comes from the module's own file, in a real bold.
@Suite struct DisplayFontTests {
    private func width(_ text: String, _ font: CTFont) -> Double {
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(
                string: text, attributes: [.init(kCTFontAttributeName as String): font]))
        return CTLineGetTypographicBounds(line, nil, nil, nil)
    }

    @Test func theFileGivesABoldWithTheWeightAxis() throws {
        let font = try #require(DisplayFont.bold(size: 27, tabularDigits: false))
        #expect(CTFontCopyFamilyName(font) as String == "Schibsted Grotesk")
        #expect(CTFontGetSize(font) == 27)
        #expect(CTFontGetSymbolicTraits(font).contains(.traitBold))
        let variation = CTFontCopyVariation(font) as? [Int: Double]
        #expect(variation?[DisplayFont.weightAxis] == DisplayFont.boldWeight)
        // The axis moves the outlines: the same words are wider than in the regular cut.
        let file = try #require(DisplayFont.url)
        let cuts = CTFontManagerCreateFontDescriptorsFromURL(file as CFURL) as? [CTFontDescriptor]
        let regular = CTFontCreateWithFontDescriptor(try #require(cuts?.first), 27, nil)
        #expect(width("Dashboard", font) > width("Dashboard", regular) + 2)
    }

    @Test func figuresOfOneWidth() throws {
        let font = try #require(DisplayFont.bold(size: 24, tabularDigits: true))
        #expect(abs(width("1111", font) - width("0000", font)) < 0.01)
    }

    /// Without the file there is no font and no crash; the style is the system's bold font.
    @Test func aMissingOrBrokenFileGivesNil() throws {
        #expect(DisplayFont.boldDescriptor(file: nil) == nil)
        let folder = FileManager.default.temporaryDirectory
        #expect(
            DisplayFont.boldDescriptor(file: folder.appendingPathComponent("no-such.woff2")) == nil)
        let broken = folder.appendingPathComponent("\(UUID().uuidString).woff2")
        try Data("not a font".utf8).write(to: broken)
        defer { try? FileManager.default.removeItem(at: broken) }
        #expect(DisplayFont.boldDescriptor(file: broken) == nil)
    }

    /// The licence is shipped beside the font.
    @Test func theLicenceIsInTheBundle() throws {
        let url = try #require(
            AviaryColors.resourceBundle.url(
                forResource: "SchibstedGrotesk-LICENSE", withExtension: "txt",
                subdirectory: "Fonts"))
        #expect(try String(contentsOf: url, encoding: .utf8).contains("SIL Open Font License"))
    }
}

/// The raven is drawn from the design's own points.
@Suite struct RavenMarkTests {
    @Test func theDrawingFillsItsSquareAndLooksToTheRight() {
        let line = RavenDrawing.line.boundingRect
        let beak = RavenDrawing.beak.boundingRect
        #expect(line.minX >= 0 && line.maxY <= RavenDrawing.side)
        #expect(beak.maxX <= RavenDrawing.side)
        #expect(beak.midX > line.midX)
    }

    @Test func smallSizesHaveTheThickerLine() {
        #expect(RavenDrawing.lineWidth(side: 16) == 27)
        #expect(RavenDrawing.lineWidth(side: 32) == 27)
        #expect(RavenDrawing.lineWidth(side: 33) == 15)
    }
}
