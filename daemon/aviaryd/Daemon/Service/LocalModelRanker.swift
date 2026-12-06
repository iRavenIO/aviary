import AviaryKit
import Darwin
import Foundation

#if canImport(FoundationModels)
    import FoundationModels
#endif

/// The local model of advice (rulings A3, A4 and A8 of `context-stage4-plan.md`): Apple's
/// on-device `SystemLanguageModel`, and no other model. Nothing leaves the Mac. Without the
/// framework, before macOS 26 or when the model is not available, every call throws
/// `AdviceRankerError.unavailable` and the daemon keeps the order of the rules.
struct LocalModelRanker: AdviceRanker {
    /// The fixed instructions of the session. They hold no data of a run.
    static let sessionInstructions =
        "Answer with exactly one suggestion id from the list, or with none."

    var modelVersion: String { Self.osModelVersion }

    /// The model ships with macOS, so its version is the system's: `macOS-<version>-<build>`,
    /// such as `macOS-27.2.1-26B131`. It is cut to the allowed form of an `advisor` event.
    static let osModelVersion: String = {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        var text = "macOS-\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        if let build = osBuild() { text += "-" + build }
        return modelVersion(from: text)
    }()

    /// `text` with every byte outside the allowed form removed and cut to 64 bytes; `macOS`
    /// when nothing is left.
    static func modelVersion(from text: String) -> String {
        let allowed = text.unicodeScalars.filter { s in
            s.isASCII
                && (CharacterSet.alphanumerics.contains(s) || s == "." || s == "-" || s == "_")
        }
        let cut = String(String.UnicodeScalarView(allowed.prefix(AdvisorStep.maxModelVersionBytes)))
        return AdvisorStep.isValidModelVersion(cut) ? cut : "macOS"
    }

    private static func osBuild() -> String? {
        var size = 0
        guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 1, size < 64
        else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("kern.osversion", &bytes, &size, nil, 0) == 0 else { return nil }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }

    func rank(prompt: String, among ids: [SuggestionID]) async throws -> AdviceRankerAnswer {
        #if canImport(FoundationModels)
            if #available(macOS 26.0, *) {
                return try await Self.ask(prompt, version: modelVersion)
            }
        #endif
        throw AdviceRankerError.unavailable
    }

    func pickModel(prompt: String, among candidates: [String]) async throws -> AdviceRankerAnswer {
        #if canImport(FoundationModels)
            if #available(macOS 26.0, *) {
                return try await Self.pick(prompt, among: candidates, version: modelVersion)
            }
        #endif
        throw AdviceRankerError.unavailable
    }

    /// The fixed instructions of a model pick (amendment C69). They hold no data of a run.
    static let modelPickInstructions =
        "Pick the least costly model from the list that can do the task well. The list goes "
        + "from the most capable and costly to the least. Answer with one name from the list."

    #if canImport(FoundationModels)
        /// One name of `candidates`, through a dynamic schema (spike S17, `ModelRules.swift`).
        @available(macOS 26.0, *)
        private static func pick(_ prompt: String, among candidates: [String], version: String)
            async throws -> AdviceRankerAnswer
        {
            guard !candidates.isEmpty else { throw AdviceRankerError.failed }
            let model = SystemLanguageModel.default
            guard case .available = model.availability else {
                throw AdviceRankerError.unavailable
            }
            let instructions: String = modelPickInstructions
            let session = LanguageModelSession(model: model, instructions: instructions)
            let clock = ContinuousClock()
            let start = clock.now
            let text: String
            do {
                let schema = try GenerationSchema(
                    root: DynamicGenerationSchema(name: "ModelChoice", anyOf: candidates),
                    dependencies: [])
                let response = try await session.respond(
                    to: prompt, schema: schema, includeSchemaInPrompt: true)
                text = try response.content.value(String.self)
            } catch {
                // The model's error text is not kept: every error means "fall back".
                throw AdviceRankerError.failed
            }
            let elapsed = start.duration(to: clock.now).components
            let ms = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
            return AdviceRankerAnswer(text: text, modelVersion: version, durationMs: max(0, ms))
        }

        @available(macOS 26.0, *)
        private static func ask(_ prompt: String, version: String) async throws
            -> AdviceRankerAnswer
        {
            let model = SystemLanguageModel.default
            guard case .available = model.availability else {
                throw AdviceRankerError.unavailable
            }
            let instructions: String = sessionInstructions
            let session = LanguageModelSession(model: model, instructions: instructions)
            let clock = ContinuousClock()
            let start = clock.now
            let response: LanguageModelSession.Response<AdviceRankChoice>
            do {
                response = try await session.respond(
                    to: prompt, generating: AdviceRankChoice.self, includeSchemaInPrompt: true)
            } catch {
                // The model's error text is not kept: every error means "fall back".
                throw AdviceRankerError.failed
            }
            let elapsed = start.duration(to: clock.now).components
            let ms = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
            return AdviceRankerAnswer(
                text: response.content.rawValue, modelVersion: version, durationMs: max(0, ms))
        }
    #endif
}

#if canImport(FoundationModels)
    /// The model's typed answer (ruling A4): the ids a rule can give, and `none`. The answer is
    /// used only when it is one of the ids the rules gave for this call.
    @available(macOS 26.0, *)
    @Generable
    enum AdviceRankChoice: String, CaseIterable {
        case fixedOverhead, compactsOften, neverNearLimit, toolOutputFills, lowCacheReuse
        case passedWarnMark
        case none
    }
#endif
