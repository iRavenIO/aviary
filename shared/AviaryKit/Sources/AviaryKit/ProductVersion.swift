import Foundation

/// The version a person reads: the one of the app that the program lies in.
public enum ProductVersion {
    public static let current = of(executable: Bundle.main.executableURL)

    /// A program that lies in no app, as in a test, has the version 0.0.0.
    static func of(executable: URL?) -> String {
        let none = "0.0.0"
        guard let executable else { return none }
        // Aviary.app/Contents/MacOS/aviaryd and Aviary.app/Contents/Helpers/aviary.
        let contents = executable.resolvingSymlinksInPath().deletingLastPathComponent()
            .deletingLastPathComponent()
        guard contents.lastPathComponent == "Contents",
            let data = try? Data(contentsOf: contents.appending(path: "Info.plist")),
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil)
                as? [String: Any],
            let version = plist["CFBundleShortVersionString"] as? String, !version.isEmpty
        else { return none }
        return version
    }
}
