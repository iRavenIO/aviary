import AviaryKit
import Foundation

/// How a context setting can be changed in the Context tab.
public enum ContextSettingControl: Equatable, Sendable {
    case readOnly
    /// `run.context.size`: Auto, or a number of tokens within `range`; nil when the agent takes
    /// no number (the daemon offered `auto` only).
    case size(range: ClosedRange<Int>?, current: String)
    /// A percent within `range`.
    case percent(range: ClosedRange<Int>, current: Int)
    /// A fixed list; an option the daemon marks unavailable is shown disabled.
    case choice(options: [ContextSettingOption], selection: String)
}

public struct ContextSettingOption: Equatable, Sendable, Identifiable {
    public let id: String
    public let title: String
    public let available: Bool
}

/// One context setting as the Context tab draws it. It comes from the run's Settings rows
/// (`RunSettingsModel`), and a save goes through the same `save(_:value:)`.
public struct ContextSettingItem: Equatable, Sendable, Identifiable {
    public var id: String { key.rawValue }
    public let key: RunSettingKey
    public let title: String
    public let value: String
    public let level: String
    public let control: ContextSettingControl
    /// The project file's value when it differs from the run's value.
    public let savedNext: String?
    /// The daemon's refusal, as given.
    public let error: String?
    /// The limits in words, for example "From 50 to 95".
    public let limits: String?
    /// Why some values are not offered, for example the unavailable choices.
    public let note: String?
}

extension RunSettingsModel {
    /// The keys of the Context tab's Settings part, in order (plan section 3).
    public static let contextKeys: [RunSettingKey] = [
        .contextSize, .contextWarnAt, .contextActAt, .contextAtAct, .autoContext,
    ]

    /// The context settings, for the rows the daemon sent; a key without a row is left out.
    public func contextItems() -> [ContextSettingItem] {
        Self.contextKeys.compactMap { key in
            row(key).map { ContextSettingRows.item(key: key, row: $0, error: rowErrors[key]) }
        }
    }

    /// The warn and act marks of the run, from the loaded rows.
    public var contextMarks: ContextMarks { ContextMarks(rows: rows) }
}

/// The pure part of the context settings, apart from the model so tests need no daemon.
public enum ContextSettingRows {
    public static func item(key: RunSettingKey, row: RunSettingRow, error: String?)
        -> ContextSettingItem
    {
        let unit = key == .contextWarnAt || key == .contextActAt ? "%" : ""
        func shown(_ text: String?) -> String {
            guard let text, !text.isEmpty else { return RunSettingsText.notSet }
            if key == .contextSize { return ContextTabText.size(text) }
            return RunSettingsText.middleCut(text, limit: 32) + unit
        }
        let savedNext: String? =
            if let saved = row.projectValue, saved != row.value {
                RunSettingsText.savedNext(shown(saved))
            } else { nil }
        let control = control(key: key, row: row)
        return ContextSettingItem(
            key: key, title: RunSettingsText.title(for: key), value: shown(row.value),
            level: RunSettingsText.level(row.level), control: control, savedNext: savedNext,
            error: error, limits: limitsText(key: key, row: row), note: note(key: key, row: row))
    }

    static func control(key: RunSettingKey, row: RunSettingRow) -> ContextSettingControl {
        guard row.savable, key.isSavable else { return .readOnly }
        let current = row.projectValue ?? row.value
        switch key {
        case .contextSize:
            return .size(range: sizeRange(row), current: current ?? "")
        case .contextWarnAt, .contextActAt:
            let range = percentRange(key: key, row: row)
            let value = current.flatMap { Int($0) } ?? range.lowerBound
            return .percent(
                range: range, current: min(max(value, range.lowerBound), range.upperBound))
        case .contextAtAct, .autoContext, .autoMemory, .autoModel, .autoProvider:
            let fallback =
                switch key {
                case .contextAtAct: ProjectSettingLimits.contextAtActValues
                case .autoProvider: ProjectSettingLimits.autoProviderValues
                default: ProjectSettingLimits.autoLevelValues
                }
            let choices = row.limits?.choices ?? fallback
            let unavailable = Set(row.limits?.unavailable ?? [])
            var options = choices.map {
                ContextSettingOption(id: $0, title: $0, available: !unavailable.contains($0))
            }
            if let current, !current.isEmpty, !choices.contains(current) {
                options.append(ContextSettingOption(id: current, title: current, available: false))
            }
            return .choice(options: options, selection: current ?? "")
        default:
            return .readOnly
        }
    }

    /// The number range of the size row: the daemon's limits, nil when it offered no number.
    static func sizeRange(_ row: RunSettingRow) -> ClosedRange<Int>? {
        guard let limits = row.limits else { return ProjectSettingLimits.contextSizeRange }
        guard let low = limits.minimum, let high = limits.maximum, low <= high else { return nil }
        return low...high
    }

    static func percentRange(key: RunSettingKey, row: RunSettingRow) -> ClosedRange<Int> {
        let fallback =
            key == .contextWarnAt
            ? ProjectSettingLimits.contextWarnAtRange : ProjectSettingLimits.contextActAtRange
        guard let low = row.limits?.minimum, let high = row.limits?.maximum, low <= high else {
            return fallback
        }
        return low...high
    }

    static func limitsText(key: RunSettingKey, row: RunSettingRow) -> String? {
        switch key {
        case .contextSize:
            guard let range = sizeRange(row) else { return nil }
            return "Auto, or from \(SessionText.compact(Int64(range.lowerBound))) to "
                + "\(SessionText.tokens(Int64(range.upperBound)))"
        case .contextWarnAt, .contextActAt:
            let range = percentRange(key: key, row: row)
            let base = "From \(range.lowerBound)% to \(range.upperBound)%"
            return key == .contextActAt ? base + ", above the warn mark" : base
        default:
            return nil
        }
    }

    static func note(key: RunSettingKey, row: RunSettingRow) -> String? {
        switch key {
        case .contextSize:
            return sizeRange(row) == nil ? ContextTabText.noSizeControl : nil
        case .contextAtAct, .autoContext, .autoMemory, .autoModel, .autoProvider:
            let unavailable = row.limits?.unavailable ?? []
            guard !unavailable.isEmpty else { return nil }
            return unavailable.joined(separator: ", ") + ": " + ContextTabText.unavailableReason
        default:
            return nil
        }
    }

    /// The text a size draft saves: `auto`, or the digits of a number in `range`. Nil when the
    /// draft is neither; the daemon checks the value again.
    public static func sizeValue(_ draft: String, range: ClosedRange<Int>?) -> String? {
        let text = draft.trimmingCharacters(in: .whitespaces)
        if text.lowercased() == ProjectSettingLimits.contextSizeAuto {
            return ProjectSettingLimits.contextSizeAuto
        }
        guard let range, !text.isEmpty, text.count <= 9,
            text.allSatisfy({ $0.isASCII && $0.isNumber }), let number = Int(text),
            range.contains(number)
        else { return nil }
        return String(number)
    }
}
