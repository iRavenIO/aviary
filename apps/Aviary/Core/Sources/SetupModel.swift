import AviaryKit
import Foundation
import Observation

/// The four steps of the Setup window (plan M6b, ruling P6).
public enum SetupStepID: String, Sendable, CaseIterable, Equatable {
    case service
    case baseImage
    case credential
    case command
}

/// What completes a step.
public enum SetupAction: Sendable, Equatable {
    /// Nothing to do but wait; the text of the step says so.
    case none
    /// Open the Images page.
    case openImages
    /// Open Settings, where the Credentials section is.
    case openCredentials
    /// A shell command to copy and run.
    case command(String)
}

/// One row of the window: a state mark, one sentence and the action.
public struct SetupStep: Sendable, Equatable, Identifiable {
    public var id: SetupStepID
    public var title: String
    public var done: Bool
    public var sentence: String
    public var action: SetupAction
    /// True when the step could not be checked (a failed call). It is not done, and it does not
    /// open Setup by itself at launch.
    public var couldNotCheck = false
}

/// The steps a new Mac needs before the first run (ruling P6). `steps(...)` is pure over its
/// inputs. The model reads the app model for the service and the base image, asks the daemon
/// for the credentials, and looks at the command link on disk. Every path comes in through the
/// initialiser, so tests use a temporary folder.
@MainActor @Observable
public final class SetupModel {
    /// The slot a run needs (ruling P2).
    nonisolated public static let credentialSlot = CredentialChoice.slot

    /// Whether `~/.local/bin/aviary` resolves to the wrapper, from the last `refresh`.
    public private(set) var commandLinked = false
    /// The slots from the last good `refresh`; nil before one.
    public private(set) var credentials: [CredentialSummary]?
    /// True when the last credential call failed.
    public private(set) var credentialCheckFailed = false
    /// Set once the launch decision was taken, so Setup opens by itself at most once per launch.
    public var launchHandled = false

    /// The UserDefaults key of the "Do not show at launch" choice. A Bool, not a secret.
    nonisolated public static let hideAtLaunchKey = "aviary.setup.hideAtLaunch"

    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private let client: (any CredentialsClient)?
    @ObservationIgnored private let wrapper: URL?
    @ObservationIgnored private let link: URL

    /// - Parameters:
    ///   - app: the model that knows the service and the images.
    ///   - client: the credential calls, or nil when the app has no daemon to ask.
    ///   - wrapper: the wrapper script's path, or nil when the roots were refused.
    ///   - link: the place of the command link, `~/.local/bin/aviary`.
    public init(app: AppModel, client: (any CredentialsClient)?, wrapper: URL?, link: URL) {
        self.app = app
        self.client = client
        self.wrapper = wrapper
        self.link = link
    }

    /// The steps now.
    public var steps: [SetupStep] {
        Self.steps(
            service: app.service, baseImage: app.baseImage, credentials: credentials,
            commandLinked: commandLinked, commandText: linkCommand,
            credentialCheckFailed: credentialCheckFailed)
    }

    /// Whether every step is done.
    public var allDone: Bool { steps.allSatisfy(\.done) }

    /// The command that links the wrapper, or nil when there is no wrapper.
    public var linkCommand: String? {
        guard let wrapper else { return nil }
        return Self.linkCommand(wrapper: wrapper.path, link: link.path)
    }

    /// Asks the daemon for the slots and looks at the link.
    public func refresh() async {
        commandLinked = Self.resolves(link: link, to: wrapper)
        guard let client, app.service.isRunning else { return }
        do {
            credentials = try await client.listCredentials()
            credentialCheckFailed = false
        } catch {
            credentialCheckFailed = true
        }
    }

    /// Whether Setup opens by itself at launch. The command step alone never opens it, and a step
    /// that could not be checked does not either. Never when the person chose not to see it, and
    /// never a second time in the same launch.
    nonisolated public static func shouldOpenAtLaunch(
        steps: [SetupStep], hideAtLaunch: Bool, alreadyHandled: Bool
    ) -> Bool {
        guard !hideAtLaunch, !alreadyHandled else { return false }
        return steps.contains { $0.id != .command && !$0.done && !$0.couldNotCheck }
    }

