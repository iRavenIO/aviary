import AviaryKit
import Foundation
import Testing

@testable import aviary

/// `aviary run --image-tag` and the completion of golden image tags and ids.
@Suite(.serialized) struct ImageTagFlagTests {
    private func parsed(_ words: [String]) throws -> RunCommand {
        try #require(try AviaryCommand.parseAsRoot(["run"] + words) as? RunCommand)
    }

    @Test func aGoodTagReachesTheRequestAndNilWhenNotGiven() throws {
        let world = try RunWorld()
        let run = try parsed(["--image-tag", "py3.11"])
        #expect(run.refusal() == nil)
        let request = run.makeRequest(context: world.context, services: world.services())
        #expect(request.imageTag?.rawValue == "py3.11")
        #expect(
            try parsed([]).makeRequest(context: world.context, services: world.services())
                .imageTag == nil)
    }

    /// Negative: a tag the rule refuses is refused before any call, and is shown cleaned.
    @Test func aBadTagIsRefused() throws {
        for value in [
            "", "Py", "a b", "a/b", "a..b", "x\u{1B}y", String(repeating: "a", count: 33),
        ] {
            let refusal = try #require(
                try parsed(value.isEmpty ? ["--image-tag", ""] : ["--image-tag=" + value])
                    .refusal(), "\(value)")
            #expect(refusal.hasPrefix("--image-tag is not valid"))
            #expect(!refusal.contains("\u{1B}"))
        }
    }

    // MARK: Completion

    @Test func runImageTagsComeFromTheDaemon() async throws {
        let world = try RunWorld()
        world.daemon.golden.withLock {
            $0.images = [
                GoldenFixtures.image(GoldenFixtures.first, tag: "py311", version: "v0.0.1"),
                GoldenFixtures.image(GoldenFixtures.second, tag: nil, version: "v0.1.0"),
            ]
        }
        let status = await AviaryCLI.run(
            arguments: CompletionCommandTests.call(["run"], argument: "--image-tag"),
            context: world.context,
            completion: .daemon(world.launcher(), context: world.context, answerWait: 60))
        #expect(status == ExitStatus.valid)
        #expect(world.stdout.contains("py311"))
        #expect(!world.stdout.contains("cimg_"))
        #expect(world.stderr.isEmpty)
        #expect(world.daemon.golden.withLock { $0.listed.first?.projectRoot } == world.project)
    }

    @Test func goldenDeleteCompletesIdsAndEditTagsAndIds() async throws {
        let world = try RunWorld()
        world.daemon.golden.withLock {
            $0.images = [
                GoldenFixtures.image(GoldenFixtures.first, tag: "web", version: "v0.0.1")
            ]
        }
        let source = CompletionSource.daemon(
            world.launcher(), context: world.context, answerWait: 60)
        _ = await AviaryCLI.run(
            arguments: CompletionCommandTests.call(["image", "golden", "delete"]),
            context: world.context, completion: source)
        #expect(world.stdout.contains(GoldenFixtures.first.rawValue))
        #expect(!world.stdout.contains("web"))
        _ = await AviaryCLI.run(
            arguments: CompletionCommandTests.call(["image", "golden", "edit"]),
            context: world.context, completion: source)
        #expect(world.stdout.contains("web"))
    }

    /// Negative: hostile values never reach the shell.
    @Test func hostileTagsAndIdsAreDropped() async throws {
        let hostile = ["\u{1B}[31mred", "$(id)", "-rf", "a b", "good"]
        let world = try RunWorld()
        let source = CompletionSource(
            runIds: { [] }, buildIds: { [] }, imageTags: { hostile }, goldenImageIds: { hostile })
        for words in [["run"], ["image", "golden", "edit"], ["image", "golden", "tag"]] {
            let argument = words == ["run"] ? "--image-tag" : "positional@0"
            let status = await AviaryCLI.run(
                arguments: CompletionCommandTests.call(words, argument: argument),
                context: world.context, completion: source)
            #expect(status == ExitStatus.valid)
        }
        #expect(world.stdout.contains("good"))
        for bad in ["\u{1B}", "$(", "-rf", "a b"] {
            #expect(!world.stdout.contains(bad))
        }
    }

    /// Negative: no daemon gives no tag and no error.
    @Test func noDaemonGivesNoTags() async throws {
        let world = try RunWorld()
        let status = await AviaryCLI.run(
            arguments: CompletionCommandTests.call(["run"], argument: "--image-tag"),
            context: world.context,
            completion: .daemon(world.launcher(reachable: false), context: world.context))
        #expect(status == ExitStatus.valid)
        #expect(world.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        #expect(world.stderr.isEmpty)
    }
}
