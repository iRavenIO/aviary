import SwiftUI

/// App entry point (spec 4.5, 5.1, 5.17): the main window and the menu bar extra. M0 draws
/// static pages only; nothing here talks to the daemon or touches `~/.aviary`.
@main
struct AviaryApp: App {
    var body: some Scene {
        WindowGroup {
            RootView()
        }
        .defaultSize(width: 1280, height: 800)
        .windowResizability(.contentMinSize)
        .windowStyle(.hiddenTitleBar)

        MenuBarExtra {
            MenuBarPopover()
        } label: {
            // Template image of the 2 x 2 grid (spec 4.7), a vector asset.
            Image("MenuBarIcon")
        }
        .menuBarExtraStyle(.window)
    }
}
