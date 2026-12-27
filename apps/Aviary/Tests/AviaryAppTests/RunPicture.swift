import AppKit
import AviaryDesignSystem
import SwiftUI
import Testing

/// The pictures of a run's views, drawn in a real window on the ground of the app, so a field, a
/// scroll view and a card look as they do in the app. They go to `.build/render/`.
@MainActor enum RunPicture {
    static func write(
        _ view: some View, name: String, scheme: ColorScheme, size: CGSize, padding: CGFloat = 0
    ) throws {
        let whole = CGSize(width: size.width + 2 * padding, height: size.height + 2 * padding)
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: whole), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        let host = NSHostingView(
            rootView:
                view
                .frame(width: size.width, height: size.height, alignment: .top).clipped()
                .padding(padding)
                .background(Color.av.bgWindow)
                .environment(\.avStaticLayout, true)
                .environment(\.avLoadingDelay, 0)
                .environment(\.colorScheme, scheme))
        host.sizingOptions = []
        window.contentView = host
        window.setContentSize(whole)
        defer { window.contentView = nil }
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(png.count > 1000)
        let folder = ShellRenderTests.renderDirectory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try png.write(
            to: folder.appendingPathComponent(
                "\(name)-\(scheme == .dark ? "dark" : "light").png"))
    }

    /// A dialog as it lies over the app: its corners, its shadow and the ground around it.
    static func dialog(_ view: some View, size: CGSize) -> some View {
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.dialog, style: .continuous)
        return
            view
            .frame(width: size.width, height: size.height)
            .clipShape(shape)
            .background { shape.fill(Color.av.bgPopover).floatingShadow() }
            .padding(Tokens.Spacing.xxl)
    }
}
