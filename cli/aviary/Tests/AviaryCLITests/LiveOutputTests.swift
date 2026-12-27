import Foundation
import Testing

@testable import aviary

@Suite struct LiveOutputTests {
    @Test func everyByteArrivesAtAnOpenDescriptor() throws {
        let pipe = Pipe()
        let context = CLIContext.live(
            output: pipe.fileHandleForWriting.fileDescriptor,
            error: pipe.fileHandleForWriting.fileDescriptor)
        context.writeOutput("one\n")
        context.writeError("two\n")
        try pipe.fileHandleForWriting.close()
        #expect(try pipe.fileHandleForReading.readToEnd() == Data("one\ntwo\n".utf8))
    }

    /// An attach whose terminal is gone must still reach its own exit status.
    @Test func aGoneOutputIsIgnored() throws {
        let pipe = Pipe()
        let writeEnd = pipe.fileHandleForWriting.fileDescriptor
        #expect(fcntl(writeEnd, F_SETNOSIGPIPE, 1) == 0)
        try pipe.fileHandleForReading.close()
        let readOnly = open("/dev/null", O_RDONLY)
        defer { close(readOnly) }
        let context = CLIContext.live(output: writeEnd, error: readOnly)
        context.writeOutput("lost\n")
        context.printNote("lost too")
    }
}
