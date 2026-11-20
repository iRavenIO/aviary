import AviaryConfig
import AviaryKit
import Foundation
import Testing

@testable import AviaryImages

/// The build-step format of plan task 3: how `image.packages.apt`, `image.steps` and
/// `image.verify` become `provisionStep` scripts.
@Suite struct StepFormatTests {
    static func image(
        apt: [String]? = nil, steps: [ConfigImage.StepsItem]? = nil, verify: [String]? = nil
    ) throws -> EffectiveImage {
        try EffectiveImage(
            ConfigImage(
                packages: apt.map { ConfigImage.Packages(apt: $0) }, steps: steps,
                verify: verify))
    }

    @Test func theFormatStartsAtOne() {
        #expect(StepFormat.version == 1)
        #expect(StepFormat.defaultTimeoutSeconds == 1800)
    }

    @Test func aptPackagesBecomeOneFirstStep() throws {
        let plan = try StepFormat.plan(
            for: Self.image(
                apt: ["git", "curl=8.5.0-2ubuntu10"],
                steps: [ConfigImage.StepsItem(name: "a", run: "echo a")]))
        #expect(plan.count == 2)
        #expect(plan[0].index == 1)
        #expect(plan[0].name == "image.packages.apt")
        #expect(plan[0].source == .aptPackages)
        #expect(plan[0].timeoutSeconds == 1800)
        #expect(
            plan[0].script == """
                export DEBIAN_FRONTEND=noninteractive
                apt-get update
                apt-get install -y --no-install-recommends 'git' 'curl=8.5.0-2ubuntu10'

                """)
        #expect(plan[1].index == 2)
    }

    @Test func noAptPackagesMeansNoAptStep() throws {
        let plan = try StepFormat.plan(
            for: Self.image(apt: [], steps: [ConfigImage.StepsItem(name: "a", run: "echo a")]))
        #expect(plan.map(\.name) == ["a"])
        #expect(plan[0].index == 1)
        #expect(try StepFormat.plan(for: Self.image()).isEmpty)
    }

    @Test func stepsKeepTheirNameScriptOrderAndTimeout() throws {
        let plan = try StepFormat.plan(
            for: Self.image(
                steps: [
                    ConfigImage.StepsItem(name: "second", run: "echo 2\necho 3", timeout: "2h"),
                    ConfigImage.StepsItem(name: "first", run: "echo 1"),
                    ConfigImage.StepsItem(name: "third", run: "true", timeout: "90s"),
                ]))
        #expect(plan.map(\.name) == ["second", "first", "third"])
        #expect(plan.map(\.index) == [1, 2, 3])
        #expect(plan.map(\.script) == ["echo 2\necho 3", "echo 1", "true"])
        #expect(plan.map(\.timeoutSeconds) == [7200, 1800, 90])
        #expect(plan.allSatisfy { $0.source == .step })
    }

    @Test func verifyCommandsComeLastWithTheirOwnNumbers() throws {
        let plan = try StepFormat.plan(
            for: Self.image(
                apt: ["git"], steps: [ConfigImage.StepsItem(name: "a", run: "echo a")],
                verify: ["git --version", "test -x /usr/bin/git"]))
        #expect(plan.map(\.index) == [1, 2, 3, 4])
        #expect(plan.map(\.source) == [.aptPackages, .step, .verify, .verify])
        #expect(plan[2].name == "image.verify[0]")
        #expect(plan[3].name == "image.verify[1]")
        #expect(plan[3].script == "test -x /usr/bin/git")
        #expect(plan[3].timeoutSeconds == 1800)
    }

    @Test func packageNamesAreQuotedForTheShell() {
        #expect(StepFormat.shellQuoted("a'b") == #"'a'\''b'"#)
        #expect(StepFormat.aptScript(["x=1'$(id)"]).contains(#"'x=1'\''$(id)'"#))
    }

    @Test func sectionsFormatOneCannotBuildAreRefused() throws {
        let sections: [ConfigImage] = [
            ConfigImage(packages: ConfigImage.Packages(brew: ["wget"])),
            ConfigImage(runtimes: ["node": "22.11.0"]),
            ConfigImage(tools: [ConfigImage.ToolsItem(install: "x", name: "x", sha256: "", url: "")]
            ),
            ConfigImage(users: [ConfigImage.UsersItem(name: "dev", uid: 1001)]),
            ConfigImage(env: ["A": "1"]),
            ConfigImage(files: [ConfigImage.FilesItem(from: "/a", mode: "0644", to: "/b")]),
        ]
        for section in sections {
            let image = try EffectiveImage(section)
            #expect(throws: AviaryError.self) { try StepFormat.plan(for: image) }
        }
    }

    @Test func timeoutsAreReadInSecondsMinutesAndHours() throws {
        #expect(try StepFormat.timeoutSeconds(nil) == 1800)
        #expect(try StepFormat.timeoutSeconds("45s") == 45)
        #expect(try StepFormat.timeoutSeconds("45m") == 2700)
        #expect(try StepFormat.timeoutSeconds("2h") == 7200)
        for bad in ["", "m", "0m", "05m", "1d", "1 m", "-1m", "1.5h", "99999999999999999h"] {
            #expect(throws: AviaryError.self, "\(bad)") { try StepFormat.timeoutSeconds(bad) }
        }
    }

    @Test func aStepWithoutNameOrRunIsRefused() {
        #expect(throws: AviaryError.self) {
            try EffectiveImage(ConfigImage(steps: [ConfigImage.StepsItem(run: "true")]))
        }
        #expect(throws: AviaryError.self) {
            try EffectiveImage(ConfigImage(steps: [ConfigImage.StepsItem(name: "a")]))
        }
    }
}
