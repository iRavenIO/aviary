import AviaryKit
import Foundation

/// One numbered build step as the host sends it in `provisionStep` (spec 8.4 step 5, 14.3).
public struct ProvisionStepPlan: Sendable, Equatable {
    /// What the step comes from.
    public enum Source: String, Sendable, Equatable {
        /// `image.packages.apt`.
        case aptPackages
        /// One entry of `image.steps`.
        case step
        /// One command of `image.verify` (spec 8.4 step 6).
        case verify
    }

    /// The step's number in the build, counted from 1.
    public var index: Int
    /// The name shown in the build log and stored as `failedStep`.
    public var name: String
    /// The script the guest runs as root.
    public var script: String
    /// The step's timeout in seconds.
    public var timeoutSeconds: Int
    public var source: Source

    public init(index: Int, name: String, script: String, timeoutSeconds: Int, source: Source) {
        self.index = index
        self.name = name
        self.script = script
        self.timeoutSeconds = timeoutSeconds
        self.source = source
    }
}

/// The build-step format: how the image section becomes `provisionStep` scripts. Its version
/// is part of the image key, so a change to what a script contains rebuilds every image.
///
/// Version 1:
/// - The guest runs each script with `/bin/bash -euo pipefail` as root in `/root` (plan task
///   15). A script is the body only; it has no `#!` line.
/// - `image.packages.apt`, when not empty, is one step named `image.packages.apt`, first. Its
///   script refreshes the package lists and installs every package in one `apt-get install`.
/// - Each entry of `image.steps` is one step with its own name, its `run` text as the script,
///   unchanged, and its timeout.
/// - Each command of `image.verify` is one step named `image.verify[<n>]` (counted from 0), after
///   every provisioning step, with the command as the script.
/// - Every step without a timeout gets 30 minutes (spec 8.4 step 5).
/// - Steps are numbered from 1 in the order above.
///
/// Increase `version` whenever any of this changes.
public enum StepFormat {
    /// The current build-step format version.
    public static let version = 1

    /// The default timeout of a step: 30 minutes (spec 8.4 step 5).
    public static let defaultTimeoutSeconds = 30 * 60

    /// The name of the package step.
    public static let aptStepName = "image.packages.apt"

    /// The flags of `apt-get install`.
    // Spec is silent on the apt flags. `-y` answers yes, since no one can answer in a build.
    // `--no-install-recommends` installs what was asked for and its dependencies only, so the
    // image holds what the project file names. DEBIAN_FRONTEND=noninteractive stops debconf
    // from asking questions.
    public static let aptInstallFlags = ["-y", "--no-install-recommends"]

    /// Every step of a build of `image`: the provisioning steps, then the verify steps.
    ///
    /// Throws `configInvalid` when the image uses a typed section that format 1 cannot build
    /// (`image.packages.brew`, `runtimes`, `tools`, `users`, `env`, `files`). The v1 scope gate
    /// refuses those before a build; this keeps one that slipped past from being ignored.
    public static func plan(for image: EffectiveImage) throws(AviaryError)
        -> [ProvisionStepPlan]
    {
        let provisioning = try provisionSteps(for: image)
        return provisioning + verifySteps(for: image, firstIndex: provisioning.count + 1)
    }

    /// The provisioning steps of spec 8.4 step 5 for `image`, numbered from `firstIndex`.
    public static func provisionSteps(for image: EffectiveImage, firstIndex: Int = 1)
        throws(AviaryError) -> [ProvisionStepPlan]
    {
        try refuseUnbuiltSections(image)
        var out: [ProvisionStepPlan] = []
        var index = firstIndex
        if !image.aptPackages.isEmpty {
            out.append(
                ProvisionStepPlan(
                    index: index, name: aptStepName, script: aptScript(image.aptPackages),
                    timeoutSeconds: defaultTimeoutSeconds, source: .aptPackages))
            index += 1
        }
        for step in image.steps {
            out.append(
                ProvisionStepPlan(
                    index: index, name: step.name, script: step.run,
                    timeoutSeconds: step.timeoutSeconds, source: .step))
            index += 1
        }
        return out
    }

    /// The `image.verify` steps of spec 8.4 step 6, numbered from `firstIndex`. The agent's own
    /// verify command and the guest check are added by the build driver.
    // Spec is silent on the timeout of a verify command; it gets the step default.
    public static func verifySteps(for image: EffectiveImage, firstIndex: Int)
        -> [ProvisionStepPlan]
    {
        image.verify.enumerated().map { offset, command in
            ProvisionStepPlan(
                index: firstIndex + offset, name: "image.verify[\(offset)]", script: command,
                timeoutSeconds: defaultTimeoutSeconds, source: .verify)
        }
    }

    /// The script that installs `packages` (each `name` or `name=version`).
    public static func aptScript(_ packages: [String]) -> String {
        let install =
            (["apt-get", "install"] + aptInstallFlags + packages.map(shellQuoted))
            .joined(separator: " ")
        return [
            "export DEBIAN_FRONTEND=noninteractive",
            "apt-get update",
            install,
        ].joined(separator: "\n") + "\n"
    }

    /// `text` in single quotes for a POSIX shell, with each `'` written as `'\''`.
    public static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// The seconds of a step timeout (`45m`, `2h`, `90s`; schema pattern
    /// `^[1-9][0-9]*(s|m|h)$`), or the default when `text` is nil. Throws `configInvalid` for
    /// any other text.
    public static func timeoutSeconds(_ text: String?, key: String = "timeout")
        throws(AviaryError) -> Int
    {
        guard let text else { return defaultTimeoutSeconds }
        let invalid = AviaryError(
            .configInvalid,
            message: "\(key) \"\(text)\" is not a duration; write one such as 45m or 2h.")
        guard let unit = text.last else { throw invalid }
        let multiplier: Int
        switch unit {
        case "s": multiplier = 1
        case "m": multiplier = 60
        case "h": multiplier = 3600
        default: throw invalid
        }
        let digits = text.dropLast()
        guard let count = Int(digits), count > 0, String(count) == digits else { throw invalid }
        let (seconds, overflow) = count.multipliedReportingOverflow(by: multiplier)
        // Spec is silent on an upper limit; the value must stay exact as a JSON number.
        guard !overflow, seconds <= 1 << 53 else {
            throw AviaryError(.configInvalid, message: "\(key) \"\(text)\" is too long.")
        }
        return seconds
    }

    private static func refuseUnbuiltSections(_ image: EffectiveImage) throws(AviaryError) {
        var used: [String] = []
        if !image.brewPackages.isEmpty { used.append("image.packages.brew") }
        if !image.runtimes.isEmpty { used.append("image.runtimes") }
        if !image.tools.isEmpty { used.append("image.tools") }
        if !image.users.isEmpty { used.append("image.users") }
        if !image.env.isEmpty { used.append("image.env") }
        if !image.files.isEmpty { used.append("image.files") }
        guard used.isEmpty else {
            throw AviaryError(
                .configInvalid,
                message: "Build step format \(version) cannot build "
                    + used.joined(separator: ", ")
                    + "; use image.packages.apt and image.steps instead.")
        }
    }
}
