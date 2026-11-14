// Mac-side clone timings for spike 2. Throwaway code.
//
//   s2-clone whole SRC DST      one clonefile(2) call on the whole folder
//   s2-clone walk SRC DST       a walk that clones file by file and skips the
//                               VM-local folder names of spec 9.4 (amendment B13)
//   s2-clone time CMD ARGS...   runs a command and prints its wall time
//
// Each mode prints one line starting "S2MAC" with the elapsed seconds.

import Foundation

setvbuf(stdout, nil, _IOLBF, 0)

let vmLocalNames: Set<String> = [
    "node_modules", ".venv", "venv", "target", ".gradle", "DerivedData", "__pycache__", ".pytest_cache",
]

func die(_ message: String) -> Never {
    fputs("s2-clone: \(message)\n", stderr)
    fputs("usage: s2-clone whole SRC DST | walk SRC DST | time CMD ARGS...\n", stderr)
    exit(2)
}
func errorText() -> String { String(cString: strerror(errno)) }
func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
func seconds(_ start: UInt64) -> String { String(format: "%.3f", Double(now() - start) / 1e9) }

let args = Array(CommandLine.arguments.dropFirst())
guard let mode = args.first else { die("missing mode") }

switch mode {
case "whole":
    guard args.count == 3 else { die("whole needs SRC DST") }
    let start = now()
    let rc = clonefile(args[1], args[2], UInt32(CLONE_NOFOLLOW))
    let elapsed = seconds(start)
    print("S2MAC mode=whole secs=\(elapsed) rc=\(rc)\(rc == 0 ? "" : " error=\(errorText())")")
    exit(rc == 0 ? 0 : 1)

case "walk":
    guard args.count == 3 else { die("walk needs SRC DST") }
    var files = 0, links = 0, dirs = 0, skipped = 0, others = 0, errors = 0
    var firstError = ""
    func record(_ what: String) {
        errors += 1
        if firstError.isEmpty { firstError = "\(what): \(errorText())" }
    }
    func walk(_ source: String, _ target: String) {
        var info = stat()
        guard lstat(source, &info) == 0 else { record(source); return }
        // Owner write access while filling; the real mode is set at the end.
        guard mkdir(target, 0o700) == 0 else { record(target); return }
        dirs += 1
        if let dir = opendir(source) {
            while let entry = readdir(dir) {
                let name = withUnsafePointer(to: entry.pointee.d_name) {
                    String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
                }
                if name == "." || name == ".." { continue }
                let from = source + "/" + name
                let to = target + "/" + name
                var child = stat()
                guard lstat(from, &child) == 0 else { record(from); continue }
                switch child.st_mode & S_IFMT {
                case S_IFDIR:
                    if vmLocalNames.contains(name) { skipped += 1 } else { walk(from, to) }
                case S_IFREG, S_IFLNK:
                    if clonefile(from, to, UInt32(CLONE_NOFOLLOW)) != 0 { record(from) }
                    else if child.st_mode & S_IFMT == S_IFLNK { links += 1 } else { files += 1 }
                default:
                    others += 1
                }
            }
            closedir(dir)
        } else {
            record(source)
        }
        chmod(target, info.st_mode & 0o7777)
    }
    let start = now()
    walk(args[1], args[2])
    let elapsed = seconds(start)
    print("S2MAC mode=walk secs=\(elapsed) files=\(files) symlinks=\(links) dirs=\(dirs) "
        + "skipped_dirs=\(skipped) other=\(others) errors=\(errors)"
        + (firstError.isEmpty ? "" : " first_error=\"\(firstError)\""))
    exit(errors == 0 ? 0 : 1)

case "time":
    guard args.count >= 2 else { die("time needs a command") }
    let command = Array(args.dropFirst())
    let cArguments: [UnsafeMutablePointer<CChar>?] = command.map { strdup($0) } + [nil]
    var pid: pid_t = 0
    let start = now()
    let spawned = posix_spawnp(&pid, command[0], nil, nil, cArguments, environ)
    guard spawned == 0 else { die("cannot start \(command[0]): \(String(cString: strerror(spawned)))") }
    var status: Int32 = 0
    waitpid(pid, &status, 0)
    let elapsed = seconds(start)
    let code = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
    print("S2MAC mode=time secs=\(elapsed) rc=\(code) cmd=\(command[0])")
    exit(code)

default:
    die("unknown mode \(mode)")
}
