import AviaryKit
import Foundation

/// `vm.freeSpaceStartGB` is not below `vm.freeSpacePauseGB`. A run
/// that starts below the mark that pauses running VMs would be paused at once.
///
/// A mark the file leaves out counts at its built-in value (5 and 2), so a file that raises only
/// the pause mark above 5 is refused too.
enum FreeSpaceChecks {
    static let defaultStartGB = 5
    static let defaultPauseGB = 2

    static func check(_ file: MeaningFile) -> [Diagnostic] {
        guard let vm = file.root["vm"], vm.entries != nil else { return [] }
        let start = vm["freeSpaceStartGB"]
        let pause = vm["freeSpacePauseGB"]
        guard start?.int != nil || pause?.int != nil else { return [] }
        let startGB = start?.int ?? defaultStartGB
        let pauseGB = pause?.int ?? defaultPauseGB
        guard startGB < pauseGB else { return [] }
        let key = start?.int != nil ? "freeSpaceStartGB" : "freeSpacePauseGB"
        guard let node = start?.int != nil ? start : pause else { return [] }
        let path = KeyPath(keys: "vm", key)
        return [
            MeaningDiagnostic.make(
                at: node.mark, path: path,
                problem: "vm.freeSpaceStartGB (\(startGB)) is below vm.freeSpacePauseGB "
                    + "(\(pauseGB))",
                hint: "set vm.freeSpaceStartGB to \(pauseGB) or more, or lower "
                    + "vm.freeSpacePauseGB")
        ]
    }
}
