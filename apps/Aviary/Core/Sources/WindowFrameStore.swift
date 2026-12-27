import Foundation

/// The size and place of the main window, kept by the app itself: its restoring by the system
/// is off, so that the window never opens by itself at launch.
public struct WindowFrameStore {
    static let key = "mainWindowFrame"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public func save(_ frame: CGRect) {
        defaults.set(
            [frame.minX, frame.minY, frame.width, frame.height].map(Double.init),
            forKey: Self.key)
    }

    /// The saved frame, moved and cut to lie on one of the screens: the one it overlaps most,
    /// else the first. Nil when none was saved or there is no screen.
    public func frame(screens: [CGRect]) -> CGRect? {
        guard let v = defaults.array(forKey: Self.key) as? [Double], v.count == 4,
            v[2] > 0, v[3] > 0, let first = screens.first
        else { return nil }
        let saved = CGRect(x: v[0], y: v[1], width: v[2], height: v[3])
        func shared(_ screen: CGRect) -> CGFloat {
            let both = screen.intersection(saved)
            return both.isNull ? 0 : both.width * both.height
        }
        var screen = first
        for other in screens where shared(other) > shared(screen) { screen = other }
        let width = min(saved.width, screen.width)
        let height = min(saved.height, screen.height)
        return CGRect(
            x: min(max(saved.minX, screen.minX), screen.maxX - width),
            y: min(max(saved.minY, screen.minY), screen.maxY - height),
            width: width, height: height)
    }
}
