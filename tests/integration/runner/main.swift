// aviary-integration runs the VM scenarios of plan task 20 (rulings R2 and R3). Every scenario
// that boots a VM refuses to start unless AVIARY_ALLOW_VM=1 is set. `--list`, `--dry-run` and
// `--self-test` boot nothing.
import Foundation

let status = await RunnerCommand.main(
    Array(CommandLine.arguments.dropFirst()), environment: ProcessInfo.processInfo.environment,
    home: FileManager.default.homeDirectoryForCurrentUser)
exit(status)
