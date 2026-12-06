// Generated from schemas/ by aviary-schemagen (tools/schemagen). Do not edit.
// Change a schema, then run `make schemas-write`; `make schemas` fails while this
// file differs from what the schemas generate.

import AviaryKit

/// The schema pass of spec 13.7 (pass 2), generated from the schemas: one function per object, map
/// and array, each checking a `ConfigNode` and reporting through `SchemaCheckContext`. `SchemaPass`
/// runs it.
enum SchemaChecks {
    /// Checks a whole file of `kind`, its root at the empty key path.
    static func checkFile(_ c: inout SchemaCheckContext, _ root: ConfigNode, kind: ConfigKind) {
        switch kind {
        case .agent:
            checkAgent(&c, root, KeyPath(), nil)
        case .baseImage:
            checkBaseImage(&c, root, KeyPath(), nil)
        case .global:
            checkGlobal(&c, root, KeyPath(), nil)
        case .project:
            checkProject(&c, root, KeyPath(), nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: config-agent-v1.schema.json#.
    static func checkAgent(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "baseImage":
                checkAgentBaseImage(&c, entry.value, child, nil)
            case "definition":
                checkAgentDefinition(&c, entry.value, child, nil)
            case "id":
                c.string(entry.value, child, pattern: "^[a-z][a-z0-9-]*$", hint: nil)
            case "kind":
                c.constant(entry.value, child, .string("Agent"), hint: nil)
            case "run":
                checkDefsRun(&c, entry.value, child, nil)
            case "schema":
                c.integer(entry.value, child, minimum: 0, hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgent)
            }
        }
        c.requireKeys(["id", "kind", "schema"], in: node, path)
    }

    /// The keys of the object `checkAgent` checks.
    static let keysAgent: [String] = ["baseImage", "definition", "id", "kind", "run", "schema"]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: config-agent-v1.schema.json#/properties/baseImage.
    static func checkAgentBaseImage(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "version":
                c.integer(entry.value, child, minimum: 1, hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgentBaseImage)
            }
        }
    }

    /// The keys of the object `checkAgentBaseImage` checks.
    static let keysAgentBaseImage: [String] = ["version"]

    /// Checks an open object: only that it is a mapping.
    ///
    /// Schema: config-agent-v1.schema.json#/properties/definition.
    static func checkAgentDefinition(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        _ = c.mapping(node, path, hint)
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: config-baseimage-v1.schema.json#.
    static func checkBaseImage(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "agents":
                checkBaseImageAgents(&c, entry.value, child, nil)
            case "env":
                guard c.permits(entry, child, [.project]) else { continue }
                checkDefsEnvMap(&c, entry.value, child, nil)
            case "files":
                guard c.permits(entry, child, [.project]) else { continue }
                checkDefsImageFiles(&c, entry.value, child, nil)
            case "from":
                c.string(
                    entry.value, child, pattern: "^[a-z0-9][a-z0-9._-]*$",
                    hint: "write a base definition name such as ubuntu-24.04")
            case "kind":
                c.constant(entry.value, child, .string("BaseImage"), hint: nil)
            case "name":
                c.string(
                    entry.value, child, pattern: "^[a-z0-9][a-z0-9._-]*$",
                    hint: "use lowercase letters, digits, dots, hyphens and underscores")
            case "os":
                c.oneOf(entry.value, child, ["linux", "macos"], hint: nil)
            case "packages":
                guard c.permits(entry, child, [.project]) else { continue }
                checkDefsImagePackages(&c, entry.value, child, nil)
            case "runtimes":
                guard c.permits(entry, child, [.project]) else { continue }
                checkDefsImageRuntimes(&c, entry.value, child, nil)
            case "schema":
                c.integer(entry.value, child, minimum: 0, hint: nil)
            case "steps":
                guard c.permits(entry, child, [.project]) else { continue }
                checkDefsImageSteps(&c, entry.value, child, nil)
            case "tools":
                guard c.permits(entry, child, [.project]) else { continue }
                checkDefsImageTools(&c, entry.value, child, nil)
            case "users":
                guard c.permits(entry, child, [.project]) else { continue }
                checkDefsImageUsers(&c, entry.value, child, nil)
            default:
                c.unknownKey(entry, child, known: Self.keysBaseImage)
            }
        }
        c.requireKeys(["from", "kind", "name", "os", "schema"], in: node, path)
    }

    /// The keys of the object `checkBaseImage` checks.
    static let keysBaseImage: [String] = [
        "agents",
        "env",
        "files",
        "from",
        "kind",
        "name",
        "os",
        "packages",
        "runtimes",
        "schema",
        "steps",
        "tools",
        "users",
    ]

    /// Checks a list and each of its items.
    ///
    /// Schema: config-baseimage-v1.schema.json#/properties/agents.
    static func checkBaseImageAgents(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(item, path.appending(index: index), pattern: "^[a-z][a-z0-9-]*$", hint: nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: config-global-v1.schema.json#.
    static func checkGlobal(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "advanced":
                checkGlobalAdvanced(&c, entry.value, child, nil)
            case "agents":
                checkGlobalAgents(&c, entry.value, child, nil)
            case "app":
                checkGlobalApp(&c, entry.value, child, nil)
            case "auto":
                checkDefsAuto(&c, entry.value, child, nil)
            case "images":
                checkGlobalImages(&c, entry.value, child, nil)
            case "integrations":
                checkGlobalIntegrations(&c, entry.value, child, nil)
            case "kind":
                c.constant(entry.value, child, .string("Global"), hint: nil)
            case "mcp":
                checkDefsMcp(&c, entry.value, child, nil)
            case "run":
                checkDefsRun(&c, entry.value, child, nil)
            case "schema":
                c.integer(entry.value, child, minimum: 0, maximum: 1, hint: nil)
            case "security":
                checkGlobalSecurity(&c, entry.value, child, nil)
            case "storage":
                checkGlobalStorage(&c, entry.value, child, nil)
            case "vm":
                checkGlobalVm(&c, entry.value, child, nil)
            default:
                c.unknownKey(entry, child, known: Self.keysGlobal)
            }
        }
        c.requireKeys(["kind", "schema"], in: node, path)
    }

    /// The keys of the object `checkGlobal` checks.
    static let keysGlobal: [String] = [
        "advanced",
        "agents",
        "app",
        "auto",
        "images",
        "integrations",
        "kind",
        "mcp",
        "run",
        "schema",
        "security",
        "storage",
        "vm",
    ]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: config-global-v1.schema.json#/properties/advanced.
    static func checkGlobalAdvanced(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "keepVM":
                guard c.permits(entry, child, [.global]) else { continue }
                c.boolean(entry.value, child, hint: nil)
            case "logLevel":
                guard c.permits(entry, child, [.global]) else { continue }
                c.oneOf(entry.value, child, ["error", "warning", "info", "debug"], hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysGlobalAdvanced)
            }
        }
    }

    /// The keys of the object `checkGlobalAdvanced` checks.
    static let keysGlobalAdvanced: [String] = ["keepVM", "logLevel"]

    /// Checks a map: its keys and each of its values.
    ///
    /// Schema: config-global-v1.schema.json#/properties/agents.
    static func checkGlobalAgents(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            c.keyMatches(entry, child, pattern: "^[a-z][a-z0-9-]*$", hint: hint)
            checkGlobalAgentsEntry(&c, entry.value, child, nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: config-global-v1.schema.json#/properties/agents/additionalProperties.
    static func checkGlobalAgentsEntry(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "enabled":
                guard c.permits(entry, child, [.global]) else { continue }
                c.boolean(entry.value, child, hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysGlobalAgentsEntry)
            }
        }
    }

    /// The keys of the object `checkGlobalAgentsEntry` checks.
    static let keysGlobalAgentsEntry: [String] = ["enabled"]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: config-global-v1.schema.json#/properties/app.
    static func checkGlobalApp(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "banner":
                guard c.permits(entry, child, [.global]) else { continue }
                c.boolean(entry.value, child, hint: nil)
            case "launchAtLogin":
                guard c.permits(entry, child, [.global]) else { continue }
                c.boolean(entry.value, child, hint: nil)
            case "menuBarIcon":
                guard c.permits(entry, child, [.global]) else { continue }
                c.boolean(entry.value, child, hint: nil)
            case "terminalApp":
                guard c.permits(entry, child, [.global]) else { continue }
                c.oneOf(entry.value, child, ["terminal", "iterm2"], hint: "use terminal or iterm2")
            default:
                c.unknownKey(entry, child, known: Self.keysGlobalApp)
            }
        }
    }

    /// The keys of the object `checkGlobalApp` checks.
    static let keysGlobalApp: [String] = ["banner", "launchAtLogin", "menuBarIcon", "terminalApp"]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: config-global-v1.schema.json#/properties/images.
    static func checkGlobalImages(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "autoRebuild":
                guard c.permits(entry, child, [.global]) else { continue }
                c.boolean(entry.value, child, hint: nil)
            case "concurrentBuilds":
                guard c.permits(entry, child, [.global]) else { continue }
                c.integer(entry.value, child, minimum: 1, hint: nil)
            case "keepVersions":
                guard c.permits(entry, child, [.global]) else { continue }
                c.integer(entry.value, child, minimum: 1, hint: nil)
            case "maxAgeDays":
                guard c.permits(entry, child, [.global]) else { continue }
                c.integer(entry.value, child, minimum: 1, hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysGlobalImages)
            }
        }
    }

    /// The keys of the object `checkGlobalImages` checks.
    static let keysGlobalImages: [String] = [
        "autoRebuild",
        "concurrentBuilds",
        "keepVersions",
        "maxAgeDays",
    ]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: config-global-v1.schema.json#/properties/integrations.
    static func checkGlobalIntegrations(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "otlpEndpoint":
                guard c.permits(entry, child, [.global]) else { continue }
                c.string(entry.value, child, pattern: "^https?://\\S+$", hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysGlobalIntegrations)
            }
        }
    }

    /// The keys of the object `checkGlobalIntegrations` checks.
    static let keysGlobalIntegrations: [String] = ["otlpEndpoint"]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: config-global-v1.schema.json#/properties/security.
    static func checkGlobalSecurity(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "canaries":
                guard c.permits(entry, child, [.global]) else { continue }
                c.boolean(entry.value, child, hint: nil)
            case "pauseOnCanary":
                guard c.permits(entry, child, [.global]) else { continue }
                c.boolean(entry.value, child, hint: nil)
            case "terminalFilter":
                guard c.permits(entry, child, [.global]) else { continue }
                c.boolean(entry.value, child, hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysGlobalSecurity)
            }
        }
    }

    /// The keys of the object `checkGlobalSecurity` checks.
    static let keysGlobalSecurity: [String] = ["canaries", "pauseOnCanary", "terminalFilter"]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: config-global-v1.schema.json#/properties/storage.
    static func checkGlobalStorage(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "bodyRetentionDays":
                guard c.permits(entry, child, [.global]) else { continue }
                c.integer(entry.value, child, minimum: 1, hint: nil)
            case "keepRunsDays":
                guard c.permits(entry, child, [.global]) else { continue }
                c.integer(entry.value, child, minimum: 0, hint: nil)
            case "root":
                guard c.permits(entry, child, [.global]) else { continue }
                c.string(
                    entry.value, child, pattern: "^(/|~/).*$",
                    hint: "write an absolute path, or one that starts with ~/")
            case "undoRetentionDays":
                guard c.permits(entry, child, [.global]) else { continue }
                c.integer(entry.value, child, minimum: 1, hint: nil)
            case "workspaceRetentionDays":
                guard c.permits(entry, child, [.global]) else { continue }
                c.integer(entry.value, child, minimum: 1, hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysGlobalStorage)
            }
        }
    }

    /// The keys of the object `checkGlobalStorage` checks.
    static let keysGlobalStorage: [String] = [
        "bodyRetentionDays",
        "keepRunsDays",
        "root",
        "undoRetentionDays",
        "workspaceRetentionDays",
    ]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: config-global-v1.schema.json#/properties/vm.
    static func checkGlobalVm(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "memoryBudgetPercent":
                guard c.permits(entry, child, [.global]) else { continue }
                c.integer(
                    entry.value, child, minimum: 25, maximum: 90, hint: "use a value from 25 to 90")
            case "profiles":
                guard c.permits(entry, child, [.global]) else { continue }
                checkGlobalVmProfiles(&c, entry.value, child, nil)
            case "warm":
                checkGlobalVmWarm(&c, entry.value, child, nil)
            default:
                c.unknownKey(entry, child, known: Self.keysGlobalVm)
            }
        }
    }

    /// The keys of the object `checkGlobalVm` checks.
    static let keysGlobalVm: [String] = ["memoryBudgetPercent", "profiles", "warm"]

    /// Checks a map: its keys and each of its values.
    ///
    /// Schema: config-global-v1.schema.json#/properties/vm/properties/profiles.
    static func checkGlobalVmProfiles(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            c.keyMatches(entry, child, pattern: "^[a-z][a-z0-9-]*$", hint: hint)
            checkGlobalVmProfilesEntry(&c, entry.value, child, nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema:
    /// config-global-v1.schema.json#/properties/vm/properties/profiles/additionalProperties.
    static func checkGlobalVmProfilesEntry(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "cpus":
                c.integer(entry.value, child, minimum: 1, hint: nil)
            case "memory":
                c.string(
                    entry.value, child, pattern: "^[1-9][0-9]* ?(MB|GB)$",
                    hint: "write a whole number and MB or GB, for example 16GB or 20 MB")
            default:
                c.unknownKey(entry, child, known: Self.keysGlobalVmProfilesEntry)
            }
        }
        c.requireKeys(["cpus", "memory"], in: node, path)
    }

    /// The keys of the object `checkGlobalVmProfilesEntry` checks.
    static let keysGlobalVmProfilesEntry: [String] = ["cpus", "memory"]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: config-global-v1.schema.json#/properties/vm/properties/warm.
    static func checkGlobalVmWarm(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "linux":
                guard c.permits(entry, child, [.global]) else { continue }
                c.integer(entry.value, child, minimum: 0, hint: nil)
            case "macos":
                guard c.permits(entry, child, [.global]) else { continue }
                c.integer(entry.value, child, minimum: 0, hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysGlobalVmWarm)
            }
        }
    }

    /// The keys of the object `checkGlobalVmWarm` checks.
    static let keysGlobalVmWarm: [String] = ["linux", "macos"]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: config-project-v1.schema.json#.
    static func checkProject(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "agents":
                checkProjectAgents(&c, entry.value, child, nil)
            case "auto":
                checkDefsAuto(&c, entry.value, child, nil)
            case "image":
                checkDefsImage(&c, entry.value, child, nil)
            case "kind":
                c.constant(entry.value, child, .string("Project"), hint: nil)
            case "mcp":
                checkDefsMcp(&c, entry.value, child, nil)
            case "project":
                checkProjectProject(&c, entry.value, child, nil)
            case "run":
                checkDefsRun(&c, entry.value, child, nil)
            case "schema":
                c.integer(entry.value, child, minimum: 0, maximum: 1, hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysProject)
            }
        }
        c.requireKeys(["kind", "project", "schema"], in: node, path)
    }

    /// The keys of the object `checkProject` checks.
    static let keysProject: [String] = [
        "agents",
        "auto",
        "image",
        "kind",
        "mcp",
        "project",
        "run",
        "schema",
    ]

    /// Checks a map: its keys and each of its values.
    ///
    /// Schema: config-project-v1.schema.json#/properties/agents.
    static func checkProjectAgents(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            c.keyMatches(entry, child, pattern: "^[a-z][a-z0-9-]*$", hint: hint)
            checkProjectAgentsEntry(&c, entry.value, child, nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: config-project-v1.schema.json#/properties/agents/additionalProperties.
    static func checkProjectAgentsEntry(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "run":
                checkDefsRun(&c, entry.value, child, nil)
            default:
                c.unknownKey(entry, child, known: Self.keysProjectAgentsEntry)
            }
        }
    }

    /// The keys of the object `checkProjectAgentsEntry` checks.
    static let keysProjectAgentsEntry: [String] = ["run"]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: config-project-v1.schema.json#/properties/project.
    static func checkProjectProject(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "id":
                c.string(
                    entry.value, child, pattern: "^[^/]+-[0-9a-f]{6}$",
                    hint: "write the project id, such as payments-api-3f9a2c")
            case "name":
                c.string(entry.value, child, pattern: "\\S", hint: nil)
            case "path":
                c.string(
                    entry.value, child, pattern: "^/.*$",
                    hint: "write the project folder's absolute path")
            default:
                c.unknownKey(entry, child, known: Self.keysProjectProject)
            }
        }
        c.requireKeys(["id", "name", "path"], in: node, path)
    }

    /// The keys of the object `checkProjectProject` checks.
    static let keysProjectProject: [String] = ["id", "name", "path"]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: defs-v1.schema.json#/$defs/auto.
    static func checkDefsAuto(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "context":
                guard c.permits(entry, child, [.global, .project]) else { continue }
                c.oneOf(entry.value, child, ["off", "suggest", "apply"], hint: nil)
            case "memory":
                guard c.permits(entry, child, [.global, .project]) else { continue }
                c.oneOf(entry.value, child, ["off", "suggest", "apply"], hint: nil)
            case "model":
                guard c.permits(entry, child, [.global, .project]) else { continue }
                c.oneOf(entry.value, child, ["off", "suggest", "apply"], hint: nil)
            case "provider":
                guard c.permits(entry, child, [.global, .project]) else { continue }
                c.oneOf(entry.value, child, ["rules", "local-model"], hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysDefsAuto)
            }
        }
    }

    /// The keys of the object `checkDefsAuto` checks.
    static let keysDefsAuto: [String] = ["context", "memory", "model", "provider"]

    /// Checks a map: its keys and each of its values.
    ///
    /// Schema: defs-v1.schema.json#/$defs/envMap.
    static func checkDefsEnvMap(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            c.keyMatches(entry, child, pattern: "^[A-Za-z_][A-Za-z0-9_]*$", hint: hint)
            c.string(entry.value, child, hint: nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: defs-v1.schema.json#/$defs/image.
    static func checkDefsImage(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "arch":
                guard c.permits(entry, child, [.project]) else { continue }
                c.oneOf(entry.value, child, ["arm64"], hint: nil)
            case "base":
                guard c.permits(entry, child, [.project]) else { continue }
                c.string(entry.value, child, pattern: "^[a-z0-9][a-z0-9._-]*$", hint: nil)
            case "build":
                checkDefsImageBuild(&c, entry.value, child, nil)
            case "disk":
                guard c.permits(entry, child, [.project]) else { continue }
                c.string(
                    entry.value, child, pattern: "^[1-9][0-9]* ?(MB|GB)$",
                    hint: "write a whole number and MB or GB, for example 16GB or 20 MB")
            case "distro":
                guard c.permits(entry, child, [.project]) else { continue }
                c.oneOf(entry.value, child, ["ubuntu-24.04"], hint: nil)
            case "env":
                guard c.permits(entry, child, [.project]) else { continue }
                checkDefsEnvMap(&c, entry.value, child, nil)
            case "files":
                guard c.permits(entry, child, [.project]) else { continue }
                checkDefsImageFiles(&c, entry.value, child, nil)
            case "os":
                guard c.permits(entry, child, [.project]) else { continue }
                c.oneOf(entry.value, child, ["linux", "macos"], hint: nil)
            case "packages":
                guard c.permits(entry, child, [.project]) else { continue }
                checkDefsImagePackages(&c, entry.value, child, nil)
            case "rosetta":
                guard c.permits(entry, child, [.project]) else { continue }
                c.boolean(entry.value, child, hint: nil)
            case "runtimes":
                guard c.permits(entry, child, [.project]) else { continue }
                checkDefsImageRuntimes(&c, entry.value, child, nil)
            case "steps":
                guard c.permits(entry, child, [.project]) else { continue }
                checkDefsImageSteps(&c, entry.value, child, nil)
            case "tools":
                guard c.permits(entry, child, [.project]) else { continue }
                checkDefsImageTools(&c, entry.value, child, nil)
            case "users":
                guard c.permits(entry, child, [.project]) else { continue }
                checkDefsImageUsers(&c, entry.value, child, nil)
            case "verify":
                guard c.permits(entry, child, [.project]) else { continue }
                checkDefsImageVerify(&c, entry.value, child, nil)
            default:
                c.unknownKey(entry, child, known: Self.keysDefsImage)
            }
        }
    }

    /// The keys of the object `checkDefsImage` checks.
    static let keysDefsImage: [String] = [
        "arch",
        "base",
        "build",
        "disk",
        "distro",
        "env",
        "files",
        "os",
        "packages",
        "rosetta",
        "runtimes",
        "steps",
        "tools",
        "users",
        "verify",
    ]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: defs-v1.schema.json#/$defs/image/properties/build.
    static func checkDefsImageBuild(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "network":
                guard c.permits(entry, child, [.project]) else { continue }
                checkDefsImageBuildNetwork(&c, entry.value, child, nil)
            default:
                c.unknownKey(entry, child, known: Self.keysDefsImageBuild)
            }
        }
    }

    /// The keys of the object `checkDefsImageBuild` checks.
    static let keysDefsImageBuild: [String] = ["network"]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: defs-v1.schema.json#/$defs/image/properties/build/properties/network.
    static func checkDefsImageBuildNetwork(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "allow":
                checkDefsImageBuildNetworkAllow(&c, entry.value, child, nil)
            case "mode":
                c.oneOf(
                    entry.value, child, ["allowlist", "open", "blocked", "agent-mcp"],
                    hint: "deny-by-default is \"allowlist\"")
            default:
                c.unknownKey(entry, child, known: Self.keysDefsImageBuildNetwork)
            }
        }
    }

    /// The keys of the object `checkDefsImageBuildNetwork` checks.
    static let keysDefsImageBuildNetwork: [String] = ["allow", "mode"]

    /// Checks a list and each of its items.
    ///
    /// Schema:
    /// defs-v1.schema.json#/$defs/image/properties/build/properties/network/properties/allow.
    static func checkDefsImageBuildNetworkAllow(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            checkRule(&c, item, path.appending(index: index), nil)
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema: defs-v1.schema.json#/$defs/image/properties/files.
    static func checkDefsImageFiles(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            checkDefsImageFilesItem(&c, item, path.appending(index: index), nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: defs-v1.schema.json#/$defs/image/properties/files/items.
    static func checkDefsImageFilesItem(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "from":
                c.string(
                    entry.value, child, pattern: "^(/|~/).*$",
                    hint: "write an absolute path, or one that starts with ~/")
            case "mode":
                c.string(
                    entry.value, child, pattern: "^[0-7]{3,4}$",
                    hint: "quote the mode, for example \"0755\"")
            case "to":
                c.string(
                    entry.value, child, pattern: "^/.*$",
                    hint: "write an absolute path in the guest")
            default:
                c.unknownKey(entry, child, known: Self.keysDefsImageFilesItem)
            }
        }
        c.requireKeys(["from", "to"], in: node, path)
    }

    /// The keys of the object `checkDefsImageFilesItem` checks.
    static let keysDefsImageFilesItem: [String] = ["from", "mode", "to"]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: defs-v1.schema.json#/$defs/image/properties/packages.
    static func checkDefsImagePackages(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "apt":
                checkDefsImagePackagesApt(&c, entry.value, child, nil)
            case "brew":
                checkDefsImagePackagesBrew(&c, entry.value, child, nil)
            default:
                c.unknownKey(entry, child, known: Self.keysDefsImagePackages)
            }
        }
    }

    /// The keys of the object `checkDefsImagePackages` checks.
    static let keysDefsImagePackages: [String] = ["apt", "brew"]

    /// Checks a list and each of its items.
    ///
    /// Schema: defs-v1.schema.json#/$defs/image/properties/packages/properties/apt.
    static func checkDefsImagePackagesApt(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index),
                pattern: "^[A-Za-z0-9][A-Za-z0-9+._@/-]*(=\\S+)?$", hint: nil)
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema: defs-v1.schema.json#/$defs/image/properties/packages/properties/brew.
    static func checkDefsImagePackagesBrew(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index),
                pattern: "^[A-Za-z0-9][A-Za-z0-9+._@/-]*(=\\S+)?$", hint: nil)
        }
    }

    /// Checks a map: its keys and each of its values.
    ///
    /// Schema: defs-v1.schema.json#/$defs/image/properties/runtimes.
    static func checkDefsImageRuntimes(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            c.keyMatches(entry, child, pattern: "^[A-Za-z0-9][A-Za-z0-9._:/@-]*$", hint: hint)
            c.string(entry.value, child, pattern: "^[0-9A-Za-z][0-9A-Za-z._+-]*$", hint: nil)
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema: defs-v1.schema.json#/$defs/image/properties/steps.
    static func checkDefsImageSteps(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            checkDefsImageStepsItem(&c, item, path.appending(index: index), nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: defs-v1.schema.json#/$defs/image/properties/steps/items.
    static func checkDefsImageStepsItem(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "name":
                c.string(entry.value, child, pattern: "\\S", hint: nil)
            case "run":
                c.string(entry.value, child, pattern: "\\S", hint: nil)
            case "timeout":
                c.string(
                    entry.value, child, pattern: "^[1-9][0-9]*(s|m|h)$",
                    hint: "write a duration such as 45m or 2h")
            default:
                c.unknownKey(entry, child, known: Self.keysDefsImageStepsItem)
            }
        }
        c.requireKeys(["name", "run"], in: node, path)
    }

    /// The keys of the object `checkDefsImageStepsItem` checks.
    static let keysDefsImageStepsItem: [String] = ["name", "run", "timeout"]

    /// Checks a list and each of its items.
    ///
    /// Schema: defs-v1.schema.json#/$defs/image/properties/tools.
    static func checkDefsImageTools(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            checkDefsImageToolsItem(&c, item, path.appending(index: index), nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: defs-v1.schema.json#/$defs/image/properties/tools/items.
    static func checkDefsImageToolsItem(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "install":
                c.string(entry.value, child, pattern: "\\S", hint: nil)
            case "name":
                c.string(entry.value, child, pattern: "\\S", hint: nil)
            case "sha256":
                c.string(
                    entry.value, child, pattern: "^[0-9A-Fa-f]{64}$",
                    hint: "write the SHA-256 as 64 hexadecimal characters")
            case "url":
                c.string(entry.value, child, pattern: "^https?://\\S+$", hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysDefsImageToolsItem)
            }
        }
        c.requireKeys(["install", "name", "sha256", "url"], in: node, path)
    }

    /// The keys of the object `checkDefsImageToolsItem` checks.
    static let keysDefsImageToolsItem: [String] = ["install", "name", "sha256", "url"]

    /// Checks a list and each of its items.
    ///
    /// Schema: defs-v1.schema.json#/$defs/image/properties/users.
    static func checkDefsImageUsers(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            checkDefsImageUsersItem(&c, item, path.appending(index: index), nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: defs-v1.schema.json#/$defs/image/properties/users/items.
    static func checkDefsImageUsersItem(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "name":
                c.string(
                    entry.value, child, pattern: "^[a-z_][a-z0-9_-]{0,31}$",
                    hint: "use agent, root or a user declared in image.users")
            case "sudo":
                c.boolean(entry.value, child, hint: nil)
            case "uid":
                c.integer(entry.value, child, minimum: 1, hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysDefsImageUsersItem)
            }
        }
        c.requireKeys(["name"], in: node, path)
    }

    /// The keys of the object `checkDefsImageUsersItem` checks.
    static let keysDefsImageUsersItem: [String] = ["name", "sudo", "uid"]

    /// Checks a list and each of its items.
    ///
    /// Schema: defs-v1.schema.json#/$defs/image/properties/verify.
    static func checkDefsImageVerify(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(item, path.appending(index: index), pattern: "\\S", hint: nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: defs-v1.schema.json#/$defs/mcp.
    static func checkDefsMcp(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "servers":
                guard c.permits(entry, child, [.global, .project]) else { continue }
                checkDefsMcpServers(&c, entry.value, child, nil)
            default:
                c.unknownKey(entry, child, known: Self.keysDefsMcp)
            }
        }
    }

    /// The keys of the object `checkDefsMcp` checks.
    static let keysDefsMcp: [String] = ["servers"]

    /// Checks a map: its keys and each of its values.
    ///
    /// Schema: defs-v1.schema.json#/$defs/mcp/properties/servers.
    static func checkDefsMcpServers(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            c.keyMatches(entry, child, pattern: "^[A-Za-z0-9_-]{1,64}$", hint: hint)
            checkDefsMcpServersEntry(&c, entry.value, child, nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: defs-v1.schema.json#/$defs/mcp/properties/servers/additionalProperties.
    static func checkDefsMcpServersEntry(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "hosts":
                checkDefsMcpServersEntryHosts(&c, entry.value, child, nil)
            case "way":
                c.oneOf(
                    entry.value, child, ["off", "copy", "connect"],
                    hint: "use off, copy or connect")
            default:
                c.unknownKey(entry, child, known: Self.keysDefsMcpServersEntry)
            }
        }
    }

    /// The keys of the object `checkDefsMcpServersEntry` checks.
    static let keysDefsMcpServersEntry: [String] = ["hosts", "way"]

    /// Checks a list and each of its items.
    ///
    /// Schema:
    /// defs-v1.schema.json#/$defs/mcp/properties/servers/additionalProperties/properties/hosts.
    static func checkDefsMcpServersEntryHosts(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index),
                pattern:
                    "^(\\*\\.)?([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\\.)*[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$",
                hint: "write an exact host such as api.example.com, or *.example.com")
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: defs-v1.schema.json#/$defs/run.
    static func checkDefsRun(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "agent":
                checkDefsRunAgent(&c, entry.value, child, nil)
            case "changes":
                checkDefsRunChanges(&c, entry.value, child, nil)
            case "context":
                checkDefsRunContext(&c, entry.value, child, nil)
            case "env":
                guard c.permits(entry, child, [.agent, .project, .run]) else { continue }
                checkDefsEnvMap(&c, entry.value, child, nil)
            case "filesystem":
                checkDefsRunFilesystem(&c, entry.value, child, nil)
            case "guest":
                checkDefsRunGuest(&c, entry.value, child, nil)
            case "image":
                checkDefsRunImage(&c, entry.value, child, nil)
            case "network":
                checkDefsRunNetwork(&c, entry.value, child, nil)
            case "ports":
                guard c.permits(entry, child, [.project, .run]) else { continue }
                checkDefsRunPorts(&c, entry.value, child, nil)
            case "profile":
                c.oneOf(
                    entry.value, child, ["strict", "open-network", "direct", "full-access"],
                    hint: "use strict or open-network")
            case "security":
                checkDefsRunSecurity(&c, entry.value, child, nil)
            case "vm":
                checkDefsRunVm(&c, entry.value, child, nil)
            default:
                c.unknownKey(entry, child, known: Self.keysDefsRun)
            }
        }
    }

    /// The keys of the object `checkDefsRun` checks.
    static let keysDefsRun: [String] = [
        "agent",
        "changes",
        "context",
        "env",
        "filesystem",
        "guest",
        "image",
        "network",
        "ports",
        "profile",
        "security",
        "vm",
    ]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: defs-v1.schema.json#/$defs/run/properties/agent.
    static func checkDefsRunAgent(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "args":
                guard c.permits(entry, child, [.agent, .project, .run]) else { continue }
                checkDefsRunAgentArgs(&c, entry.value, child, nil)
            case "effort":
                guard c.permits(entry, child, [.agent, .project, .run]) else { continue }
                c.string(
                    entry.value, child, pattern: "^[A-Za-z0-9._\\[\\]][A-Za-z0-9._\\[\\]-]{0,63}$",
                    hint: nil)
            case "hookSet":
                guard c.permits(entry, child, [.global, .project]) else { continue }
                c.string(
                    entry.value, child, pattern: "^[A-Za-z0-9._\\[\\]][A-Za-z0-9._\\[\\]-]{0,63}$",
                    hint: nil)
            case "importSettings":
                guard c.permits(entry, child, [.agent, .project]) else { continue }
                c.boolean(entry.value, child, hint: nil)
            case "mcp":
                checkDefsRunAgentMcp(&c, entry.value, child, nil)
            case "model":
                guard c.permits(entry, child, [.agent, .project, .run]) else { continue }
                c.string(
                    entry.value, child, pattern: "^[A-Za-z0-9._\\[\\]][A-Za-z0-9._\\[\\]-]{0,63}$",
                    hint: nil)
            case "signIn":
                c.string(entry.value, child, pattern: "^[a-z0-9-]{1,32}$", hint: nil)
            case "skipPermissions":
                guard c.permits(entry, child, [.agent, .project]) else { continue }
                c.boolean(entry.value, child, hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysDefsRunAgent)
            }
        }
    }

    /// The keys of the object `checkDefsRunAgent` checks.
    static let keysDefsRunAgent: [String] = [
        "args",
        "effort",
        "hookSet",
        "importSettings",
        "mcp",
        "model",
        "signIn",
        "skipPermissions",
    ]

    /// Checks a list and each of its items.
    ///
    /// Schema: defs-v1.schema.json#/$defs/run/properties/agent/properties/args.
    static func checkDefsRunAgentArgs(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(item, path.appending(index: index), hint: nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: defs-v1.schema.json#/$defs/run/properties/agent/properties/mcp.
    static func checkDefsRunAgentMcp(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "allow":
                guard c.permits(entry, child, [.project, .run]) else { continue }
                checkDefsRunAgentMcpAllow(&c, entry.value, child, nil)
            default:
                c.unknownKey(entry, child, known: Self.keysDefsRunAgentMcp)
            }
        }
    }

    /// The keys of the object `checkDefsRunAgentMcp` checks.
    static let keysDefsRunAgentMcp: [String] = ["allow"]

    /// Checks a list and each of its items.
    ///
    /// Schema: defs-v1.schema.json#/$defs/run/properties/agent/properties/mcp/properties/allow.
    static func checkDefsRunAgentMcpAllow(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index), pattern: "^[A-Za-z0-9_-]{1,64}$",
                hint: "write a server name such as github or my_server")
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: defs-v1.schema.json#/$defs/run/properties/changes.
    static func checkDefsRunChanges(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "apply":
                c.oneOf(entry.value, child, ["manual", "automatic"], hint: nil)
            case "limits":
                guard c.permits(entry, child, [.global, .project]) else { continue }
                checkDefsRunChangesLimits(&c, entry.value, child, nil)
            case "openReviewWindow":
                guard c.permits(entry, child, [.global, .project]) else { continue }
                c.boolean(entry.value, child, hint: nil)
            case "protected":
                guard c.permits(entry, child, [.global, .project]) else { continue }
                checkDefsRunChangesProtected(&c, entry.value, child, nil)
            case "protectedDefaults":
                guard c.permits(entry, child, [.global]) else { continue }
                c.boolean(entry.value, child, hint: nil)
            case "review":
                guard c.permits(entry, child, [.global, .project]) else { continue }
                c.oneOf(entry.value, child, ["run-end", "turn-end"], hint: "use run-end")
            default:
                c.unknownKey(entry, child, known: Self.keysDefsRunChanges)
            }
        }
    }

    /// The keys of the object `checkDefsRunChanges` checks.
    static let keysDefsRunChanges: [String] = [
        "apply",
        "limits",
        "openReviewWindow",
        "protected",
        "protectedDefaults",
        "review",
    ]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: defs-v1.schema.json#/$defs/run/properties/changes/properties/limits.
    static func checkDefsRunChangesLimits(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "maxBytes":
                guard c.permits(entry, child, [.global, .project]) else { continue }
                c.string(
                    entry.value, child, pattern: "^[1-9][0-9]* ?(MB|GB)$",
                    hint: "write a whole number and MB or GB, for example 16GB or 20 MB")
            case "maxDeletionPercent":
                guard c.permits(entry, child, [.global, .project]) else { continue }
                c.integer(entry.value, child, minimum: 0, maximum: 100, hint: nil)
            case "maxDeletions":
                guard c.permits(entry, child, [.global, .project]) else { continue }
                c.integer(entry.value, child, minimum: 0, hint: nil)
            case "maxFiles":
                guard c.permits(entry, child, [.global, .project]) else { continue }
                c.integer(entry.value, child, minimum: 0, hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysDefsRunChangesLimits)
            }
        }
    }

    /// The keys of the object `checkDefsRunChangesLimits` checks.
    static let keysDefsRunChangesLimits: [String] = [
        "maxBytes",
        "maxDeletionPercent",
        "maxDeletions",
        "maxFiles",
    ]

    /// Checks a list and each of its items.
    ///
    /// Schema: defs-v1.schema.json#/$defs/run/properties/changes/properties/protected.
    static func checkDefsRunChangesProtected(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(item, path.appending(index: index), pattern: "^\\S(.*\\S)?$", hint: nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: defs-v1.schema.json#/$defs/run/properties/context.
    static func checkDefsRunContext(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "actAt":
                guard c.permits(entry, child, [.global, .project]) else { continue }
                c.integer(entry.value, child, minimum: 60, maximum: 99, hint: nil)
            case "atAct":
                guard c.permits(entry, child, [.global, .project, .run]) else { continue }
                c.oneOf(entry.value, child, ["notify", "compact", "pause"], hint: nil)
            case "size":
                guard c.permits(entry, child, [.global, .project, .run]) else { continue }
                c.string(
                    entry.value, child, pattern: "^(auto|[1-9][0-9]{5,6})$",
                    hint: "write auto, or 100000 to 1000000 tokens in quotes, such as \"200000\"")
            case "warnAt":
                guard c.permits(entry, child, [.global, .project]) else { continue }
                c.integer(entry.value, child, minimum: 50, maximum: 95, hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysDefsRunContext)
            }
        }
    }

    /// The keys of the object `checkDefsRunContext` checks.
    static let keysDefsRunContext: [String] = ["actAt", "atAct", "size", "warnAt"]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: defs-v1.schema.json#/$defs/run/properties/filesystem.
    static func checkDefsRunFilesystem(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "direct":
                checkDefsRunFilesystemDirect(&c, entry.value, child, nil)
            case "mode":
                c.oneOf(entry.value, child, ["isolated", "direct"], hint: nil)
            case "vmLocal":
                guard c.permits(entry, child, [.global, .project]) else { continue }
                checkDefsRunFilesystemVmLocal(&c, entry.value, child, nil)
            case "volumes":
                guard c.permits(entry, child, [.project, .run]) else { continue }
                checkDefsRunFilesystemVolumes(&c, entry.value, child, nil)
            default:
                c.unknownKey(entry, child, known: Self.keysDefsRunFilesystem)
            }
        }
    }

    /// The keys of the object `checkDefsRunFilesystem` checks.
    static let keysDefsRunFilesystem: [String] = ["direct", "mode", "vmLocal", "volumes"]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: defs-v1.schema.json#/$defs/run/properties/filesystem/properties/direct.
    static func checkDefsRunFilesystemDirect(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "snapshot":
                guard c.permits(entry, child, [.global, .project]) else { continue }
                c.boolean(entry.value, child, hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysDefsRunFilesystemDirect)
            }
        }
    }

    /// The keys of the object `checkDefsRunFilesystemDirect` checks.
    static let keysDefsRunFilesystemDirect: [String] = ["snapshot"]

    /// Checks a list and each of its items.
    ///
    /// Schema: defs-v1.schema.json#/$defs/run/properties/filesystem/properties/vmLocal.
    static func checkDefsRunFilesystemVmLocal(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index), pattern: "^(?!\\.{1,2}$)[^/]+$",
                hint: "write a folder name without a slash")
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema: defs-v1.schema.json#/$defs/run/properties/filesystem/properties/volumes.
    static func checkDefsRunFilesystemVolumes(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index),
                pattern: "^(?!.*[\\x00-\\x1F\\x7F])(?!.*/\\.{1,2}(/|$))(?!.*//)/[^/].*$",
                hint: "write an absolute Mac path such as /Users/me/shared, without . or .. parts")
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: defs-v1.schema.json#/$defs/run/properties/guest.
    static func checkDefsRunGuest(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "user":
                c.string(
                    entry.value, child, pattern: "^[a-z_][a-z0-9_-]{0,31}$",
                    hint: "use agent, root or a user declared in image.users")
            default:
                c.unknownKey(entry, child, known: Self.keysDefsRunGuest)
            }
        }
    }

    /// The keys of the object `checkDefsRunGuest` checks.
    static let keysDefsRunGuest: [String] = ["user"]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: defs-v1.schema.json#/$defs/run/properties/image.
    static func checkDefsRunImage(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "version":
                guard c.permits(entry, child, [.run]) else { continue }
                c.integer(entry.value, child, minimum: 1, hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysDefsRunImage)
            }
        }
    }

    /// The keys of the object `checkDefsRunImage` checks.
    static let keysDefsRunImage: [String] = ["version"]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: defs-v1.schema.json#/$defs/run/properties/network.
    static func checkDefsRunNetwork(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "allow":
                checkDefsRunNetworkAllow(&c, entry.value, child, nil)
            case "allowPrivate":
                guard c.permits(entry, child, [.project]) else { continue }
                checkDefsRunNetworkAllowPrivate(&c, entry.value, child, nil)
            case "blockAddresses":
                checkDefsRunNetworkBlockAddresses(&c, entry.value, child, nil)
            case "blockCountries":
                checkDefsRunNetworkBlockCountries(&c, entry.value, child, nil)
            case "deny":
                checkDefsRunNetworkDeny(&c, entry.value, child, nil)
            case "disable":
                guard c.permits(entry, child, [.agent, .project]) else { continue }
                checkDefsRunNetworkDisable(&c, entry.value, child, nil)
            case "mode":
                c.oneOf(
                    entry.value, child, ["allowlist", "open", "blocked", "agent-mcp"],
                    hint: "deny-by-default is \"allowlist\"")
            case "quic":
                c.boolean(entry.value, child, hint: nil)
            case "recordBodies":
                guard c.permits(entry, child, [.global, .project]) else { continue }
                c.boolean(entry.value, child, hint: nil)
            case "registry":
                checkDefsRunNetworkRegistry(&c, entry.value, child, nil)
            case "tlsPassthrough":
                checkDefsRunNetworkTlsPassthrough(&c, entry.value, child, nil)
            default:
                c.unknownKey(entry, child, known: Self.keysDefsRunNetwork)
            }
        }
    }

    /// The keys of the object `checkDefsRunNetwork` checks.
    static let keysDefsRunNetwork: [String] = [
        "allow",
        "allowPrivate",
        "blockAddresses",
        "blockCountries",
        "deny",
        "disable",
        "mode",
        "quic",
        "recordBodies",
        "registry",
        "tlsPassthrough",
    ]

    /// Checks a list and each of its items.
    ///
    /// Schema: defs-v1.schema.json#/$defs/run/properties/network/properties/allow.
    static func checkDefsRunNetworkAllow(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            checkRule(&c, item, path.appending(index: index), nil)
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema: defs-v1.schema.json#/$defs/run/properties/network/properties/allowPrivate.
    static func checkDefsRunNetworkAllowPrivate(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index),
                pattern:
                    "^(((25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\\.){3}(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])/(3[0-2]|[12]?[0-9])|[0-9A-Fa-f]{0,4}(:[0-9A-Fa-f]{0,4}){2,7}/(12[0-8]|1[01][0-9]|[1-9]?[0-9]))$",
                hint: "write a range such as 10.0.0.0/8 or fd00::/8")
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema: defs-v1.schema.json#/$defs/run/properties/network/properties/blockAddresses.
    static func checkDefsRunNetworkBlockAddresses(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index), pattern: "^[0-9A-Fa-f.:]+(/[0-9]{1,3})?$",
                hint: "write an address such as 2001:db8::1, or a range such as 203.0.113.0/24")
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema: defs-v1.schema.json#/$defs/run/properties/network/properties/blockCountries.
    static func checkDefsRunNetworkBlockCountries(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index), pattern: "^[A-Z]{2}$",
                hint: "write two upper-case letters such as KP")
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema: defs-v1.schema.json#/$defs/run/properties/network/properties/deny.
    static func checkDefsRunNetworkDeny(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index),
                pattern:
                    "^(\\*\\.)?([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\\.)*[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$",
                hint: "write an exact host such as api.example.com, or *.example.com")
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema: defs-v1.schema.json#/$defs/run/properties/network/properties/disable.
    static func checkDefsRunNetworkDisable(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index), pattern: "^[a-z0-9][a-z0-9-]*$",
                hint: "use lowercase letters, digits and hyphens")
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: defs-v1.schema.json#/$defs/run/properties/network/properties/registry.
    static func checkDefsRunNetworkRegistry(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "cooldownDays":
                guard c.permits(entry, child, [.global, .project]) else { continue }
                c.integer(entry.value, child, minimum: 0, hint: nil)
            case "installScripts":
                guard c.permits(entry, child, [.global, .project]) else { continue }
                c.boolean(entry.value, child, hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysDefsRunNetworkRegistry)
            }
        }
    }

    /// The keys of the object `checkDefsRunNetworkRegistry` checks.
    static let keysDefsRunNetworkRegistry: [String] = ["cooldownDays", "installScripts"]

    /// Checks a list and each of its items.
    ///
    /// Schema: defs-v1.schema.json#/$defs/run/properties/network/properties/tlsPassthrough.
    static func checkDefsRunNetworkTlsPassthrough(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index),
                pattern:
                    "^(\\*\\.)?([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\\.)*[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$",
                hint: "write an exact host such as api.example.com, or *.example.com")
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema: defs-v1.schema.json#/$defs/run/properties/ports.
    static func checkDefsRunPorts(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index), pattern: "^[0-9]{1,5}(:[0-9]{1,5})?$",
                hint: "write a port such as 3000, or a Mac port and a guest port such as 8080:3000")
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: defs-v1.schema.json#/$defs/run/properties/security.
    static func checkDefsRunSecurity(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "exclude":
                guard c.permits(entry, child, [.global, .project]) else { continue }
                checkDefsRunSecurityExclude(&c, entry.value, child, nil)
            default:
                c.unknownKey(entry, child, known: Self.keysDefsRunSecurity)
            }
        }
    }

    /// The keys of the object `checkDefsRunSecurity` checks.
    static let keysDefsRunSecurity: [String] = ["exclude"]

    /// Checks a list and each of its items.
    ///
    /// Schema: defs-v1.schema.json#/$defs/run/properties/security/properties/exclude.
    static func checkDefsRunSecurityExclude(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(item, path.appending(index: index), pattern: "^\\S(.*\\S)?$", hint: nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: defs-v1.schema.json#/$defs/run/properties/vm.
    static func checkDefsRunVm(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "cpus":
                c.integer(entry.value, child, minimum: 1, hint: nil)
            case "memory":
                c.string(
                    entry.value, child, pattern: "^[1-9][0-9]* ?(MB|GB)$",
                    hint: "write a whole number and MB or GB, for example 16GB or 20 MB")
            case "profile":
                c.string(
                    entry.value, child, pattern: "^[a-z][a-z0-9-]*$",
                    hint: "use a profile name from vm.profiles, such as small, standard or large")
            default:
                c.unknownKey(entry, child, known: Self.keysDefsRunVm)
            }
        }
    }

    /// The keys of the object `checkDefsRunVm` checks.
    static let keysDefsRunVm: [String] = ["cpus", "memory", "profile"]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: rule.schema.json#.
    static func checkRule(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "credential":
                c.string(
                    entry.value, child, pattern: "^[a-z0-9][a-z0-9-]*$",
                    hint: "use lowercase letters, digits and hyphens")
            case "host":
                c.string(
                    entry.value, child,
                    pattern:
                        "^(\\*\\.)?([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\\.)*[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$",
                    hint: "write an exact host such as api.example.com, or *.example.com")
            case "id":
                c.string(
                    entry.value, child, pattern: "^[a-z0-9][a-z0-9-]*$",
                    hint: "use lowercase letters, digits and hyphens")
            case "maxRequestBytes":
                c.integer(entry.value, child, minimum: 0, hint: nil)
            case "methods":
                checkRuleMethods(&c, entry.value, child, nil)
            case "name":
                c.string(entry.value, child, pattern: "\\S", hint: nil)
            case "paths":
                checkRulePaths(&c, entry.value, child, nil)
            case "port":
                c.integer(entry.value, child, minimum: 1, maximum: 65_535, hint: nil)
            case "protocol":
                c.oneOf(entry.value, child, ["http", "tcp"], hint: nil)
            case "schema":
                c.string(
                    entry.value, child, pattern: "^[a-z0-9][a-z0-9-]*$",
                    hint: "use lowercase letters, digits and hyphens")
            case "websocket":
                c.boolean(entry.value, child, hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysRule)
            }
        }
        c.requireKeys(["host", "id"], in: node, path)
    }

    /// The keys of the object `checkRule` checks.
    static let keysRule: [String] = [
        "credential",
        "host",
        "id",
        "maxRequestBytes",
        "methods",
        "name",
        "paths",
        "port",
        "protocol",
        "schema",
        "websocket",
    ]

    /// Checks a list and each of its items.
    ///
    /// Schema: rule.schema.json#/properties/methods.
    static func checkRuleMethods(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index), pattern: "^[A-Z]+$",
                hint: "write the method in capitals, such as GET")
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema: rule.schema.json#/properties/paths.
    static func checkRulePaths(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index),
                pattern: "^/(([^/*\\s]+|\\*)/)*([^/*\\s]*|\\*|\\*\\*)$",
                hint: "start with /; use * for one whole segment and ** only at the end")
        }
    }
}
