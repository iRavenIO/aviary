// Starts av-remote under remote.sb with one socket and one folder.

import AviaryGateway
import AviaryKit
import Darwin
import Foundation

public struct RemoteHelper: Sendable {
    public let connection: RemoteConnection
    public let process: HelperProcess

    /// `folder` is the only place where the helper reads and writes files: empty at the start and the daemon's alone.
    /// `relayPort` is the port of a relay on this Mac, when the person's place has one; no other port of this Mac
    /// can be reached. `live` and `resources` are for a helper that holds the line of a run.
    public static func start(
        supervisor: HelperSupervisor, executable: String, profile: String, folder: String,
        relayPort: UInt16? = nil, live: RemoteLaunch.Folder? = nil, resources: String? = nil
    ) async throws(AviaryError) -> RemoteHelper {
        let helper = try real(executable)
        let own = try real(folder)
        var parameters = [
            "HELPER": helper, "HELPER_DIR": (helper as NSString).deletingLastPathComponent,
            "FOLDER": own,
        ]
        if let relayPort { parameters["RELAY"] = "localhost:\(relayPort)" }
        if let live {
            parameters["PROJECT"] = try real(live.project)
            parameters["STATE"] = try real(live.state)
        }
        if let resources { parameters["RESOURCES"] = try real(resources) }
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
            throw AviaryError(
                .internal, message: "A socket pair for the remote helper could not be made.")
        }
        for fd in pair { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        let process: HelperProcess
        do {
            process = try await supervisor.start(
                HelperSpec(
                    name: "av-remote", executable: helper,
                    arguments: ["--socket-fd", "3", "--folder", own],
                    // It refuses a live copy of the home folder, so it has to know which one that is.
                    environment: live == nil ? [:] : ["HOME": NSHomeDirectory()],
                    descriptors: [.owned(pair[1], as: 3)],
                    sandboxProfile: try real(profile), sandboxParameters: parameters))
        } catch {
            _ = Darwin.close(pair[0])
            _ = Darwin.close(pair[1])
            throw error
        }
        return RemoteHelper(connection: RemoteConnection(socket: pair[0]), process: process)
    }

    /// The profile compares real paths.
    private static func real(_ path: String) throws(AviaryError) -> String {
        guard let resolved = realpath(path, nil) else {
            throw AviaryError(
                .internal, message: "A file of the remote helper is not there: \(path)")
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
