// Generated from schemas/ by aviary-schemagen (tools/schemagen). Do not edit.
// Change a schema, then run `make schemas-write`; `make schemas` fails while this
// file differs from what the schemas generate.

import AviaryKit

/// The schema pass (pass 2), generated from the schemas: one function per object, map and array,
/// each checking a `ConfigNode` and reporting through `SchemaCheckContext`. `SchemaPass` runs it.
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
        case .policy:
            checkPolicy(&c, root, KeyPath(), nil)
        case .project:
            checkProject(&c, root, KeyPath(), nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: agent-definition-v1.schema.json#.
    static func checkAgentDefinition(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "color":
                c.string(entry.value, child, pattern: "^#[0-9A-Fa-f]{6}$", hint: nil)
            case "command":
                c.string(entry.value, child, pattern: "\\S", hint: nil)
            case "configFiles":
                checkAgentDefinitionConfigFiles(&c, entry.value, child, nil)
            case "context":
                checkAgentDefinitionContext(&c, entry.value, child, nil)
            case "controls":
                checkAgentDefinitionControls(&c, entry.value, child, nil)
            case "credentials":
                checkAgentDefinitionCredentials(&c, entry.value, child, nil)
            case "decoder":
                c.string(entry.value, child, pattern: "^[a-z][a-z0-9-]{0,63}$", hint: nil)
            case "files":
                checkAgentDefinitionFiles(&c, entry.value, child, nil)
            case "guests":
                checkAgentDefinitionGuests(&c, entry.value, child, nil)
            case "guidePath":
                c.string(entry.value, child, hint: nil)
            case "home":
                checkAgentDefinitionHome(&c, entry.value, child, nil)
            case "hooks":
                checkAgentDefinitionHooks(&c, entry.value, child, nil)
            case "id":
                c.string(entry.value, child, pattern: "^[a-z][a-z0-9-]{0,63}$", hint: nil)
            case "importFromHost":
                checkAgentDefinitionImportFromHost(&c, entry.value, child, nil)
            case "install":
                checkAgentDefinitionInstall(&c, entry.value, child, nil)
            case "launch":
                checkAgentDefinitionLaunch(&c, entry.value, child, nil)
            case "mcp":
                checkAgentDefinitionMcp(&c, entry.value, child, nil)
            case "models":
                checkAgentDefinitionModels(&c, entry.value, child, nil)
            case "name":
                c.string(entry.value, child, pattern: "^\\S.{0,63}$", hint: nil)
            case "persist":
                checkAgentDefinitionPersist(&c, entry.value, child, nil)
            case "rules":
                checkAgentDefinitionRules(&c, entry.value, child, nil)
            case "serverTools":
                checkAgentDefinitionServerTools(&c, entry.value, child, nil)
            case "sessions":
                checkAgentDefinitionSessions(&c, entry.value, child, nil)
            case "turnEnd":
                checkAgentDefinitionTurnEnd(&c, entry.value, child, nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgentDefinition)
            }
        }
        c.requireKeys(["command", "id", "install", "name"], in: node, path)
    }

    /// The keys of the object `checkAgentDefinition` checks.
    static let keysAgentDefinition: [String] = [
        "color",
        "command",
        "configFiles",
        "context",
        "controls",
        "credentials",
        "decoder",
        "files",
        "guests",
        "guidePath",
        "home",
        "hooks",
        "id",
        "importFromHost",
        "install",
        "launch",
        "mcp",
        "models",
        "name",
        "persist",
        "rules",
        "serverTools",
        "sessions",
        "turnEnd",
    ]

    /// Checks a list and each of its items.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/configFiles.
    static func checkAgentDefinitionConfigFiles(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            checkAgentDefinitionConfigFilesItem(&c, item, path.appending(index: index), nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/configFiles/items.
    static func checkAgentDefinitionConfigFilesItem(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "mode":
                c.string(entry.value, child, pattern: "^0[0-7]{3}$", hint: nil)
            case "owner":
                c.string(entry.value, child, hint: nil)
            case "path":
                c.string(entry.value, child, hint: nil)
            case "template":
                c.string(entry.value, child, hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgentDefinitionConfigFilesItem)
            }
        }
        c.requireKeys(["path"], in: node, path)
    }

    /// The keys of the object `checkAgentDefinitionConfigFilesItem` checks.
    static let keysAgentDefinitionConfigFilesItem: [String] = ["mode", "owner", "path", "template"]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/context.
    static func checkAgentDefinitionContext(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "files":
                checkAgentDefinitionContextFiles(&c, entry.value, child, nil)
            case "hookSets":
                checkAgentDefinitionContextHookSets(&c, entry.value, child, nil)
            case "managedSettings":
                c.string(entry.value, child, pattern: "^/.*\\.json$", hint: nil)
            case "mcpArgs":
                checkAgentDefinitionContextMcpArgs(&c, entry.value, child, nil)
            case "sift":
                c.oneOf(entry.value, child, ["post", "wrap"], hint: nil)
            case "usage":
                c.string(
                    entry.value, child, pattern: "^[A-Za-z0-9._\\[\\]][A-Za-z0-9._\\[\\]-]{0,63}$",
                    hint: nil)
            case "windows":
                checkAgentDefinitionContextWindows(&c, entry.value, child, nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgentDefinitionContext)
            }
        }
    }

    /// The keys of the object `checkAgentDefinitionContext` checks.
    static let keysAgentDefinitionContext: [String] = [
        "files",
        "hookSets",
        "managedSettings",
        "mcpArgs",
        "sift",
        "usage",
        "windows",
    ]

    /// Checks a list and each of its items.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/context/properties/files.
    static func checkAgentDefinitionContextFiles(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            checkAgentDefinitionContextFilesItem(&c, item, path.appending(index: index), nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/context/properties/files/items.
    static func checkAgentDefinitionContextFilesItem(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "base":
                c.oneOf(entry.value, child, ["home", "workspace"], hint: nil)
            case "folder":
                c.boolean(entry.value, child, hint: nil)
            case "id":
                c.string(entry.value, child, pattern: "^[a-z0-9-]{1,32}$", hint: nil)
            case "path":
                c.string(
                    entry.value, child,
                    pattern: "^(?!/)(?!.*(^|/)\\.{0,2}(/|$))[^\\x00-\\x1f]{1,512}$", hint: nil)
            case "title":
                c.string(entry.value, child, pattern: "^.{1,64}$", hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgentDefinitionContextFilesItem)
            }
        }
        c.requireKeys(["base", "id", "path", "title"], in: node, path)
    }

    /// The keys of the object `checkAgentDefinitionContextFilesItem` checks.
    static let keysAgentDefinitionContextFilesItem: [String] = [
        "base",
        "folder",
        "id",
        "path",
        "title",
    ]

    /// Checks a list and each of its items.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/context/properties/hookSets.
    static func checkAgentDefinitionContextHookSets(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index),
                pattern: "^[A-Za-z0-9._\\[\\]][A-Za-z0-9._\\[\\]-]{0,63}$", hint: nil)
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/context/properties/mcpArgs.
    static func checkAgentDefinitionContextMcpArgs(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(item, path.appending(index: index), pattern: ".", hint: nil)
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/context/properties/windows.
    static func checkAgentDefinitionContextWindows(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            checkAgentDefinitionContextWindowsItem(&c, item, path.appending(index: index), nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/context/properties/windows/items.
    static func checkAgentDefinitionContextWindowsItem(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "autoCompact":
                c.integer(entry.value, child, minimum: 1, maximum: 100_000_000, hint: nil)
            case "model":
                c.string(
                    entry.value, child,
                    pattern: "^[A-Za-z0-9._\\[\\]*][A-Za-z0-9._\\[\\]*-]{0,63}$", hint: nil)
            case "tokens":
                c.integer(entry.value, child, minimum: 1, maximum: 100_000_000, hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgentDefinitionContextWindowsItem)
            }
        }
        c.requireKeys(["model", "tokens"], in: node, path)
    }

    /// The keys of the object `checkAgentDefinitionContextWindowsItem` checks.
    static let keysAgentDefinitionContextWindowsItem: [String] = ["autoCompact", "model", "tokens"]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/controls.
    static func checkAgentDefinitionControls(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "effort":
                checkAgentDefinitionControlsEffort(&c, entry.value, child, nil)
            case "mode":
                checkAgentDefinitionControlsMode(&c, entry.value, child, nil)
            case "model":
                checkAgentDefinitionControlsModel(&c, entry.value, child, nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgentDefinitionControls)
            }
        }
    }

    /// The keys of the object `checkAgentDefinitionControls` checks.
    static let keysAgentDefinitionControls: [String] = ["effort", "mode", "model"]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/controls/properties/effort.
    static func checkAgentDefinitionControlsEffort(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "line":
                c.string(entry.value, child, pattern: "^[ -~]{1,200}$", hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgentDefinitionControlsEffort)
            }
        }
        c.requireKeys(["line"], in: node, path)
    }

    /// The keys of the object `checkAgentDefinitionControlsEffort` checks.
    static let keysAgentDefinitionControlsEffort: [String] = ["line"]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/controls/properties/mode.
    static func checkAgentDefinitionControlsMode(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "key":
                c.oneOf(entry.value, child, ["shift+tab"], hint: nil)
            case "values":
                checkAgentDefinitionControlsModeValues(&c, entry.value, child, nil)
            case "withSkip":
                checkAgentDefinitionControlsModeWithSkip(&c, entry.value, child, nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgentDefinitionControlsMode)
            }
        }
        c.requireKeys(["key", "values"], in: node, path)
    }

    /// The keys of the object `checkAgentDefinitionControlsMode` checks.
    static let keysAgentDefinitionControlsMode: [String] = ["key", "values", "withSkip"]

    /// Checks a list and each of its items.
    ///
    /// Schema:
    /// agent-definition-v1.schema.json#/properties/controls/properties/mode/properties/values.
    static func checkAgentDefinitionControlsModeValues(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index),
                pattern: "^[A-Za-z0-9._\\[\\]][A-Za-z0-9._\\[\\]-]{0,63}$", hint: nil)
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema:
    /// agent-definition-v1.schema.json#/properties/controls/properties/mode/properties/withSkip.
    static func checkAgentDefinitionControlsModeWithSkip(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index),
                pattern: "^[A-Za-z0-9._\\[\\]][A-Za-z0-9._\\[\\]-]{0,63}$", hint: nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/controls/properties/model.
    static func checkAgentDefinitionControlsModel(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "line":
                c.string(entry.value, child, pattern: "^[ -~]{1,200}$", hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgentDefinitionControlsModel)
            }
        }
        c.requireKeys(["line"], in: node, path)
    }

    /// The keys of the object `checkAgentDefinitionControlsModel` checks.
    static let keysAgentDefinitionControlsModel: [String] = ["line"]

    /// Checks a list and each of its items.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/credentials.
    static func checkAgentDefinitionCredentials(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            checkAgentDefinitionCredentialsItem(&c, item, path.appending(index: index), nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/credentials/items.
    static func checkAgentDefinitionCredentialsItem(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "choices":
                checkAgentDefinitionCredentialsItemChoices(&c, entry.value, child, nil)
            case "hosts":
                checkAgentDefinitionCredentialsItemHosts(&c, entry.value, child, nil)
            case "schema":
                c.string(entry.value, child, pattern: "^[a-z0-9-]{1,64}$", hint: nil)
            case "slot":
                c.string(entry.value, child, pattern: "^[a-z0-9][a-z0-9-]{0,63}$", hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgentDefinitionCredentialsItem)
            }
        }
        c.requireKeys(["choices", "hosts", "slot"], in: node, path)
    }

    /// The keys of the object `checkAgentDefinitionCredentialsItem` checks.
    static let keysAgentDefinitionCredentialsItem: [String] = [
        "choices",
        "hosts",
        "schema",
        "slot",
    ]

    /// Checks a list and each of its items.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/credentials/items/properties/choices.
    static func checkAgentDefinitionCredentialsItemChoices(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            checkAgentDefinitionCredentialsItemChoicesItem(
                &c, item, path.appending(index: index), nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema:
    /// agent-definition-v1.schema.json#/properties/credentials/items/properties/choices/items.
    static func checkAgentDefinitionCredentialsItemChoicesItem(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "env":
                c.string(entry.value, child, pattern: "^[A-Z_][A-Z0-9_]{0,63}$", hint: nil)
            case "format":
                c.string(
                    entry.value, child,
                    pattern: "^(?!.*\\{secret\\}.*\\{secret\\})[ -~]{0,32}\\{secret\\}$", hint: nil)
            case "header":
                c.string(
                    entry.value, child, pattern: "^[!#$%&'*+.^_`|~0-9A-Za-z-]{1,256}$", hint: nil)
            case "hint":
                c.string(
                    entry.value, child, pattern: "^[^\\p{Cc}\\p{Cf}\\p{Zl}\\p{Zp}]{1,200}$",
                    hint: nil)
            case "id":
                c.string(entry.value, child, pattern: "^[a-z0-9-]{1,32}$", hint: nil)
            case "launchArgs":
                checkAgentDefinitionCredentialsItemChoicesItemLaunchArgs(
                    &c, entry.value, child, nil)
            case "modelGateway":
                checkAgentDefinitionCredentialsItemChoicesItemModelGateway(
                    &c, entry.value, child, nil)
            case "setup":
                checkAgentDefinitionCredentialsItemChoicesItemSetup(&c, entry.value, child, nil)
            case "signInFile":
                checkAgentDefinitionCredentialsItemChoicesItemSignInFile(
                    &c, entry.value, child, nil)
            case "title":
                c.string(
                    entry.value, child, pattern: "^(?=.*\\S)[^\\p{Cc}\\p{Cf}\\p{Zl}\\p{Zp}]{1,64}$",
                    hint: nil)
            default:
                c.unknownKey(
                    entry, child, known: Self.keysAgentDefinitionCredentialsItemChoicesItem)
            }
        }
        c.requireKeys(["env", "format", "header", "id", "setup", "title"], in: node, path)
    }

    /// The keys of the object `checkAgentDefinitionCredentialsItemChoicesItem` checks.
    static let keysAgentDefinitionCredentialsItemChoicesItem: [String] = [
        "env",
        "format",
        "header",
        "hint",
        "id",
        "launchArgs",
        "modelGateway",
        "setup",
        "signInFile",
        "title",
    ]

    /// Checks a list and each of its items.
    ///
    /// Schema:
    /// agent-definition-v1.schema.json#/properties/credentials/items/properties/choices/items/properties/launchArgs.
    static func checkAgentDefinitionCredentialsItemChoicesItemLaunchArgs(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index), pattern: "^[^\\p{Cc}\\p{Cf}\\p{Zl}\\p{Zp}]+$",
                hint: nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema:
    /// agent-definition-v1.schema.json#/properties/credentials/items/properties/choices/items/properties/modelGateway.
    static func checkAgentDefinitionCredentialsItemChoicesItemModelGateway(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "variable":
                c.string(entry.value, child, pattern: "^[A-Z_][A-Z0-9_]{0,63}$", hint: nil)
            default:
                c.unknownKey(
                    entry, child,
                    known: Self.keysAgentDefinitionCredentialsItemChoicesItemModelGateway)
            }
        }
    }

    /// The keys of the object `checkAgentDefinitionCredentialsItemChoicesItemModelGateway` checks.
    static let keysAgentDefinitionCredentialsItemChoicesItemModelGateway: [String] = ["variable"]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema:
    /// agent-definition-v1.schema.json#/properties/credentials/items/properties/choices/items/properties/setup.
    static func checkAgentDefinitionCredentialsItemChoicesItemSetup(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "accountPath":
                c.string(entry.value, child, hint: nil)
            case "expiresAtPath":
                c.string(entry.value, child, hint: nil)
            case "hostCommand":
                checkAgentDefinitionCredentialsItemChoicesItemSetupHostCommand(
                    &c, entry.value, child, nil)
            case "hostFile":
                c.string(entry.value, child, hint: nil)
            case "hostKeychain":
                c.string(entry.value, child, hint: nil)
            case "paste":
                c.boolean(entry.value, child, hint: nil)
            case "tokenPath":
                c.string(entry.value, child, hint: nil)
            case "tokenPrefix":
                c.string(entry.value, child, pattern: "^[ -~]{3,32}$", hint: nil)
            default:
                c.unknownKey(
                    entry, child, known: Self.keysAgentDefinitionCredentialsItemChoicesItemSetup)
            }
        }
    }

    /// The keys of the object `checkAgentDefinitionCredentialsItemChoicesItemSetup` checks.
    static let keysAgentDefinitionCredentialsItemChoicesItemSetup: [String] = [
        "accountPath",
        "expiresAtPath",
        "hostCommand",
        "hostFile",
        "hostKeychain",
        "paste",
        "tokenPath",
        "tokenPrefix",
    ]

    /// Checks a list and each of its items.
    ///
    /// Schema:
    /// agent-definition-v1.schema.json#/properties/credentials/items/properties/choices/items/properties/setup/properties/hostCommand.
    static func checkAgentDefinitionCredentialsItemChoicesItemSetupHostCommand(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index), pattern: "^[^\\p{Cc}\\p{Cf}\\p{Zl}\\p{Zp}]+$",
                hint: nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema:
    /// agent-definition-v1.schema.json#/properties/credentials/items/properties/choices/items/properties/signInFile.
    static func checkAgentDefinitionCredentialsItemChoicesItemSignInFile(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "form":
                c.oneOf(entry.value, child, ["openai-chatgpt-auth"], hint: nil)
            case "path":
                c.string(
                    entry.value, child, pattern: "^[^\\p{Cc}\\p{Cf}\\p{Zl}\\p{Zp}]{1,512}$",
                    hint: nil)
            default:
                c.unknownKey(
                    entry, child,
                    known: Self.keysAgentDefinitionCredentialsItemChoicesItemSignInFile)
            }
        }
        c.requireKeys(["form", "path"], in: node, path)
    }

    /// The keys of the object `checkAgentDefinitionCredentialsItemChoicesItemSignInFile` checks.
    static let keysAgentDefinitionCredentialsItemChoicesItemSignInFile: [String] = ["form", "path"]

    /// Checks a list and each of its items.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/credentials/items/properties/hosts.
    static func checkAgentDefinitionCredentialsItemHosts(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index), pattern: "^[A-Za-z0-9-]+(\\.[A-Za-z0-9-]+)*$",
                hint: nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/files.
    static func checkAgentDefinitionFiles(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "notebook":
                checkAgentDefinitionFilesNotebook(&c, entry.value, child, nil)
            case "ownSubagents":
                c.string(
                    entry.value, child,
                    pattern: "^(?!/)(?!.*(^|/)\\.{0,2}(/|$))[^\\x00-\\x1f]{1,255}$", hint: nil)
            case "servers":
                checkAgentDefinitionFilesServers(&c, entry.value, child, nil)
            case "skill":
                c.string(entry.value, child, hint: nil)
            case "subagents":
                c.string(entry.value, child, hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgentDefinitionFiles)
            }
        }
    }

    /// The keys of the object `checkAgentDefinitionFiles` checks.
    static let keysAgentDefinitionFiles: [String] = [
        "notebook",
        "ownSubagents",
        "servers",
        "skill",
        "subagents",
    ]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/files/properties/notebook.
    static func checkAgentDefinitionFilesNotebook(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "importIn":
                c.string(entry.value, child, hint: nil)
            case "importLine":
                c.string(entry.value, child, pattern: "^.{1,200}$", hint: nil)
            case "path":
                c.string(entry.value, child, hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgentDefinitionFilesNotebook)
            }
        }
        c.requireKeys(["path"], in: node, path)
    }

    /// The keys of the object `checkAgentDefinitionFilesNotebook` checks.
    static let keysAgentDefinitionFilesNotebook: [String] = ["importIn", "importLine", "path"]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/files/properties/servers.
    static func checkAgentDefinitionFilesServers(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "format":
                c.oneOf(entry.value, child, ["json", "toml"], hint: nil)
            case "path":
                c.string(entry.value, child, hint: nil)
            case "table":
                c.string(entry.value, child, pattern: "^[A-Za-z0-9._-]{1,64}$", hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgentDefinitionFilesServers)
            }
        }
        c.requireKeys(["format", "path", "table"], in: node, path)
    }

    /// The keys of the object `checkAgentDefinitionFilesServers` checks.
    static let keysAgentDefinitionFilesServers: [String] = ["format", "path", "table"]

    /// Checks a list and each of its items.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/guests.
    static func checkAgentDefinitionGuests(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.oneOf(item, path.appending(index: index), ["linux", "macos"], hint: nil)
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/home.
    static func checkAgentDefinitionHome(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint, most: 8) else { return }
        for (index, item) in items.enumerated() {
            checkAgentDefinitionHomeItem(&c, item, path.appending(index: index), nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/home/items.
    static func checkAgentDefinitionHomeItem(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "block":
                c.string(entry.value, child, pattern: "^[A-Za-z0-9._-]{1,64}$", hint: nil)
            case "ifArgument":
                c.string(entry.value, child, pattern: ".", hint: nil)
            case "ifVariables":
                checkAgentDefinitionHomeItemIfVariables(&c, entry.value, child, nil)
            case "join":
                c.oneOf(entry.value, child, ["json", "jsonAdds", "block"], hint: nil)
            case "keys":
                checkAgentDefinitionHomeItemKeys(&c, entry.value, child, nil)
            case "path":
                c.string(
                    entry.value, child,
                    pattern: "^(?!/)(?!.*(^|/)\\.{0,2}(/|$))[^\\x00-\\x1f]{1,255}$", hint: nil)
            case "seed":
                c.string(entry.value, child, pattern: "^\\{", hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgentDefinitionHomeItem)
            }
        }
        c.requireKeys(["join", "path"], in: node, path)
    }

    /// The keys of the object `checkAgentDefinitionHomeItem` checks.
    static let keysAgentDefinitionHomeItem: [String] = [
        "block",
        "ifArgument",
        "ifVariables",
        "join",
        "keys",
        "path",
        "seed",
    ]

    /// Checks a list and each of its items.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/home/items/properties/ifVariables.
    static func checkAgentDefinitionHomeItemIfVariables(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index), pattern: "^[A-Za-z0-9._-]{1,64}$", hint: nil)
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/home/items/properties/keys.
    static func checkAgentDefinitionHomeItemKeys(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint, most: 8) else { return }
        for (index, item) in items.enumerated() {
            checkAgentDefinitionHomeItemKeysItem(&c, item, path.appending(index: index), nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/home/items/properties/keys/items.
    static func checkAgentDefinitionHomeItemKeysItem(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "keep":
                checkAgentDefinitionHomeItemKeysItemKeep(&c, entry.value, child, nil)
            case "levels":
                c.integer(entry.value, child, minimum: 1, maximum: 4, hint: nil)
            case "name":
                c.string(entry.value, child, pattern: "^[A-Za-z0-9._-]{1,64}$", hint: nil)
            case "strict":
                c.boolean(entry.value, child, hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgentDefinitionHomeItemKeysItem)
            }
        }
        c.requireKeys(["levels", "name"], in: node, path)
    }

    /// The keys of the object `checkAgentDefinitionHomeItemKeysItem` checks.
    static let keysAgentDefinitionHomeItemKeysItem: [String] = ["keep", "levels", "name", "strict"]

    /// Checks a list and each of its items.
    ///
    /// Schema:
    /// agent-definition-v1.schema.json#/properties/home/items/properties/keys/items/properties/keep.
    static func checkAgentDefinitionHomeItemKeysItemKeep(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index), pattern: "^[A-Za-z0-9._-]{1,64}$", hint: nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/hooks.
    static func checkAgentDefinitionHooks(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "commandRules":
                checkAgentDefinitionHooksCommandRules(&c, entry.value, child, nil)
            case "coversSubagents":
                c.boolean(entry.value, child, hint: nil)
            case "file":
                c.string(entry.value, child, pattern: "^/.*\\.json$", hint: nil)
            case "moments":
                checkAgentDefinitionHooksMoments(&c, entry.value, child, nil)
            case "neverAsks":
                c.string(entry.value, child, pattern: "^[A-Za-z0-9._-]{1,64}$", hint: nil)
            case "payload":
                checkAgentDefinitionHooksPayload(&c, entry.value, child, nil)
            case "tools":
                checkAgentDefinitionHooksTools(&c, entry.value, child, nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgentDefinitionHooks)
            }
        }
        c.requireKeys(["moments"], in: node, path)
    }

    /// The keys of the object `checkAgentDefinitionHooks` checks.
    static let keysAgentDefinitionHooks: [String] = [
        "commandRules",
        "coversSubagents",
        "file",
        "moments",
        "neverAsks",
        "payload",
        "tools",
    ]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/hooks/properties/commandRules.
    static func checkAgentDefinitionHooksCommandRules(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "env":
                c.string(entry.value, child, pattern: "^[A-Za-z0-9._-]{1,64}$", hint: nil)
            case "envPaths":
                checkAgentDefinitionHooksCommandRulesEnvPaths(&c, entry.value, child, nil)
            case "home":
                checkAgentDefinitionHooksCommandRulesHome(&c, entry.value, child, nil)
            case "project":
                checkAgentDefinitionHooksCommandRulesProject(&c, entry.value, child, nil)
            case "system":
                checkAgentDefinitionHooksCommandRulesSystem(&c, entry.value, child, nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgentDefinitionHooksCommandRules)
            }
        }
    }

    /// The keys of the object `checkAgentDefinitionHooksCommandRules` checks.
    static let keysAgentDefinitionHooksCommandRules: [String] = [
        "env",
        "envPaths",
        "home",
        "project",
        "system",
    ]

    /// Checks a list and each of its items.
    ///
    /// Schema:
    /// agent-definition-v1.schema.json#/properties/hooks/properties/commandRules/properties/envPaths.
    static func checkAgentDefinitionHooksCommandRulesEnvPaths(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index),
                pattern: "^(?!/)(?!.*(^|/)\\.{0,2}(/|$))[^\\x00-\\x1f]{1,255}$", hint: nil)
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema:
    /// agent-definition-v1.schema.json#/properties/hooks/properties/commandRules/properties/home.
    static func checkAgentDefinitionHooksCommandRulesHome(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index),
                pattern: "^(?!/)(?!.*(^|/)\\.{0,2}(/|$))[^\\x00-\\x1f]{1,255}$", hint: nil)
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema:
    /// agent-definition-v1.schema.json#/properties/hooks/properties/commandRules/properties/project.
    static func checkAgentDefinitionHooksCommandRulesProject(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index),
                pattern: "^(?!/)(?!.*(^|/)\\.{0,2}(/|$))[^\\x00-\\x1f]{1,255}$", hint: nil)
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema:
    /// agent-definition-v1.schema.json#/properties/hooks/properties/commandRules/properties/system.
    static func checkAgentDefinitionHooksCommandRulesSystem(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index),
                pattern: "^/(?!.*(^|/)\\.{0,2}(/|$))[^\\x00-\\x1f]{1,254}$", hint: nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/hooks/properties/moments.
    static func checkAgentDefinitionHooksMoments(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "afterTool":
                c.string(entry.value, child, pattern: "^[A-Za-z0-9._-]{1,64}$", hint: nil)
            case "beforeTool":
                c.string(entry.value, child, pattern: "^[A-Za-z0-9._-]{1,64}$", hint: nil)
            case "prompt":
                c.string(entry.value, child, pattern: "^[A-Za-z0-9._-]{1,64}$", hint: nil)
            case "turnEnd":
                c.string(entry.value, child, pattern: "^[A-Za-z0-9._-]{1,64}$", hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgentDefinitionHooksMoments)
            }
        }
    }

    /// The keys of the object `checkAgentDefinitionHooksMoments` checks.
    static let keysAgentDefinitionHooksMoments: [String] = [
        "afterTool",
        "beforeTool",
        "prompt",
        "turnEnd",
    ]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/hooks/properties/payload.
    static func checkAgentDefinitionHooksPayload(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "cwd":
                c.string(
                    entry.value, child,
                    pattern: "^[A-Za-z0-9_-]{1,64}(\\.[A-Za-z0-9_-]{1,64}){0,7}$", hint: nil)
            case "event":
                c.string(
                    entry.value, child,
                    pattern: "^[A-Za-z0-9_-]{1,64}(\\.[A-Za-z0-9_-]{1,64}){0,7}$", hint: nil)
            case "input":
                c.string(
                    entry.value, child,
                    pattern: "^[A-Za-z0-9_-]{1,64}(\\.[A-Za-z0-9_-]{1,64}){0,7}$", hint: nil)
            case "mode":
                c.string(
                    entry.value, child,
                    pattern: "^[A-Za-z0-9_-]{1,64}(\\.[A-Za-z0-9_-]{1,64}){0,7}$", hint: nil)
            case "output":
                c.string(
                    entry.value, child,
                    pattern: "^[A-Za-z0-9_-]{1,64}(\\.[A-Za-z0-9_-]{1,64}){0,7}$", hint: nil)
            case "session":
                c.string(
                    entry.value, child,
                    pattern: "^[A-Za-z0-9_-]{1,64}(\\.[A-Za-z0-9_-]{1,64}){0,7}$", hint: nil)
            case "subagentId":
                c.string(
                    entry.value, child,
                    pattern: "^[A-Za-z0-9_-]{1,64}(\\.[A-Za-z0-9_-]{1,64}){0,7}$", hint: nil)
            case "subagentType":
                c.string(
                    entry.value, child,
                    pattern: "^[A-Za-z0-9_-]{1,64}(\\.[A-Za-z0-9_-]{1,64}){0,7}$", hint: nil)
            case "tool":
                c.string(
                    entry.value, child,
                    pattern: "^[A-Za-z0-9_-]{1,64}(\\.[A-Za-z0-9_-]{1,64}){0,7}$", hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgentDefinitionHooksPayload)
            }
        }
    }

    /// The keys of the object `checkAgentDefinitionHooksPayload` checks.
    static let keysAgentDefinitionHooksPayload: [String] = [
        "cwd",
        "event",
        "input",
        "mode",
        "output",
        "session",
        "subagentId",
        "subagentType",
        "tool",
    ]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/hooks/properties/tools.
    static func checkAgentDefinitionHooksTools(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "read":
                c.string(entry.value, child, pattern: "^[A-Za-z0-9._-]{1,64}$", hint: nil)
            case "servers":
                c.string(entry.value, child, pattern: "^[A-Za-z0-9._-]{1,64}$", hint: nil)
            case "shell":
                c.string(entry.value, child, pattern: "^[A-Za-z0-9._-]{1,64}$", hint: nil)
            case "subagent":
                c.string(entry.value, child, pattern: "^[A-Za-z0-9._-]{1,64}$", hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgentDefinitionHooksTools)
            }
        }
    }

    /// The keys of the object `checkAgentDefinitionHooksTools` checks.
    static let keysAgentDefinitionHooksTools: [String] = ["read", "servers", "shell", "subagent"]

    /// Checks a list and each of its items.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/importFromHost.
    static func checkAgentDefinitionImportFromHost(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index),
                pattern: "^~/(?!/)(?!.*(^|/)\\.{1,2}(/|$))[^\\x00-\\x1f]+$", hint: nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/install.
    static func checkAgentDefinitionInstall(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "script":
                c.string(entry.value, child, pattern: "\\S", hint: nil)
            case "verify":
                c.string(entry.value, child, pattern: "\\S", hint: nil)
            case "version":
                c.string(entry.value, child, pattern: "\\S", hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgentDefinitionInstall)
            }
        }
        c.requireKeys(["script", "verify", "version"], in: node, path)
    }

    /// The keys of the object `checkAgentDefinitionInstall` checks.
    static let keysAgentDefinitionInstall: [String] = ["script", "verify", "version"]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/launch.
    static func checkAgentDefinitionLaunch(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "argv":
                checkAgentDefinitionLaunchArgv(&c, entry.value, child, nil)
            case "continueArgs":
                checkAgentDefinitionLaunchContinueArgs(&c, entry.value, child, nil)
            case "effortArgs":
                checkAgentDefinitionLaunchEffortArgs(&c, entry.value, child, nil)
            case "effortLevels":
                checkAgentDefinitionLaunchEffortLevels(&c, entry.value, child, nil)
            case "environment":
                checkAgentDefinitionLaunchEnvironment(&c, entry.value, child, nil)
            case "headless":
                checkAgentDefinitionLaunchHeadless(&c, entry.value, child, nil)
            case "modelArgs":
                checkAgentDefinitionLaunchModelArgs(&c, entry.value, child, nil)
            case "modelList":
                c.string(entry.value, child, pattern: "^[a-z][a-z0-9-]{0,63}$", hint: nil)
            case "models":
                checkAgentDefinitionLaunchModels(&c, entry.value, child, nil)
            case "promptArgs":
                checkAgentDefinitionLaunchPromptArgs(&c, entry.value, child, nil)
            case "resumeArgs":
                checkAgentDefinitionLaunchResumeArgs(&c, entry.value, child, nil)
            case "rootEnv":
                checkAgentDefinitionLaunchRootEnv(&c, entry.value, child, nil)
            case "skipPermissionsArgs":
                checkAgentDefinitionLaunchSkipPermissionsArgs(&c, entry.value, child, nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgentDefinitionLaunch)
            }
        }
        c.requireKeys(["argv"], in: node, path)
    }

    /// The keys of the object `checkAgentDefinitionLaunch` checks.
    static let keysAgentDefinitionLaunch: [String] = [
        "argv",
        "continueArgs",
        "effortArgs",
        "effortLevels",
        "environment",
        "headless",
        "modelArgs",
        "modelList",
        "models",
        "promptArgs",
        "resumeArgs",
        "rootEnv",
        "skipPermissionsArgs",
    ]

    /// Checks a list and each of its items.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/launch/properties/argv.
    static func checkAgentDefinitionLaunchArgv(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(item, path.appending(index: index), pattern: ".", hint: nil)
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/launch/properties/continueArgs.
    static func checkAgentDefinitionLaunchContinueArgs(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(item, path.appending(index: index), pattern: ".", hint: nil)
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/launch/properties/effortArgs.
    static func checkAgentDefinitionLaunchEffortArgs(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(item, path.appending(index: index), pattern: ".", hint: nil)
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/launch/properties/effortLevels.
    static func checkAgentDefinitionLaunchEffortLevels(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index),
                pattern: "^[A-Za-z0-9._\\[\\]][A-Za-z0-9._\\[\\]-]{0,63}$", hint: nil)
        }
    }

    /// Checks a map: its keys and each of its values.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/launch/properties/environment.
    static func checkAgentDefinitionLaunchEnvironment(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            c.string(entry.value, child, hint: nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/launch/properties/headless.
    static func checkAgentDefinitionLaunchHeadless(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "argv":
                checkAgentDefinitionLaunchHeadlessArgv(&c, entry.value, child, nil)
            case "refusesWithoutAnswer":
                c.boolean(entry.value, child, hint: nil)
            case "result":
                c.string(entry.value, child, pattern: "^[a-z][a-z0-9-]{0,63}$", hint: nil)
            case "skipPermissionsArgs":
                checkAgentDefinitionLaunchHeadlessSkipPermissionsArgs(&c, entry.value, child, nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgentDefinitionLaunchHeadless)
            }
        }
        c.requireKeys(["argv", "result"], in: node, path)
    }

    /// The keys of the object `checkAgentDefinitionLaunchHeadless` checks.
    static let keysAgentDefinitionLaunchHeadless: [String] = [
        "argv",
        "refusesWithoutAnswer",
        "result",
        "skipPermissionsArgs",
    ]

    /// Checks a list and each of its items.
    ///
    /// Schema:
    /// agent-definition-v1.schema.json#/properties/launch/properties/headless/properties/argv.
    static func checkAgentDefinitionLaunchHeadlessArgv(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(item, path.appending(index: index), pattern: ".", hint: nil)
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema:
    /// agent-definition-v1.schema.json#/properties/launch/properties/headless/properties/skipPermissionsArgs.
    static func checkAgentDefinitionLaunchHeadlessSkipPermissionsArgs(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(item, path.appending(index: index), pattern: ".", hint: nil)
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/launch/properties/modelArgs.
    static func checkAgentDefinitionLaunchModelArgs(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(item, path.appending(index: index), pattern: ".", hint: nil)
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/launch/properties/models.
    static func checkAgentDefinitionLaunchModels(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index),
                pattern: "^[A-Za-z0-9._\\[\\]][A-Za-z0-9._\\[\\]-]{0,63}$", hint: nil)
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/launch/properties/promptArgs.
    static func checkAgentDefinitionLaunchPromptArgs(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(item, path.appending(index: index), pattern: ".", hint: nil)
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/launch/properties/resumeArgs.
    static func checkAgentDefinitionLaunchResumeArgs(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(item, path.appending(index: index), hint: nil)
        }
    }

    /// Checks a map: its keys and each of its values.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/launch/properties/rootEnv.
    static func checkAgentDefinitionLaunchRootEnv(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            c.string(entry.value, child, hint: nil)
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/launch/properties/skipPermissionsArgs.
    static func checkAgentDefinitionLaunchSkipPermissionsArgs(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(item, path.appending(index: index), hint: nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/mcp.
    static func checkAgentDefinitionMcp(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "onMac":
                checkAgentDefinitionMcpOnMac(&c, entry.value, child, nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgentDefinitionMcp)
            }
        }
    }

    /// The keys of the object `checkAgentDefinitionMcp` checks.
    static let keysAgentDefinitionMcp: [String] = ["onMac"]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/mcp/properties/onMac.
    static func checkAgentDefinitionMcpOnMac(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "key":
                c.string(entry.value, child, pattern: "^[A-Za-z0-9._-]{1,64}$", hint: nil)
            case "path":
                c.string(entry.value, child, pattern: "^.{1,255}$", hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgentDefinitionMcpOnMac)
            }
        }
        c.requireKeys(["key", "path"], in: node, path)
    }

    /// The keys of the object `checkAgentDefinitionMcpOnMac` checks.
    static let keysAgentDefinitionMcpOnMac: [String] = ["key", "path"]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/models.
    static func checkAgentDefinitionModels(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "idPrefix":
                c.string(entry.value, child, pattern: "^[a-z]{1,16}-$", hint: nil)
            case "prices":
                checkAgentDefinitionModelsPrices(&c, entry.value, child, nil)
            case "pricesReadOn":
                c.string(entry.value, child, pattern: "^.{1,32}$", hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgentDefinitionModels)
            }
        }
    }

    /// The keys of the object `checkAgentDefinitionModels` checks.
    static let keysAgentDefinitionModels: [String] = ["idPrefix", "prices", "pricesReadOn"]

    /// Checks a list and each of its items.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/models/properties/prices.
    static func checkAgentDefinitionModelsPrices(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            checkAgentDefinitionModelsPricesItem(&c, item, path.appending(index: index), nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/models/properties/prices/items.
    static func checkAgentDefinitionModelsPricesItem(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "alias":
                c.string(entry.value, child, pattern: "^[a-z]{1,24}$", hint: nil)
            case "cacheRead":
                c.number(entry.value, child, minimum: 0.0, hint: nil)
            case "cacheWrite":
                c.number(entry.value, child, minimum: 0.0, hint: nil)
            case "ids":
                checkAgentDefinitionModelsPricesItemIds(&c, entry.value, child, nil)
            case "input":
                c.number(entry.value, child, minimum: 0.0, hint: nil)
            case "longCacheRead":
                c.number(entry.value, child, minimum: 0.0, hint: nil)
            case "longCacheWrite":
                c.number(entry.value, child, minimum: 0.0, hint: nil)
            case "longFrom":
                c.integer(entry.value, child, minimum: 1, hint: nil)
            case "longInput":
                c.number(entry.value, child, minimum: 0.0, hint: nil)
            case "longOutput":
                c.number(entry.value, child, minimum: 0.0, hint: nil)
            case "output":
                c.number(entry.value, child, minimum: 0.0, hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgentDefinitionModelsPricesItem)
            }
        }
        c.requireKeys(["cacheRead", "cacheWrite", "ids", "input", "output"], in: node, path)
    }

    /// The keys of the object `checkAgentDefinitionModelsPricesItem` checks.
    static let keysAgentDefinitionModelsPricesItem: [String] = [
        "alias",
        "cacheRead",
        "cacheWrite",
        "ids",
        "input",
        "longCacheRead",
        "longCacheWrite",
        "longFrom",
        "longInput",
        "longOutput",
        "output",
    ]

    /// Checks a list and each of its items.
    ///
    /// Schema:
    /// agent-definition-v1.schema.json#/properties/models/properties/prices/items/properties/ids.
    static func checkAgentDefinitionModelsPricesItemIds(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(
                item, path.appending(index: index), pattern: "^[a-z0-9][a-z0-9.-]{0,63}$",
                hint: nil)
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/persist.
    static func checkAgentDefinitionPersist(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(item, path.appending(index: index), hint: nil)
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/rules.
    static func checkAgentDefinitionRules(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(item, path.appending(index: index), pattern: "^[a-z0-9][a-z0-9-]*$", hint: nil)
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/serverTools.
    static func checkAgentDefinitionServerTools(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(item, path.appending(index: index), hint: nil)
        }
    }

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/sessions.
    static func checkAgentDefinitionSessions(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "pattern":
                c.string(entry.value, child, pattern: "\\{session\\}", hint: nil)
            case "root":
                c.string(
                    entry.value, child, pattern: "^~/(?!/)(?!.*(^|/)\\.{1,2}(/|$))[^\\x00-\\x1f]+$",
                    hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysAgentDefinitionSessions)
            }
        }
        c.requireKeys(["pattern", "root"], in: node, path)
    }

    /// The keys of the object `checkAgentDefinitionSessions` checks.
    static let keysAgentDefinitionSessions: [String] = ["pattern", "root"]

    /// Checks a list and each of its items.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/turnEnd.
    static func checkAgentDefinitionTurnEnd(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.string(item, path.appending(index: index), hint: nil)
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
                _ = c.mapping(entry.value, child, nil)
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
            case "access":
                checkGlobalAccess(&c, entry.value, child, nil)
            case "advanced":
                checkGlobalAdvanced(&c, entry.value, child, nil)
            case "agents":
                checkGlobalAgents(&c, entry.value, child, nil)
            case "app":
                checkGlobalApp(&c, entry.value, child, nil)
            case "desktop":
                checkGlobalDesktop(&c, entry.value, child, nil)
            case "features":
                checkGlobalFeatures(&c, entry.value, child, nil)
            case "images":
                checkGlobalImages(&c, entry.value, child, nil)
            case "integrations":
                checkGlobalIntegrations(&c, entry.value, child, nil)
            case "kind":
                c.constant(entry.value, child, .string("Global"), hint: nil)
            case "log":
                checkGlobalLog(&c, entry.value, child, nil)
            case "mcp":
                checkDefsMcp(&c, entry.value, child, nil)
            case "run":
                checkDefsRun(&c, entry.value, child, nil)
            case "schema":
                c.integer(entry.value, child, minimum: 0, maximum: 1, hint: nil)
            case "security":
                checkGlobalSecurity(&c, entry.value, child, nil)
            case "server":
                checkGlobalServer(&c, entry.value, child, nil)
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
        "access",
        "advanced",
        "agents",
        "app",
        "desktop",
        "features",
        "images",
        "integrations",
        "kind",
        "log",
        "mcp",
        "run",
        "schema",
        "security",
        "server",
        "storage",
        "vm",
    ]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: config-global-v1.schema.json#/properties/access.
    static func checkGlobalAccess(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "answerTimeoutSeconds":
                guard c.permits(entry, child, [.global]) else { continue }
                c.integer(entry.value, child, minimum: 30, maximum: 120, hint: nil)
            case "answers":
                guard c.permits(entry, child, [.global]) else { continue }
                checkGlobalAccessAnswers(&c, entry.value, child, nil)
            case "kinds":
                guard c.permits(entry, child, [.global]) else { continue }
                checkGlobalAccessKinds(&c, entry.value, child, nil)
            default:
                c.unknownKey(entry, child, known: Self.keysGlobalAccess)
            }
        }
    }

    /// The keys of the object `checkGlobalAccess` checks.
    static let keysGlobalAccess: [String] = ["answerTimeoutSeconds", "answers", "kinds"]

    /// Checks a list and each of its items.
    ///
    /// Schema: config-global-v1.schema.json#/properties/access/properties/answers.
    static func checkGlobalAccessAnswers(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.oneOf(item, path.appending(index: index), ["once", "session", "project"], hint: nil)
        }
    }

    /// Checks a list and each of its items.
    ///
    /// Schema: config-global-v1.schema.json#/properties/access/properties/kinds.
    static func checkGlobalAccessKinds(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let items = c.sequence(node, path, hint) else { return }
        for (index, item) in items.enumerated() {
            c.oneOf(
                item, path.appending(index: index),
                ["host", "port", "folder", "root", "ssh", "path", "key"], hint: nil)
        }
    }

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
            case "unlockMinutes":
                guard c.permits(entry, child, [.global]) else { continue }
                c.integer(entry.value, child, minimum: 0, maximum: 60, hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysGlobalApp)
            }
        }
    }

    /// The keys of the object `checkGlobalApp` checks.
    static let keysGlobalApp: [String] = [
        "banner",
        "launchAtLogin",
        "menuBarIcon",
        "terminalApp",
        "unlockMinutes",
    ]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: config-global-v1.schema.json#/properties/desktop.
    static func checkGlobalDesktop(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "idleMinutes":
                guard c.permits(entry, child, [.global]) else { continue }
                c.integer(entry.value, child, minimum: 5, maximum: 480, hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysGlobalDesktop)
            }
        }
    }

    /// The keys of the object `checkGlobalDesktop` checks.
    static let keysGlobalDesktop: [String] = ["idleMinutes"]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: config-global-v1.schema.json#/properties/features.
    static func checkGlobalFeatures(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "browser":
                guard c.permits(entry, child, [.global]) else { continue }
                c.boolean(entry.value, child, hint: nil)
            case "containers":
                guard c.permits(entry, child, [.global]) else { continue }
                c.boolean(entry.value, child, hint: nil)
            case "contextFiles":
                guard c.permits(entry, child, [.global]) else { continue }
                c.boolean(entry.value, child, hint: nil)
            case "customImages":
                guard c.permits(entry, child, [.global]) else { continue }
                c.boolean(entry.value, child, hint: nil)
            case "desktopSSH":
                guard c.permits(entry, child, [.global]) else { continue }
                c.boolean(entry.value, child, hint: nil)
            case "memory":
                guard c.permits(entry, child, [.global]) else { continue }
                c.boolean(entry.value, child, hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysGlobalFeatures)
            }
        }
    }

    /// The keys of the object `checkGlobalFeatures` checks.
    static let keysGlobalFeatures: [String] = [
        "browser",
        "containers",
        "contextFiles",
        "customImages",
        "desktopSSH",
        "memory",
    ]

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
            case "containerCacheLimitGiB":
                guard c.permits(entry, child, [.global]) else { continue }
                c.integer(entry.value, child, minimum: 1, hint: nil)
            case "keepVersions":
                guard c.permits(entry, child, [.global]) else { continue }
                c.integer(entry.value, child, minimum: 1, hint: nil)
            case "maxAgeDays":
                guard c.permits(entry, child, [.global]) else { continue }
                c.integer(entry.value, child, minimum: 1, hint: nil)
            case "sessionIdleMinutes":
                guard c.permits(entry, child, [.global]) else { continue }
                c.integer(entry.value, child, minimum: 15, maximum: 480, hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysGlobalImages)
            }
        }
    }

    /// The keys of the object `checkGlobalImages` checks.
    static let keysGlobalImages: [String] = [
        "autoRebuild",
        "concurrentBuilds",
        "containerCacheLimitGiB",
        "keepVersions",
        "maxAgeDays",
        "sessionIdleMinutes",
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
            case "trace":
                guard c.permits(entry, child, [.global]) else { continue }
                c.oneOf(entry.value, child, ["off", "facts", "content"], hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysGlobalIntegrations)
            }
        }
    }

    /// The keys of the object `checkGlobalIntegrations` checks.
    static let keysGlobalIntegrations: [String] = ["otlpEndpoint", "trace"]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: config-global-v1.schema.json#/properties/log.
    static func checkGlobalLog(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "heartbeatSeconds":
                guard c.permits(entry, child, [.global]) else { continue }
                c.integer(entry.value, child, minimum: 15, maximum: 600, hint: nil)
            case "sealPolicy":
                guard c.permits(entry, child, [.global]) else { continue }
                c.oneOf(entry.value, child, ["hybrid", "pq"], hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysGlobalLog)
            }
        }
    }

    /// The keys of the object `checkGlobalLog` checks.
    static let keysGlobalLog: [String] = ["heartbeatSeconds", "sealPolicy"]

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
    /// Schema: config-global-v1.schema.json#/properties/server.
    static func checkGlobalServer(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "address":
                guard c.permits(entry, child, [.global]) else { continue }
                c.string(entry.value, child, hint: "write the https address of a server of Aviary")
            case "clientId":
                guard c.permits(entry, child, [.global]) else { continue }
                c.string(
                    entry.value, child, pattern: "^[A-Za-z0-9_-]{1,128}$",
                    hint: "write the client id the server gave you: letters, digits, _ and -")
            default:
                c.unknownKey(entry, child, known: Self.keysGlobalServer)
            }
        }
    }

    /// The keys of the object `checkGlobalServer` checks.
    static let keysGlobalServer: [String] = ["address", "clientId"]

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
            case "freeSpacePauseGB":
                guard c.permits(entry, child, [.global]) else { continue }
                c.integer(entry.value, child, minimum: 2, maximum: 200, hint: nil)
            case "freeSpaceStartGB":
                guard c.permits(entry, child, [.global]) else { continue }
                c.integer(entry.value, child, minimum: 5, maximum: 500, hint: nil)
            case "memoryBudgetPercent":
                guard c.permits(entry, child, [.global]) else { continue }
                c.integer(
                    entry.value, child, minimum: 25, maximum: 90, hint: "use a value from 25 to 90")
            case "profiles":
                guard c.permits(entry, child, [.global]) else { continue }
                checkGlobalVmProfiles(&c, entry.value, child, nil)
            case "standbyIdleSeconds":
                guard c.permits(entry, child, [.global]) else { continue }
                c.integer(entry.value, child, minimum: 30, maximum: 3600, hint: nil)
            case "warm":
                checkGlobalVmWarm(&c, entry.value, child, nil)
            default:
                c.unknownKey(entry, child, known: Self.keysGlobalVm)
            }
        }
    }

    /// The keys of the object `checkGlobalVm` checks.
    static let keysGlobalVm: [String] = [
        "freeSpacePauseGB",
        "freeSpaceStartGB",
        "memoryBudgetPercent",
        "profiles",
        "standbyIdleSeconds",
        "warm",
    ]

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
    /// Schema: config-policy-v1.schema.json#.
    static func checkPolicy(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "allow":
                _ = c.mapping(entry.value, child, nil)
            case "defaults":
                checkPolicyDefaults(&c, entry.value, child, nil)
            case "force":
                checkPolicyForce(&c, entry.value, child, nil)
            case "id":
                c.string(
                    entry.value, child, pattern: "^[a-z0-9-]{1,63}$",
                    hint: "use lower case letters, digits and -, 1 to 63 characters")
            case "kind":
                c.constant(entry.value, child, .string("Policy"), hint: nil)
            case "schema":
                c.integer(entry.value, child, minimum: 0, maximum: 1, hint: nil)
            case "version":
                c.integer(entry.value, child, minimum: 1, hint: "use a whole number of 1 or more")
            default:
                c.unknownKey(entry, child, known: Self.keysPolicy)
            }
        }
        c.requireKeys(["id", "kind", "schema", "version"], in: node, path)
    }

    /// The keys of the object `checkPolicy` checks.
    static let keysPolicy: [String] = [
        "allow",
        "defaults",
        "force",
        "id",
        "kind",
        "schema",
        "version",
    ]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: config-policy-v1.schema.json#/properties/defaults.
    static func checkPolicyDefaults(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "access":
                checkGlobalAccess(&c, entry.value, child, nil)
            case "advanced":
                checkGlobalAdvanced(&c, entry.value, child, nil)
            case "agents":
                checkGlobalAgents(&c, entry.value, child, nil)
            case "app":
                checkGlobalApp(&c, entry.value, child, nil)
            case "desktop":
                checkGlobalDesktop(&c, entry.value, child, nil)
            case "failClosed":
                c.boolean(entry.value, child, hint: nil)
            case "features":
                checkGlobalFeatures(&c, entry.value, child, nil)
            case "image":
                checkDefsImage(&c, entry.value, child, nil)
            case "images":
                checkGlobalImages(&c, entry.value, child, nil)
            case "integrations":
                checkGlobalIntegrations(&c, entry.value, child, nil)
            case "log":
                checkGlobalLog(&c, entry.value, child, nil)
            case "mcp":
                checkDefsMcp(&c, entry.value, child, nil)
            case "run":
                checkDefsRun(&c, entry.value, child, nil)
            case "security":
                checkGlobalSecurity(&c, entry.value, child, nil)
            case "server":
                checkGlobalServer(&c, entry.value, child, nil)
            case "storage":
                checkGlobalStorage(&c, entry.value, child, nil)
            case "vm":
                checkGlobalVm(&c, entry.value, child, nil)
            default:
                c.unknownKey(entry, child, known: Self.keysPolicyDefaults)
            }
        }
    }

    /// The keys of the object `checkPolicyDefaults` checks.
    static let keysPolicyDefaults: [String] = [
        "access",
        "advanced",
        "agents",
        "app",
        "desktop",
        "failClosed",
        "features",
        "image",
        "images",
        "integrations",
        "log",
        "mcp",
        "run",
        "security",
        "server",
        "storage",
        "vm",
    ]

    /// Checks a closed object: its keys, its required keys, its values.
    ///
    /// Schema: config-policy-v1.schema.json#/properties/force.
    static func checkPolicyForce(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "access":
                checkGlobalAccess(&c, entry.value, child, nil)
            case "advanced":
                checkGlobalAdvanced(&c, entry.value, child, nil)
            case "agents":
                checkGlobalAgents(&c, entry.value, child, nil)
            case "app":
                checkGlobalApp(&c, entry.value, child, nil)
            case "desktop":
                checkGlobalDesktop(&c, entry.value, child, nil)
            case "failClosed":
                c.boolean(entry.value, child, hint: nil)
            case "features":
                checkGlobalFeatures(&c, entry.value, child, nil)
            case "image":
                checkDefsImage(&c, entry.value, child, nil)
            case "images":
                checkGlobalImages(&c, entry.value, child, nil)
            case "integrations":
                checkGlobalIntegrations(&c, entry.value, child, nil)
            case "log":
                checkGlobalLog(&c, entry.value, child, nil)
            case "mcp":
                checkDefsMcp(&c, entry.value, child, nil)
            case "run":
                checkDefsRun(&c, entry.value, child, nil)
            case "security":
                checkGlobalSecurity(&c, entry.value, child, nil)
            case "server":
                checkGlobalServer(&c, entry.value, child, nil)
            case "storage":
                checkGlobalStorage(&c, entry.value, child, nil)
            case "vm":
                checkGlobalVm(&c, entry.value, child, nil)
            default:
                c.unknownKey(entry, child, known: Self.keysPolicyForce)
            }
        }
    }

    /// The keys of the object `checkPolicyForce` checks.
    static let keysPolicyForce: [String] = [
        "access",
        "advanced",
        "agents",
        "app",
        "desktop",
        "failClosed",
        "features",
        "image",
        "images",
        "integrations",
        "log",
        "mcp",
        "run",
        "security",
        "server",
        "storage",
        "vm",
    ]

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
            case "failClosed":
                c.boolean(entry.value, child, hint: nil)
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
        "failClosed",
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
            case "keepRunning":
                guard c.permits(entry, child, [.project, .run]) else { continue }
                c.boolean(entry.value, child, hint: nil)
            case "maxMinutes":
                guard c.permits(entry, child, [.global, .project]) else { continue }
                c.integer(entry.value, child, minimum: 1, maximum: 1440, hint: nil)
            case "maxModelCalls":
                guard c.permits(entry, child, [.global, .project]) else { continue }
                c.integer(entry.value, child, minimum: 1, maximum: 1_000_000, hint: nil)
            case "network":
                checkDefsRunNetwork(&c, entry.value, child, nil)
            case "ports":
                guard c.permits(entry, child, [.project, .run]) else { continue }
                checkDefsRunPorts(&c, entry.value, child, nil)
            case "profile":
                c.oneOf(
                    entry.value, child, ["strict", "open-network", "direct", "full-access"],
                    hint: "use strict or open-network")
            case "restart":
                guard c.permits(entry, child, [.project, .run]) else { continue }
                c.oneOf(entry.value, child, ["after-restart", "always", "never"], hint: nil)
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
        "keepRunning",
        "maxMinutes",
        "maxModelCalls",
        "network",
        "ports",
        "profile",
        "restart",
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
            case "fold":
                guard c.permits(entry, child, [.global, .project]) else { continue }
                c.oneOf(
                    entry.value, child, ["off", "rules", "model"], hint: "use off, rules or model")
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
            case "modelGateway":
                checkDefsRunAgentModelGateway(&c, entry.value, child, nil)
            case "signIn":
                c.string(entry.value, child, pattern: "^[a-z0-9-]{1,32}$", hint: nil)
            case "skipPermissions":
                guard c.permits(entry, child, [.agent, .project]) else { continue }
                c.boolean(entry.value, child, hint: nil)
            case "subagents":
                guard c.permits(entry, child, [.global, .project]) else { continue }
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
        "fold",
        "hookSet",
        "importSettings",
        "mcp",
        "model",
        "modelGateway",
        "signIn",
        "skipPermissions",
        "subagents",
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
    /// Schema: defs-v1.schema.json#/$defs/run/properties/agent/properties/modelGateway.
    static func checkDefsRunAgentModelGateway(
        _ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?
    ) {
        guard let entries = c.mapping(node, path, hint) else { return }
        for entry in entries {
            let child = path.appending(key: entry.key)
            switch entry.key {
            case "address":
                guard c.permits(entry, child, [.global, .run]) else { continue }
                c.string(
                    entry.value, child,
                    pattern:
                        "^https://[a-z0-9][a-z0-9-]{0,62}([.][a-z0-9][a-z0-9-]{0,62}){1,8}(/[A-Za-z0-9._~-]{1,64}){0,8}$",
                    hint: nil)
            case "ceiling":
                guard c.permits(entry, child, [.global, .project, .run]) else { continue }
                c.integer(entry.value, child, minimum: 1, maximum: 1_000_000_000_000, hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysDefsRunAgentModelGateway)
            }
        }
    }

    /// The keys of the object `checkDefsRunAgentModelGateway` checks.
    static let keysDefsRunAgentModelGateway: [String] = ["address", "ceiling"]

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
            case "sift":
                guard c.permits(entry, child, [.global, .project, .run]) else { continue }
                c.oneOf(entry.value, child, ["off", "cap", "smart"], hint: nil)
            default:
                c.unknownKey(entry, child, known: Self.keysDefsRunContext)
            }
        }
    }

    /// The keys of the object `checkDefsRunContext` checks.
    static let keysDefsRunContext: [String] = ["sift"]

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
            case "syncFromMac":
                guard c.permits(entry, child, [.global, .project, .run]) else { continue }
                c.boolean(entry.value, child, hint: nil)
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
    static let keysDefsRunFilesystem: [String] = [
        "direct",
        "mode",
        "syncFromMac",
        "vmLocal",
        "volumes",
    ]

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
