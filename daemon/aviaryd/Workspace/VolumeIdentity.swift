import Darwin
import Foundation

/// What names a volume across restarts of the Mac. The device number (`st_dev`) does not: macOS
/// gives it at mount time.
public enum VolumeIdentity {
    /// The UUID of the volume the folder at `path` is on, written as
    /// `URLResourceKey.volumeUUIDStringKey` writes it. Nil when the volume has none, when `path`
    /// is not a folder that can be opened, or when its last part is a symlink.
    public static func uuid(ofFolder path: String) -> String? {
        let folder = open(path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { return nil }
        defer { close(folder) }
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(bitPattern: ATTR_VOL_UUID)
        // The answer: its length in 4 bytes, then the 16 bytes of the UUID.
        var answer = [UInt8](repeating: 0, count: 20)
        let result = answer.withUnsafeMutableBytes {
            fgetattrlist(folder, &list, $0.baseAddress, $0.count, 0)
        }
        guard result == 0,
            answer.withUnsafeBytes({ $0.loadUnaligned(as: UInt32.self) }) == 20,
            answer.dropFirst(4).contains(where: { $0 != 0 })
        else { return nil }
        return answer.withUnsafeBytes {
            UUID(uuid: $0.loadUnaligned(fromByteOffset: 4, as: uuid_t.self)).uuidString
        }
    }
}
