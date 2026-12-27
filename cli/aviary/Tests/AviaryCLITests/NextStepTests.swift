import Foundation
import Testing

@testable import aviary

/// A hint is found by the start of its sentence. A sentence that is reworded without its entry
/// in `NextStep` would lose the hint and nobody would see it.
struct NextStepTests {
    @Test func everySentenceWithAStepIsStillWritten() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        var code = ""
        for folder in ["cli/aviary", "shared/AviaryKit/Sources", "daemon/aviaryd/Daemon"] {
            let files = try #require(
                FileManager.default.enumerator(
                    at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil))
            for case let file as URL in files
            where file.pathExtension == "swift" && !file.path.contains("/Tests/")
                && file.lastPathComponent != "Lines.swift"
            {
                code += try String(contentsOf: file, encoding: .utf8)
            }
        }
        #expect(NextStep.sentences.count > 15)
        for sentence in NextStep.sentences {
            // The daemon's reason follows the colon; each half is written on its own.
            for part in sentence.components(separatedBy: ": ") {
                #expect(code.contains(part), "\(part)")
            }
        }
    }
}
