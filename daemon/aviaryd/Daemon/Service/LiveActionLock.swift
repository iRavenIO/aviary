import AviaryChanges
import AviaryConfig
import AviaryKit
import AviaryRuns
import AviaryStorage
import Foundation

protocol ActionLockServing: Sendable {
    func answer(_ request: ActionLockRequest) async throws(AviaryError) -> ActionLockState
}

struct UnavailableActionLock: ActionLockServing {
    func answer(_ request: ActionLockRequest) async throws(AviaryError) -> ActionLockState {
        throw AviaryError(.invalidState, message: "The lock is not available.")
    }
}

/// The calls of the lock, and its key `app.unlockMinutes` in the Global file.
struct LiveActionLock: ActionLockServing {
    static let keys = ["app", "unlockMinutes"]
    static let path = KeyPath(keys.map { .key($0) })

    let lock: ActionLock
    let store: ConfigStore
    let root: ConfigRoot
    let note: @Sendable (ActionLockNote) async throws -> Void
    let gate = AsyncGate()

    /// The minutes in force. A Global file that cannot be read asks each time, so a broken file
    /// never keeps the lock open longer than the person chose.
    static func minutes(in loaded: ConfigSnapshot, resolver: RunConfigResolver) -> Int {
        guard !loaded.global.isInvalid else { return 0 }
        let range = ActionLockState.range
        let asked =
            resolver.settingsTree(loaded)["app"]?["unlockMinutes"]?.int
            ?? ActionLockState.defaultMinutes
        let most = ConfigKeyRows.facts(keys: keys, under: loaded.policyInForce)?.allowed?.maximum
        return max(range.lowerBound, min(asked, most ?? range.upperBound, range.upperBound))
    }

    /// Writes a change of the lock to the installation log.
    static func log(
        _ change: ActionLockNote, in database: AviaryDatabase
    ) async throws {
        let body: [String: JSONValue] =
            switch change {
            case .opened(let minutes):
                ["change": .string("opened"), "minutes": .number(Double(minutes))]
            case .closed(let byPerson):
                ["change": .string("closed"), "by": .string(byPerson ? "person" : "sleep")]
            case .minutes(let from, let to):
                [
                    "change": .string("minutes"), "from": .number(Double(from)),
                    "to": .number(Double(to)),
                ]
            }
        try await database.write { db in
            _ = try InstallLog.append(kind: .lock, runId: nil, body: .object(body), in: db)
        }
    }

    func answer(_ request: ActionLockRequest) async throws(AviaryError) -> ActionLockState {
        switch request.action {
        case .state: break
        case .unlock:
            guard current() > 0 else {
                throw AviaryError(
                    .invalidState,
                    message: "Aviary asks for the password each time, so the lock stays closed.")
            }
            guard let form = request.authorization, await lock.admits(form) else {
                throw Self.refused
            }
        case .lock: await lock.close(byPerson: true)
        case .setMinutes: try await set(request)
        }
        return await state()
    }

    static let refused = AviaryError(
        .invalidState, message: "This needs an administrator's name and password.")

    private func current() -> Int {
        Self.minutes(in: store.loader.load(), resolver: RunConfigResolver(loader: store.loader))
    }

    private func state() async -> ActionLockState {
        let loaded = store.loader.load()
        let facts = ConfigKeyRows.facts(keys: Self.keys, under: loaded.policyInForce)
        return ActionLockState(
            secondsLeft: await lock.secondsLeft(), minutes: current(),
            maximum: facts?.allowed?.maximum, isManaged: facts?.locked == true)
    }

    private func set(_ request: ActionLockRequest) async throws(AviaryError) {
        guard let minutes = request.minutes, ActionLockState.range.contains(minutes) else {
            throw AviaryError(.invalidState, message: "The request is not valid.")
        }
        try PolicyGate.checkSet(
            Self.path, to: .int(minutes), under: store.loader.load().policyInForce)
        await gate.acquire()
        defer { gate.release() }
        let before = current()
        if minutes > before {
            guard await lock.admits(request.authorization) else { throw Self.refused }
        }
        let path = root.globalFilePath
        let file = try await store.read(path: path)
        guard file.diagnostics.isEmpty else {
            throw AviaryError(
                .configInvalid,
                message: "The configuration file has problems, so the time was not saved. Fix "
                    + "the file first.")
        }
        let text = try AgentPermissionFile.setting(
            keys: Self.keys, to: .int(minutes),
            in: LiveMcpServers.withHeader(file.text, global: true), path: path)
        if text == file.text { return }
        guard try await store.validate(path: path, text: text).isEmpty else {
            throw AviaryError(.configInvalid, message: "The time was not saved: it is not valid.")
        }
        _ = try await store.save(path: path, text: text, baseHash: file.hash)
        if minutes != before { try? await note(.minutes(from: before, to: minutes)) }
    }
}
