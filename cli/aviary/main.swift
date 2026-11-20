import Foundation

// The `aviary` command (spec 14.2). In M0 it calls the AviaryConfig library directly; M2 moves
// the calls behind XPC to aviaryd.
let status = await AviaryCLI.run(
    arguments: Array(CommandLine.arguments.dropFirst()), context: .live())
exit(status)
