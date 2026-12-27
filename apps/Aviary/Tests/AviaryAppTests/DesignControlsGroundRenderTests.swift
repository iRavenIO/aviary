import AviaryKit
import SwiftUI
import Testing

@testable import AviaryDesignSystem

/// The ground, the fields, the tiles, the raven and the toast, light and dark, to `.build/render/`.
@MainActor @Suite struct DesignControlsGroundRenderTests {
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func fields(scheme: ColorScheme) throws {
        func forms(_ state: ShownControlState?) -> some View {
            VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                TextField("Allow host", text: .constant("")).aviaryField()
                TextField("Allow host", text: .constant("example.com")).aviaryField()
                TextField("Allow host", text: .constant("exa mple")).aviaryField(
                    error: "A host name has no spaces. Write it as example.com.")
                TextField("Allow host", text: .constant("example.com")).aviaryField()
                    .disabled(true)
                Text("Allow list").aviaryMenuField(fills: true)
                Text("Allow list").aviaryMenuField()
                Text("Allow list").aviaryMenuField().disabled(true)
                FixedValueField(
                    "/Users/person/Sites/Github/a-company/a-long-name/a-project", monospaced: true)
                FixedValueField("# aviary\nexport PATH=~/.aviary/bin:$PATH", monospaced: true)
            }
            .frame(width: 300)
            .environment(\.shownControlState, state)
        }
        let view = HStack(alignment: .top, spacing: Tokens.Spacing.l) {
            forms(nil).pageCard()
            forms(.init(focused: true)).pageCard()
            forms(.init(increasedContrast: true)).pageCard()
                .environment(\.shownControlState, .init(increasedContrast: true))
        }
        .padding(Tokens.Spacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.av.bgWindow)
        try ShellRenderTests.render(
            view, name: "design-controls-fields", scheme: scheme, width: 1100, height: 540)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func groundAndParts(scheme: ColorScheme) throws {
        let view = VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            HStack(alignment: .bottom, spacing: Tokens.Spacing.l) {
                ForEach([16.0, 24, 32, 64, 128], id: \.self) { side in
                    RavenMark().frame(width: side, height: side)
                }
            }
            HStack(spacing: Tokens.Spacing.s) {
                ForEach(CategoryKind.allCases, id: \.self) { kind in
                    Text(verbatim: kind.rawValue)
                        .font(Font.av(Tokens.textStyle("badge")))
                        .foregroundStyle(Color.av.kindWord(kind))
                        .padding(Tokens.Spacing.s)
                        .background(Color.av.kindGround(kind))
                }
            }
            HStack(spacing: Tokens.Spacing.s) {
                ForEach([DataPart.first, .second, .third, .rest], id: \.self) { part in
                    Color.av.data(part).frame(width: Tokens.Spacing.xxl, height: Tokens.Spacing.l)
                }
            }
            AdaptiveGrid(minWidth: PageLayout.tileMinWidth) {
                ForEach(0..<5, id: \.self) { _ in
                    Text("Changes to review").font(Font.av(Tokens.textStyle("body"))).pageCard()
                }
            }
            Text(
                "A line of text that is read, and not only looked at, is never longer than 560 points, whatever the width of the page is."
            )
            .font(Font.av(Tokens.textStyle("body"))).readableLine()
            .pageCard()
        }
        .foregroundStyle(Color.av.textPrimary)
        .pageColumn()
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color.av.bgWindow)
        try ShellRenderTests.render(
            view, name: "design-controls-ground", scheme: scheme, width: 804, height: 620)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func toasts(scheme: ColorScheme) throws {
        let view = VStack(spacing: Tokens.Spacing.m) {
            ForEach(ResultLine.Tone.allCases, id: \.self) { tone in
                ToastView(text: "The image pet-shop was not built.", tone: tone)
            }
            ToastView(
                text:
                    "The image pet-shop was not built, because the Mac has no free disk space. The old image is still there and your runs go on. Clear the cache in Settings, then build the image again."
            )
            ToastView(text: "The image was not built.")
                .environment(\.shownControlState, .init(increasedContrast: true))
        }
        .padding(Tokens.Spacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color.av.bgWindow)
        try ShellRenderTests.render(
            view, name: "design-controls-toast", scheme: scheme, width: 480, height: 420)
    }
}
