import Foundation

// The `aviary` command. Most commands ask aviaryd over XPC; the rest read local files.
let status = await AviaryCLI.run(
    arguments: Array(CommandLine.arguments.dropFirst()), context: .live())
exit(status)
