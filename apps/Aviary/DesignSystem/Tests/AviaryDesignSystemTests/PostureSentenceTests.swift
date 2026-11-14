import Testing

@testable import AviaryDesignSystem

@Suite struct PostureSentenceTests {
    private let strict = ProfileDimensions(
        files: .isolated, network: .allowlist, guestUser: .agent, changes: .manual)
    private let openNet = ProfileDimensions(
        files: .isolated, network: .open, guestUser: .agent, changes: .manual)
    private let fullAccess = ProfileDimensions(
        files: .direct, network: .open, guestUser: .root, changes: .notApplicable)

    @Test func strictMatchesSpecExample() {
        #expect(
            PostureSentence.make(strict, project: "my-project", allowedDestinations: 6)
                == "The agent works on a copy of my-project, reaches 6 allowed destinations and runs unprivileged. Changes wait for your review."
        )
    }

    @Test func fullAccessMatchesSpecExample() {
        #expect(
            PostureSentence.make(fullAccess, project: "my-project")
                == "The agent writes my-project directly, can reach any public host and runs as root in the VM. All traffic is recorded; events reported from inside the VM may have been altered."
        )
    }

    @Test func openNetwork() {
        #expect(
            PostureSentence.make(openNet, project: "my-project")
                == "The agent works on a copy of my-project, can reach any public host and runs unprivileged. Changes wait for your review. All traffic is recorded."
        )
    }

    @Test func directProfile() {
        let direct = ProfileDimensions(
            files: .direct, network: .open, guestUser: .agent, changes: .notApplicable)
        #expect(
            PostureSentence.make(direct, project: "p")
                == "The agent writes p directly, can reach any public host and runs unprivileged. All traffic is recorded."
        )
    }

    @Test func oneDestinationAndDeclaredUser() {
        let dims = ProfileDimensions(
            files: .isolated, network: .allowlist, guestUser: .declared, changes: .automatic)
        #expect(
            PostureSentence.make(
                dims, project: "p", allowedDestinations: 1,
                declaredUser: DeclaredGuestUser(name: "builder", hasSudo: false))
                == "The agent works on a copy of p, reaches 1 allowed destination and runs as builder. Changes are applied automatically."
        )
    }

    @Test func noSentenceSaysSecureOrUsesALongDash() {
        let all: [ProfileDimensions] = [strict, openNet, fullAccess]
        for dims in all {
            let text = PostureSentence.make(dims, project: "p", allowedDestinations: 2)
            #expect(!text.contains("Secure") && !text.contains("secure"))
            #expect(!text.contains("\u{2014}") && !text.contains("\u{2013}"))
        }
    }
}

@Suite struct PostureComponentTextTests {
    @Test func coverageLineMatchesSpecExample() {
        let counts = CoverageCounts(
            connections: 214, inspected: 198, metadataOnly: 14, blocked: 2,
            droppedIPv6Packets: 3)
        #expect(
            CoverageText.line(counts)
                == "214 connections · 198 inspected · 14 metadata only · 2 blocked · 3 IPv6 packets dropped"
        )
        #expect(
            CoverageText.segment(
                .dropped,
                CoverageCounts(
                    connections: 1, inspected: 0, metadataOnly: 0, blocked: 0,
                    droppedIPv6Packets: 1)) == "1 IPv6 packet dropped")
    }

    @Test func imageStatusText() {
        #expect(ImageStatusText.label(.ready, version: "v4") == "Ready · v4")
        #expect(ImageStatusText.label(.buildFailed, version: nil) == "Build failed")
        #expect(ImageStatusText.countText(3) == "3 in use")
        #expect(
            ImageStatusText.spoken(.building, version: "v5", progress: 0.4, inUse: nil)
                == "Image building, version 5, 40 percent")
    }

    @Test func effectiveConfigOverrides() {
        let row = EffectiveConfigRow(
            keyPath: "network.mode", value: "open", origin: .project,
            overridden: [OverriddenValue(origin: .defaults, value: "allowlist")])
        #expect(EffectiveConfigText.overrideLines(row) == ["DEFAULT: allowlist"])
        #expect(
            EffectiveConfigText.spoken(row)
                == "network.mode: open. Value from Project. Overrides Default: allowlist.")
    }

    @Test func yamlLines() {
        let lines = YAMLLines.make(
            text: "a: 1\r\n\nb: 2\n", markers: [3: YAMLMarker(message: "bad", fix: "fix it")])
        #expect(lines.map(\.text) == ["a: 1", "", "b: 2"])
        #expect(lines.map(\.number) == [1, 2, 3])
        #expect(lines[2].marker?.message == "bad")
        #expect(YAMLLines.gutterDigits(lineCount: 99) == 2)
        #expect(YAMLLines.gutterDigits(lineCount: 100) == 3)
        #expect(YAMLLines.spoken(lines[2]) == "Line 3, error: bad. fix it: b: 2")
    }
}