    // MARK: Pure parts

    /// The four rows for the given inputs.
    nonisolated public static func steps(
        service: ServiceState, baseImage: ImageSummary?, credentials: [CredentialSummary]?,
        commandLinked: Bool, commandText: String?, credentialCheckFailed: Bool = false
    ) -> [SetupStep] {
        let serviceDone = service.isRunning
        let serviceSentence: String
        switch service {
        case .running: serviceSentence = "The Aviary service answers."
        case .starting: serviceSentence = "The Aviary service is starting. Wait a moment."
        case .building: serviceSentence = "The service is out while the base image builds."
        case .unreachable(let why): serviceSentence = "The service does not answer: \(why)"
        }

        let imageDone: Bool
        switch baseImage?.status {
        case .ready, .outdated, .inUse: imageDone = true
        case .building, .buildFailed, .missing, nil: imageDone = false
        }
        let imageSentence: String
        switch baseImage?.status {
        case .ready, .outdated, .inUse: imageSentence = "A base image exists."
        case .building: imageSentence = "The base image is building."
        case .buildFailed: imageSentence = "The last base image build failed. Build it again."
        case .missing, nil: imageSentence = "No base image yet. Build one on the Images page."
        }

        let stored = credentials?.contains { $0.slot == credentialSlot && $0.hasSecret } ?? false
        let unchecked = !stored && credentialCheckFailed
        let credentialSentence =
            stored
            ? "A credential is stored in the slot \(credentialSlot)."
            : unchecked
                ? "Could not check the credentials. The service did not answer the question."
                : "Store a Claude token or an API key in the slot \(credentialSlot), in Settings."

        let commandSentence =
            commandLinked
            ? "The command aviary is on your PATH folder ~/.local/bin."
            : commandText == nil
                ? "The command wrapper is not available."
                : "Run this in a terminal to put aviary in ~/.local/bin."

        return [
            SetupStep(
                id: .service, title: "Service", done: serviceDone, sentence: serviceSentence,
                action: .none),
            SetupStep(
                id: .baseImage, title: "Base image", done: imageDone, sentence: imageSentence,
                action: imageDone ? .none : .openImages),
            SetupStep(
                id: .credential, title: "Credential", done: stored, sentence: credentialSentence,
                action: stored ? .none : .openCredentials, couldNotCheck: unchecked),
            SetupStep(
                id: .command, title: "Command", done: commandLinked, sentence: commandSentence,
                action: commandLinked || commandText == nil ? .none : .command(commandText ?? "")),
        ]
    }

    /// `mkdir -p <dir> && ln -sf <wrapper> <link>`, each path quoted for `sh`. The home folder
    /// is kept as `~` when the link is inside it, so the sentence reads the same on any Mac.
    nonisolated public static func linkCommand(wrapper: String, link: String) -> String {
        let dir = (link as NSString).deletingLastPathComponent
        return "mkdir -p \(CommandWrapper.quoted(dir)) && ln -sf "
            + "\(CommandWrapper.quoted(wrapper)) \(CommandWrapper.quoted(link))"
    }

    /// Whether `link` is a symbolic link whose target is the wrapper. A copy or another target
    /// does not count.
    nonisolated public static func resolves(link: URL, to wrapper: URL?) -> Bool {
        guard let wrapper else { return false }
        let fm = FileManager.default
        guard let target = try? fm.destinationOfSymbolicLink(atPath: link.path) else {
            return false
        }
        let absolute =
            target.hasPrefix("/")
            ? URL(fileURLWithPath: target)
            : link.deletingLastPathComponent().appendingPathComponent(target)
        return absolute.resolvingSymlinksInPath().path
            == wrapper.resolvingSymlinksInPath().path
    }
}
