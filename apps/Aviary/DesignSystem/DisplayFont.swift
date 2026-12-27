import CoreText
import Foundation

/// Schibsted Grotesk, the font of titles, the product's name and large numbers. The file has one
/// axis for the weight (`wght`, 400 to 900); macOS reads the woff2 as it is. Nothing is registered
/// with the system: the font is made from the file of this module. Without the file every call
/// gives nil, and the caller takes the bold font of the system.
enum DisplayFont {
    /// `wght` as the number CoreText names an axis with.
    static let weightAxis = 0x7767_6874
    static let boldWeight = 700.0

    /// The module's font file; nil when it is not in the bundle.
    static var url: URL? {
        Bundle.module.url(
            forResource: "SchibstedGrotesk", withExtension: "woff2", subdirectory: "Fonts")
    }

    /// The bold cut of the font in `file`; nil when the file holds no font.
    static func boldDescriptor(file: URL?) -> CTFontDescriptor? {
        guard let file,
            let found = CTFontManagerCreateFontDescriptorsFromURL(file as CFURL)
                as? [CTFontDescriptor], let first = found.first
        else { return nil }
        let bold: [CFString: Any] = [
            kCTFontVariationAttribute: [weightAxis: boldWeight]
        ]
        return CTFontDescriptorCreateCopyWithAttributes(first, bold as CFDictionary)
    }

    /// Read once. A font descriptor never changes after it is made.
    private nonisolated(unsafe) static let bold = boldDescriptor(file: url)

    /// The bold font at `size` points, with figures of one width when `tabularDigits` is set.
    static func bold(size: Double, tabularDigits: Bool) -> CTFont? {
        guard var descriptor = bold else { return nil }
        if tabularDigits {
            descriptor = CTFontDescriptorCreateCopyWithFeature(
                descriptor, kNumberSpacingType as CFNumber, kMonospacedNumbersSelector as CFNumber)
        }
        return CTFontCreateWithFontDescriptor(descriptor, size, nil)
    }
}
