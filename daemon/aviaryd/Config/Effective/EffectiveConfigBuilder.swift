import AviaryKit

/// Turns a fold result into a frozen `EffectiveConfig` (spec 13.3): "The result is validated
/// as a whole (13.7), frozen, stored with the run as canonical JSON with its SHA-256
/// (configHash) and an origin per key".
///
/// The whole validation is a hook, `validateWhole`, which the loader fills with the schema pass
/// over the effective tree (plan task 27). The builder itself only refuses what the fold left
/// out and what does not match the generated types.
public struct EffectiveConfigBuilder: Sendable {
    /// The whole validation of spec 13.7 over the effective tree: every finding, errors and
    /// warnings. Any error blocks the build.
    public typealias WholeValidation = @Sendable (ConfigNode) -> [Diagnostic]

    /// What a build gives besides the frozen value. None of it is part of the stored forms.
    public struct Output: Sendable, Equatable {
        /// The frozen effective configuration.
        public let config: EffectiveConfig
        /// The warnings of the whole validation.
        public let warnings: [Diagnostic]
        /// Allow rules `run.network.disable` dropped in the fold, for the effective view.
        public let droppedAllowRules: [DroppedAllowRule]
        /// Disable entries that named an agent definition's own rule and were not applied.
        public let ignoredDisables: [IgnoredDisable]
    }

    /// The whole validation the builder runs before it freezes.
    public let validateWhole: WholeValidation

    /// A builder that runs `validateWhole` on every effective tree before freezing it.
    public init(validateWhole: @escaping WholeValidation) {
        self.validateWhole = validateWhole
    }

    /// A builder with an empty whole validation, until the loader supplies the schema pass
    /// (plan task 27). Product code passes its own validation.
    public static let withoutWholeValidation = EffectiveConfigBuilder { _ in [] }

    /// Validates `fold` as a whole and freezes it.
    ///
    /// Throws `configInvalid` when the fold left any value out (`FoldResult.refused`), when the
    /// whole validation finds an error, or when a value does not match its generated type; the
    /// diagnostics name the file, line, column and key path of each value. Throws `internal`
    /// when the tree holds a number JSON cannot carry.
    // Spec is silent on a fold that left values out: validation refuses those values before
    // the fold (spec 13.7), so one that reaches the builder means the inputs were not valid as
    // a whole, and a run never starts on a configuration that silently lost a key.
    public func build(_ fold: FoldResult) throws(AviaryError) -> Output {
        if !fold.refused.isEmpty {
            throw AviaryError.configInvalid(fold.refused.map(Self.diagnostic(for:)))
        }
        let findings = validateWhole(fold.tree)
        if findings.contains(where: { $0.severity == .error }) {
            throw AviaryError.configInvalid(findings)
        }
        let config = try EffectiveConfig(tree: fold.tree, origins: fold.origins)
        return Output(
            config: config, warnings: findings, droppedAllowRules: fold.droppedAllowRules,
            ignoredDisables: fold.ignoredDisables)
    }

    /// Folds `levels` (spec 13.3) and builds the result.
    ///
    /// - Parameters:
    ///   - levels: the inputs, in any order. The defaults level is the product's
    ///     `V1Defaults.tree(physicalMemory:)`; tests pass the memory in.
    ///   - agentRuleIDs: the ids of the agent definition's own rules.
    public func build(_ levels: [LevelInput], agentRuleIDs: Set<String> = [])
        throws(AviaryError) -> Output
    {
        try build(PrecedenceFold.fold(levels, agentRuleIDs: agentRuleIDs))
    }

    /// The diagnostic of a value the fold left out, at the value's mark.
    static func diagnostic(for refused: RefusedValue) -> Diagnostic {
        Diagnostic(
            filePath: refused.mark.file, line: refused.mark.line, column: refused.mark.column,
            keyPath: refused.path.description, problem: refused.reason, hint: refused.hint)
    }
}
