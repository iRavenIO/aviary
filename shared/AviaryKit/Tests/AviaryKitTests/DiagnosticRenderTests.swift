import Foundation
import Testing

@testable import AviaryKit

/// Golden strings from spec 13.7 (spec.txt L5694-5699), with `~/.aviary/` in place of the
/// specification's old folder name (ADR 0001).
@Suite struct DiagnosticRenderTests {
    private static let home = "/Users/test"
    private static let projectFile = "/Users/test/.aviary/projects/web-app-91c2e0/config.yaml"

    @Test func goldenNotOneOf() {
        let diagnostic = Diagnostic(
            filePath: Self.projectFile,
            line: 31,
            column: 13,
            keyPath: "run.network.mode",
            problem: "\"deny\" is not one of allowlist, open",
            hint: "deny-by-default is \"allowlist\""
        )
        #expect(
            diagnostic.render(homeDirectory: Self.home)
                == """
                ~/.aviary/projects/web-app-91c2e0/config.yaml:31:13: error: \
                run.network.mode: "deny" is not one of allowlist, open
                  hint: deny-by-default is "allowlist"
                """
        )
    }

    @Test func goldenBothLines() {
        let diagnostic = Diagnostic(
            filePath: Self.projectFile,
            line: 9,
            column: 5,
            keyPath: "run.changes.apply",
            problem: "has no effect with run.filesystem.mode: direct",
            hint: "remove run.changes, or use filesystem mode isolated",
            relatedLine: 6,
            keyPathRole: .subject
        )
        #expect(
            diagnostic.render(homeDirectory: Self.home)
                == """
                ~/.aviary/projects/web-app-91c2e0/config.yaml:9:5: error: \
                run.changes.apply has no effect with run.filesystem.mode: direct (line 6)
                  hint: remove run.changes, or use filesystem mode isolated
                """
        )
    }

    @Test func renderIsExactlyTwoLinesWithAHint() {
        let diagnostic = Diagnostic(
            filePath: Self.projectFile,
            line: 1,
            column: 1,
            keyPath: "version",
            problem: "is missing",
            hint: "add version: 1",
            keyPathRole: .subject
        )
        let lines = diagnostic.render(homeDirectory: Self.home).split(
            separator: "\n",
            omittingEmptySubsequences: false
        )
        #expect(lines.count == 2)
        #expect(lines[1].hasPrefix("  hint: "))
    }

    @Test func noHintGivesOneLine() {
        let diagnostic = Diagnostic(
            filePath: "/etc/aviary.yaml",
            line: 2,
            column: 7,
            keyPath: "run.cpus",
            problem: "must be at least 1"
        )
        #expect(
            diagnostic.render(homeDirectory: Self.home)
                == "/etc/aviary.yaml:2:7: error: run.cpus: must be at least 1"
        )
    }

    @Test func warningAndEmptyKeyPath() {
        let diagnostic = Diagnostic(
            filePath: "/Users/test/.aviary/config.yaml",
            line: 3,
            column: 1,
            keyPath: "",
            problem: "tab characters are not allowed in YAML indentation",
            severity: .warning
        )
        #expect(
            diagnostic.render(homeDirectory: Self.home)
                == "~/.aviary/config.yaml:3:1: warning: "
                + "tab characters are not allowed in YAML indentation"
        )
    }

    @Test func homeFolderIsShownAsTilde() {
        #expect(
            Diagnostic.displayPath("/Users/test/a.yaml", homeDirectory: "/Users/test") == "~/a.yaml"
        )
        #expect(
            Diagnostic.displayPath("/Users/test/a.yaml", homeDirectory: "/Users/test/")
                == "~/a.yaml")
        #expect(Diagnostic.displayPath("/Users/test", homeDirectory: "/Users/test") == "~")
        #expect(
            Diagnostic.displayPath("/Users/tester/a.yaml", homeDirectory: "/Users/test")
                == "/Users/tester/a.yaml"
        )
        #expect(
            Diagnostic.displayPath("/opt/a.yaml", homeDirectory: "/Users/test") == "/opt/a.yaml")
        #expect(Diagnostic.displayPath("~/a.yaml", homeDirectory: "/Users/test") == "~/a.yaml")
        #expect(Diagnostic.displayPath("/a.yaml", homeDirectory: "/") == "/a.yaml")
    }

    @Test func defaultHomeIsTheUsersHome() {
        let diagnostic = Diagnostic(
            filePath: NSHomeDirectory() + "/.aviary/config.yaml",
            line: 1,
            column: 1,
            keyPath: "version",
            problem: "is missing",
            keyPathRole: .subject
        )
        #expect(diagnostic.render().hasPrefix("~/.aviary/config.yaml:1:1: error: "))
    }

    @Test func codableRoundTrip() throws {
        let diagnostic = Diagnostic(
            filePath: Self.projectFile,
            line: 9,
            column: 5,
            keyPath: "run.changes.apply",
            problem: "has no effect with run.filesystem.mode: direct",
            hint: "remove run.changes",
            relatedLine: 6,
            severity: .warning,
            keyPathRole: .subject
        )
        let decoded = try JSONDecoder().decode(
            Diagnostic.self,
            from: JSONEncoder().encode(diagnostic)
        )
        #expect(decoded == diagnostic)
    }
}
