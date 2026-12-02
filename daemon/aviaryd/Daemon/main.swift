// aviaryd, the Aviary daemon.
//
// In M1 it runs only in the foreground, started by `aviary image build` (ruling Q2):
// `aviaryd image build --project <path>` or `aviaryd base build`. ForegroundCommands.swift holds
// the work; this file wires it to the process. M2 adds the XPC service.
import Darwin
import Dispatch
import Foundation

// The command that started aviaryd may go away; its pipe then reads end of file. A write to it
// must not kill aviaryd in the middle of a build's cleanup.
signal(SIGPIPE, SIG_IGN)

let runner = ForegroundRunner(environment: .live(), makeServices: LiveForegroundServices.make)
let work = Task { await runner.run(Array(CommandLine.arguments.dropFirst())) }

// SIGINT (Ctrl-C reaches the whole process group), SIGTERM and SIGHUP cancel the build. The
// build then stops at its current step, cleans up and records itself as cancelled.
let signalSources = [SIGINT, SIGTERM, SIGHUP].map { number in
    signal(number, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
    // Top-level code is on the main actor, and a closure made here inherits that. The handler
    // runs on a global queue, so it must not carry the main actor's isolation check: with it,
    // the first signal ended the daemon with a trap instead of a clean stop.
    source.setEventHandler { @Sendable in work.cancel() }
    source.resume()
    return source
}

let status = await work.value
for source in signalSources { source.cancel() }
exit(status)
