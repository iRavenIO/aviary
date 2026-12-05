import Darwin

/// A program started in the person's terminal as a shell starts a foreground job, so a program
/// that needs the terminal (raw mode, reads of `/dev/tty`) works as if the person typed it.
///
/// Foundation's `Process` puts its child in a process group of its own. That group is not the
/// terminal's foreground group, so a program that changes the terminal's modes or reads from it
/// is stopped by SIGTTOU or SIGTTIN, and `waitUntilExit` then waits for ever. This type keeps
/// the child in the caller's process group, gives it the default action for every signal and
/// an empty signal mask, passes it only standard input, output and error, and puts the
/// terminal's modes back after it ends. While it waits, the caller ignores SIGINT and SIGQUIT,
/// as `system(3)` does, so Control-C ends the program and not the caller.
///
/// Everything that allocates happens in `init`; `run()` only makes system calls on what `init`
/// prepared.
final class ForegroundProgram {
    private let path: UnsafeMutablePointer<CChar>
    private let argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>
    private let count: Int
    private var attributes: posix_spawnattr_t?
    private var actions: posix_spawn_file_actions_t?
    /// False when the spawn attributes could not be set up; `run()` then starts nothing.
    private(set) var ready = false

    init(executable: String, arguments: [String]) {
        path = strdup(executable)
        let all = [executable] + arguments
        count = all.count
        argv = .allocate(capacity: all.count + 1)
        for (index, argument) in all.enumerated() { argv[index] = strdup(argument) }
        argv[all.count] = nil
        guard posix_spawnattr_init(&attributes) == 0 else { return }
        guard posix_spawn_file_actions_init(&actions) == 0 else { return }
        var defaults = sigset_t()
        sigfillset(&defaults)
        sigdelset(&defaults, SIGKILL)
        sigdelset(&defaults, SIGSTOP)
        var mask = sigset_t()
        sigemptyset(&mask)
        // No POSIX_SPAWN_SETPGROUP: the child stays in the caller's (foreground) group.
        let flags = POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT
        ready =
            posix_spawnattr_setflags(&attributes, Int16(flags)) == 0
            && posix_spawnattr_setsigdefault(&attributes, &defaults) == 0
            && posix_spawnattr_setsigmask(&attributes, &mask) == 0
            && posix_spawn_file_actions_addinherit_np(&actions, STDIN_FILENO) == 0
            && posix_spawn_file_actions_addinherit_np(&actions, STDOUT_FILENO) == 0
            && posix_spawn_file_actions_addinherit_np(&actions, STDERR_FILENO) == 0
    }

    deinit {
        free(path)
        for index in 0..<count { free(argv[index]) }
        argv.deallocate()
        if attributes != nil { posix_spawnattr_destroy(&attributes) }
        if actions != nil { posix_spawn_file_actions_destroy(&actions) }
    }

    /// Starts the program, waits for it to end and returns how it ended. A program ended by a
    /// signal returns `.exited(128 + signal)`, as a shell reports it.
    func run() -> HostProgramOutcome {
        guard ready else { return .failedToStart }
        var ignore = sigaction()
        ignore.__sigaction_u.__sa_handler = SIG_IGN
        sigemptyset(&ignore.sa_mask)
        var oldInterrupt = sigaction()
        var oldQuit = sigaction()
        sigaction(SIGINT, &ignore, &oldInterrupt)
        sigaction(SIGQUIT, &ignore, &oldQuit)
        defer {
            sigaction(SIGINT, &oldInterrupt, nil)
            sigaction(SIGQUIT, &oldQuit, nil)
        }
        var modes = termios()
        let hasModes = tcgetattr(STDIN_FILENO, &modes) == 0
        var pid: pid_t = 0
        guard posix_spawn(&pid, path, &actions, &attributes, argv, environ) == 0 else {
            return .failedToStart
        }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 {
            guard errno == EINTR else { return .failedToStart }
        }
        // A program that ends in raw mode, or is killed in it, must not leave the terminal so.
        if hasModes { tcsetattr(STDIN_FILENO, TCSANOW, &modes) }
        let signal = status & 0x7f
        return signal == 0 ? .exited((status >> 8) & 0xff) : .exited(128 + signal)
    }
}
