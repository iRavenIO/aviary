import SwiftUI
import Testing

/// Renders the three Coming soon pages in both colour schemes, and checks that a Coming soon
/// page has no control.
///
/// Structural rule: the static `Body` type of a view spells out every view inside it, as
/// nested generic names. A page has no control when that type name holds none of `Button`,
/// `Toggle`, `TextField`, `SecureField`, `Picker`, `List`, `Table`, `TabView`, `Menu` or
/// `AnyView` (`AnyView` would hide what is inside). The same holds for each view the page
/// builds from outside SwiftUI, here `PageHeader`.
@MainActor @Suite struct ComingSoonRenderTests {
    private static let forbidden = [
        "Button", "Toggle", "TextField", "SecureField", "Picker", "List", "Table", "TabView",
        "Menu", "AnyView",
    ]

    /// The forbidden names found in the static body type of a view.
    static func controls<V: View>(in view: V) -> [String] {
        let name = String(reflecting: V.Body.self)
        return forbidden.filter { word in
            // Whole words only: "ButtonStyle" is not "Button", but "ButtonBorderShape" is no
            // control either, so a word must end at a non-letter.
            name.range(of: "\\b\(word)\\b", options: .regularExpression) != nil
        }
    }

    @Test(arguments: [SidebarPage.review, .timeline, .gateway])
    func hasNoControl(page: SidebarPage) {
        #expect(Self.controls(in: ComingSoonPage(page: page)).isEmpty)
        #expect(Self.controls(in: PageHeader(title: page.title)).isEmpty)
    }

    private struct WithButton: View {
        var body: some View {
            VStack {
                Text("x")
                Button("y") {}
            }
        }
    }
    private struct WithToggle: View {
        var body: some View { Toggle("t", isOn: .constant(true)) }
    }
    private struct WithField: View {
        var body: some View { TextField("f", text: .constant("")) }
    }

    @Test func ruleSeesAControl() {
        #expect(Self.controls(in: WithButton()) == ["Button"])
        #expect(Self.controls(in: WithToggle()) == ["Toggle"])
        #expect(Self.controls(in: WithField()) == ["TextField"])
    }

    @Test(arguments: [SidebarPage.review, .timeline, .gateway])
    func wordsArePresent(page: SidebarPage) {
        let content = ComingSoonPage.content(for: page)
        #expect(!content.will.isEmpty)
        #expect(!content.instead.isEmpty)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func review(scheme: ColorScheme) throws {
        try ShellRenderTests.render(
            ComingSoonPage(page: .review), name: "comingsoon-review", scheme: scheme,
            width: 1040, height: 500)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func timeline(scheme: ColorScheme) throws {
        try ShellRenderTests.render(
            ComingSoonPage(page: .timeline), name: "comingsoon-timeline", scheme: scheme,
            width: 1040, height: 500)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func gateway(scheme: ColorScheme) throws {
        try ShellRenderTests.render(
            ComingSoonPage(page: .gateway), name: "comingsoon-gateway", scheme: scheme,
            width: 1040, height: 500)
    }
}
