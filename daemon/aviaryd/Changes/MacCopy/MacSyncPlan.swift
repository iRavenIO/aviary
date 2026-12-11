import Foundation

/// What to do with one changed path of a Mac folder (next version plan, stage E).
enum MacSyncStep: Equatable {
    /// The Mac and the baseline agree: nothing to do. (Spec is silent: the plan's enum has no
    /// case for the table's first row.)
    case same
    /// The workspace has not been touched: it and the baseline both take the Mac's state.
    case bringIn
    /// The workspace already equals the Mac: only the baseline takes the Mac's state.
    case adopt
    /// Both sides changed, differently: change nothing and list the path.
    case conflict
    /// The path is never brought in.
    case skip(MacSyncSkip)
}

enum MacSyncSkip: Equatable {
    case notActive
    case git
    case vmLocal
    case excluded
    case link
    case special
    case tooLarge
}

/// Decides the step for one path from the three sides. Pure: no file access. The caller reads
/// the entries and the flags; `MacCopyCompare` does the reading.
enum MacSyncPlan {
    /// Facts about the path that the entries do not show. All default to "no".
    struct Guard: Equatable {
        var active = true
        var isGit = false
        var isVMLocal = false
        var isExcluded = false
        /// A pipe, socket or device: `MacCopyCompare.entry` reports it as absent.
        var isSpecial = false

        init(
            active: Bool = true, isGit: Bool = false, isVMLocal: Bool = false,
            isExcluded: Bool = false, isSpecial: Bool = false
        ) {
            self.active = active
            self.isGit = isGit
            self.isVMLocal = isVMLocal
            self.isExcluded = isExcluded
            self.isSpecial = isSpecial
        }
    }

    /// Files over this size are never brought in (64 MiB).
    static let maxFileBytes = Int64(64) << 20

    /// `mac == base` and `work == base` are the caller's judgement of "same": pass the base entry
    /// as the Mac's entry when the content is equal and only the time differs. `sameMacWork` is
    /// true when the workspace and the Mac hold the same content (both absent counts as same).
    /// For a further folder the workspace is read-only, so pass `work: base`.
    static func step(
        mac: MacCopyCompare.Entry, base: MacCopyCompare.Entry, work: MacCopyCompare.Entry,
        sameMacWork: Bool, guard path: Guard = Guard()
    ) -> MacSyncStep {
        if !path.active { return .skip(.notActive) }
        if path.isGit { return .skip(.git) }
        if path.isVMLocal { return .skip(.vmLocal) }
        if path.isExcluded { return .skip(.excluded) }
        if path.isSpecial { return .skip(.special) }
        if mac == base { return .same }
        for side in [mac, base, work] {
            if case .link = side { return .skip(.link) }
            if case .file(let size, _, _) = side, size > maxFileBytes { return .skip(.tooLarge) }
        }
        if work == base { return .bringIn }
        return sameMacWork ? .adopt : .conflict
    }
}
