import Foundation

/// A temporary home folder holding a copy of the valid loader fixture as `~/.aviary`, with the
/// two project folders the fixture records. No test that uses it reads or writes the real
/// `~/.aviary`. The CLI tests call it `CLISandbox` and add a way to run the command in it.
public struct ConfigSandbox: Sendable {
    public static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    public static let fixtureFolder = repositoryRoot.appendingPathComponent(
        "tests/fixtures/config/loader")
    /// The home folder the fixtures were written for.
    public static let fixtureHome = "/Users/test"

    public static let webAppID = "web-app-91c2e0"
    public static let apiID = "api-5b7e10"

    /// The sandbox folder.
    public let folder: String

    public var home: String { folder + "/home" }
    public var root: String { home + "/.aviary" }
    public var globalPath: String { root + "/config.yaml" }
    public var webAppPath: String { root + "/projects/\(Self.webAppID)/config.yaml" }
    public var apiPath: String { root + "/projects/\(Self.apiID)/config.yaml" }
    public var webAppFolder: String { home + "/Projects/web-app" }
    public var temporary: String { folder + "/tmp" }

    /// A new sandbox with the valid root.
    public init() throws {
        folder =
            FileManager.default.temporaryDirectory.path + "/aviary-cli-tests-"
            + UUID().uuidString.lowercased()
        for path in [temporary, webAppFolder, home + "/Projects/api"] {
            try FileManager.default.createDirectory(
                atPath: path, withIntermediateDirectories: true)
        }
        try write(Self.fixture("valid/config.yaml"), to: globalPath)
        try write(Self.fixture("valid/projects/\(Self.webAppID)/config.yaml"), to: webAppPath)
        try write(Self.fixture("valid/projects/\(Self.apiID)/config.yaml"), to: apiPath)
    }

    /// Removes the sandbox.
    public func remove() {
        try? FileManager.default.removeItem(atPath: folder)
    }

    /// The text of the fixture `name` below `tests/fixtures/config/loader`.
    public static func fixture(_ name: String) throws -> String {
        try String(contentsOf: fixtureFolder.appendingPathComponent(name), encoding: .utf8)
    }

    /// The `.expected` text of a fixture, without its final line break, with `~` meaning this
    /// sandbox's home.
    public static func expected(_ name: String) throws -> String {
        var text = try fixture(name + ".expected")
        while text.hasSuffix("\n") { text.removeLast() }
        return text
    }

    /// Writes `text` to `path`, its project paths moved into this sandbox's home.
    public func write(_ text: String, to path: String) throws {
        let moved = text.replacingOccurrences(
            of: Self.fixtureHome + "/Projects/", with: home + "/Projects/")
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
        try moved.write(toFile: path, atomically: false, encoding: .utf8)
    }

    public func read(_ path: String) throws -> String {
        try String(contentsOfFile: path, encoding: .utf8)
    }
}

/// A `ConfigSandbox` with a data folder and an app `Contents` folder that holds the agent
/// definition and a stand-in guest binary, all temporary. The aviaryd tests and the tests of
/// `aviary image build` share it.
public struct AppSandbox: Sendable {
    public let sandbox: ConfigSandbox
    public let dataRoot: String
    public let contents: URL

    public static let agentFile = ConfigSandbox.repositoryRoot.appendingPathComponent(
        "apps/Aviary/Resources/agents/claude-code.json")

    public init() throws {
        sandbox = try ConfigSandbox()
        dataRoot = sandbox.folder + "/data"
        contents = URL(fileURLWithPath: sandbox.folder + "/App.app/Contents", isDirectory: true)
        let agents = contents.appendingPathComponent("Resources/agents")
        let guest = contents.appendingPathComponent("Resources/guest")
        for folder in [agents, guest] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try FileManager.default.copyItem(
            at: Self.agentFile, to: agents.appendingPathComponent("claude-code.json"))
        try Data("guest".utf8).write(to: guest.appendingPathComponent("aviary-guest-linux-arm64"))
    }

    public func remove() { sandbox.remove() }
}

/// The products folder of this test build, where `swift build` puts aviaryd.
public enum BuiltProducts {
    /// A product that the build did not make.
    public struct Missing: Error, CustomStringConvertible {
        public let description: String
    }

    public static var folder: URL {
        if let bundle = Bundle.allBundles.first(where: { $0.bundlePath.hasSuffix(".xctest") }) {
            return bundle.bundleURL.deletingLastPathComponent()
        }
        return ConfigSandbox.repositoryRoot.appendingPathComponent(
            ".build/debug", isDirectory: true)
    }

    /// aviaryd, which `swift test` builds with every other product of the package.
    public static func aviaryd() throws -> URL {
        let url = folder.appendingPathComponent("aviaryd")
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            throw Missing(
                description:
                    "aviaryd is missing at \(url.path); run: swift build --product aviaryd")
        }
        return url
    }
}
