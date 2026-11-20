// aviary-integration runs the VM scenarios. It refuses to start unless AVIARY_ALLOW_VM=1.
import Foundation

guard ProcessInfo.processInfo.environment["AVIARY_ALLOW_VM"] == "1" else {
    FileHandle.standardError.write(
        Data("aviary-integration: refusing to start; set AVIARY_ALLOW_VM=1 to boot VMs\n".utf8))
    exit(64)
}
FileHandle.standardError.write(Data("aviary-integration: no scenarios yet\n".utf8))
exit(2)
