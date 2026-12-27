import AviaryKit
import Foundation
import Observation

/// The daemon call behind the "All settings" section. A read: it is tried again.
public protocol ConfigKeysClient: Sendable {
    func configKeys() async throws -> ConfigKeysReply
}

extension LiveDaemonClient: ConfigKeysClient {
    public func configKeys() async throws -> ConfigKeysReply {
        try await perform { try await $0.configKeys() }
    }
}

/// One group of the section with its rows.
public struct AllSettingsGroup: Identifiable, Equatable, Sendable {
    public var id: String { name }
    public let name: String
    public let rows: [ConfigKeyRow]
}

/// The words of the section.
public enum AllSettingsText {
    public static let notSet = "Not set"
    public static let empty = "The daemon listed no settings."
    public static let unavailable = "The daemon is not available."

    /// The quiet tag of a row: where its value came from.
    public static func source(_ source: ConfigKeySource) -> String {
        switch source {
        case .default: "Default"
        case .policyDefault: "Policy default"
        case .global: "Global"
        case .project: "Project"
        case .policy: "Policy"
        }
    }

    /// The value as shown; a list shows its items joined, an unset key says so.
    public static func value(_ row: ConfigKeyRow) -> String {
        if let values = row.values {
            return values.isEmpty ? notSet : values.joined(separator: ", ")
        }
        guard let value = row.value, !value.isEmpty else { return notSet }
        return value
    }

    /// "Set by policy <id>, version <n>" for a row a policy forces, defaults or limits.
    public static func policy(_ row: ConfigKeyRow) -> String? {
        RunSettingsText.policyLine(
            id: row.policyId, version: row.policyVersion, locked: row.locked,
            isDefault: row.source == .policyDefault,
            limited: row.limits?.choices != nil || row.limits?.minimum != nil
                || row.limits?.maximum != nil)
    }
}

/// Settings > All settings: every policy or preference key, read only, by group.
@MainActor @Observable
public final class AllSettingsModel {
    /// How the help of a setting begins that this version cannot use (the schema's own words).
    nonisolated static let unused = "Not used in this version"

    public private(set) var groups: [AllSettingsGroup] = []
    public private(set) var loadError: String?
    public private(set) var isLoading = false

    @ObservationIgnored private let client: (any ConfigKeysClient)?

    public init(client: (any ConfigKeysClient)?) { self.client = client }

    /// Test and preview entry: the rows as the daemon would send them.
    public init(rows: [ConfigKeyRow]) {
        client = nil
        groups = Self.group(rows)
    }

    public func refresh() async {
        guard let client else {
            if groups.isEmpty { loadError = AllSettingsText.unavailable }
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            groups = Self.group(try await client.configKeys().rows)
            loadError = nil
        } catch {
            loadError = ErrorText.plain(error)
        }
    }

    /// Groups in the fixed order of `RunSettingGroupName`; a name this build does not know goes
    /// last, in the order it came.
    /// A setting this version has no use for is not listed.
    nonisolated static func group(_ rows: [ConfigKeyRow]) -> [AllSettingsGroup] {
        let known = RunSettingGroupName.allCases.map(\.rawValue)
        var byName: [String: [ConfigKeyRow]] = [:]
        var extra: [String] = []
        for row in rows where !row.help.hasPrefix(unused) {
            if !known.contains(row.group), byName[row.group] == nil { extra.append(row.group) }
            byName[row.group, default: []].append(row)
        }
        return (known + extra).compactMap { name in
            byName[name].map { AllSettingsGroup(name: name, rows: $0) }
        }
    }
}
