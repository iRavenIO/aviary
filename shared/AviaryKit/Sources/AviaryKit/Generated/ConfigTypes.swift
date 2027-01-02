// Generated from schemas/ by aviary-schemagen (tools/schemagen). Do not edit.
// Change a schema, then run `make schemas-write`; `make schemas` fails while this
// file differs from what the schemas generate.

// MARK: - Support types

/// A configuration file kind.
public enum ConfigKind: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case agent = "Agent"
    case baseImage = "BaseImage"
    case global = "Global"
    case policy = "Policy"
    case project = "Project"
}

/// One key path of a configuration kind, as the schemas define it.
public struct ConfigKeyInfo: Sendable, Equatable, Hashable {
    /// The key class: image keys are build settings, run keys run settings.
    public enum KeyClass: String, Sendable, Equatable, Hashable, CaseIterable {
        case run
        case image
    }

    /// `x-aviary-policy`: whether a policy document may name the key.
    public enum PolicyClass: String, Sendable, Equatable, Hashable, CaseIterable {
        /// A policy may force it, default it or allow values for it.
        case policy
        /// The person's own setting; a policy that names it is refused.
        case preference
    }

    /// `x-aviary-merge`: how a policy's list combines with the levels below it.
    public enum MergeRule: String, Sendable, Equatable, Hashable, CaseIterable {
        /// The policy's entries are always present and cannot be removed.
        case add
        /// Under `allow`, every entry of a lower level must match a pattern.
        case ceiling
        /// The policy's list is the list.
        case replace
    }

    /// `x-aviary-applies`: where the key has a meaning.
    public enum Applies: String, Sendable, Equatable, Hashable, CaseIterable {
        /// Only for a run on this Mac.
        case mac
        /// Only for a run on a cluster.
        case cluster
        case both
    }

    /// `x-aviary-part`: which runs have the key.
    public enum Part: String, Sendable, Equatable, Hashable, CaseIterable {
        /// Every run.
        case run
        /// Only a run of an agent; a run of a plain command folds no such key.
        case agent
    }

    /// `x-aviary-order`: which of two values of the key is the stricter one.
    public enum Order: Sendable, Equatable, Hashable {
        /// No value is known to be stricter than another one.
        case none
        /// The lower number or size.
        case lower
        /// The higher number.
        case higher
        /// The list that holds every entry of the other one and more.
        case more
        /// The list whose entries are all in the other one.
        case fewer
        /// Chains of values, each from the strictest to the most open. Two values that
        /// stand in no chain together have no order.
        case chains([[JSONValue]])
    }

    /// A level that may set the key.
    public enum Level: String, Sendable, Equatable, Hashable, CaseIterable {
        case global = "G"
        case agent = "A"
        case project = "P"
        case run = "R"
    }

    /// The dotted key path, such as `run.network.mode`; `*` stands for any key of a map.
    public let path: String
    /// `x-aviary-class`, or nil for keys outside the run and image sections.
    public let keyClass: KeyClass?
    /// `x-aviary-levels`, in the order G, A, P, R; empty when the schema gives none.
    public let levels: [Level]
    /// The schema's `default`, or nil when it gives none.
    public let defaultValue: JSONValue?
    /// `x-aviary-hint`, the fix hint of a validation error.
    public let hint: String?
    /// `x-aviary-policy`, or nil for keys that are identity or structure.
    public let policyClass: PolicyClass?
    /// `x-aviary-merge`, or nil for keys that are not lists of class policy.
    public let merge: MergeRule?
    /// `x-aviary-applies`; every key of class policy has one, no other key does.
    public let applies: Applies?
    /// `x-aviary-part`, as `applies`.
    public let part: Part?
    /// `x-aviary-order`, as `applies`.
    public let order: Order?
    /// `x-aviary-order-why`: one line on why the order holds, or why there is none.
    public let orderReason: String?
    /// `x-aviary-title`: the short title of the key in the settings pages.
    public let title: String?
    /// `x-aviary-group`: the group of the key, one name of `RunSettingGroupName`.
    public let group: String?
    /// `x-aviary-help`: one line saying what the key does and its effect.
    public let help: String?

    public init(
        path: String,
        keyClass: KeyClass?,
        levels: [Level],
        defaultValue: JSONValue?,
        hint: String?,
        policyClass: PolicyClass? = nil,
        merge: MergeRule? = nil,
        applies: Applies? = nil,
        part: Part? = nil,
        order: Order? = nil,
        orderReason: String? = nil,
        title: String? = nil,
        group: String? = nil,
        help: String? = nil
    ) {
        self.path = path
        self.keyClass = keyClass
        self.levels = levels
        self.defaultValue = defaultValue
        self.hint = hint
        self.policyClass = policyClass
        self.merge = merge
        self.applies = applies
        self.part = part
        self.order = order
        self.orderReason = orderReason
        self.title = title
        self.group = group
        self.help = help
    }
}

/// An object whose members the schema leaves open (`additionalProperties: true`), such as
/// the `definition` of an Agent file. Its members stay untyped JSON.
public struct ConfigOpenObject: Codable, Sendable, Equatable, Hashable {
    public var members: [String: JSONValue]

    public init(members: [String: JSONValue] = [:]) {
        self.members = members
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: ConfigMemberKey.self)
        var members: [String: JSONValue] = [:]
        for key in container.allKeys {
            members[key.stringValue] = try container.decode(ConfigJSONBox.self, forKey: key).value
        }
        self.members = members
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: ConfigMemberKey.self)
        for key in members.keys.sorted() {
            if let value = members[key] {
                try container.encode(ConfigJSONBox(value), forKey: ConfigMemberKey(key))
            }
        }
    }
}

/// A coding key for any member name.
private struct ConfigMemberKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(_ name: String) {
        self.stringValue = name
    }

    init?(stringValue: String) {
        self.stringValue = stringValue
    }

    init?(intValue: Int) {
        return nil
    }
}

/// Codable form of a `JSONValue`.
private struct ConfigJSONBox: Codable {
    let value: JSONValue

    init(_ value: JSONValue) {
        self.value = value
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            value = .null
        } else if let bool = try? container.decode(Bool.self) {
            value = .bool(bool)
        } else if let number = try? container.decode(Double.self) {
            value = .number(number)
        } else if let string = try? container.decode(String.self) {
            value = .string(string)
        } else if let array = try? container.decode([ConfigJSONBox].self) {
            value = .array(array.map(\.value))
        } else {
            let object = try container.decode([String: ConfigJSONBox].self)
            value = .object(object.mapValues(\.value))
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch value {
        case .null: try container.encodeNil()
        case .bool(let bool): try container.encode(bool)
        case .number(let number): try container.encode(number)
        case .string(let string): try container.encode(string)
        case .array(let array): try container.encode(array.map(ConfigJSONBox.init))
        case .object(let object): try container.encode(object.mapValues(ConfigJSONBox.init))
        }
    }
}

// MARK: - Configuration types

/// An Agent file, ~/.aviary/agents/<agent-id>.yaml: the Agent level (A) for one agent, and a custom
/// agent's definition. Version 1 refuses this kind.
///
/// Schema: config-agent-v1.schema.json#.
public struct ConfigAgent: Codable, Sendable, Equatable, Hashable {
    public var baseImage: ConfigAgent.BaseImage?
    /// A custom agent's definition (custom agents only). Left open here: its schema is
    /// agent-definition-v1.schema.json.
    public var definition: ConfigOpenObject?
    /// Equal to the file name without .yaml; checked in the meaning pass.
    public var id: String?
    public var kind: String?
    /// The run section shared by every kind. Each key carries the levels that may set it; a key set
    /// at another level is refused after the schema pass.
    public var run: ConfigRun?
    /// Currently 1; the version gate handles other values.
    public var schema: Int?

    public init(
        baseImage: ConfigAgent.BaseImage? = nil,
        definition: ConfigOpenObject? = nil,
        id: String? = nil,
        kind: String? = nil,
        run: ConfigRun? = nil,
        schema: Int? = nil
    ) {
        self.baseImage = baseImage
        self.definition = definition
        self.id = id
        self.kind = kind
        self.run = run
        self.schema = schema
    }

    /// Schema: config-agent-v1.schema.json#/properties/baseImage.
    public struct BaseImage: Codable, Sendable, Equatable, Hashable {
        /// Pins a base image version: a version number, in the same form as run.image.version.
        public var version: Int?

        public init(
            version: Int? = nil
        ) {
            self.version = version
        }
    }
}

/// An agent definition: one JSON file for each agent in apps/Aviary/Resources/agents. What a
/// pattern cannot say, such as {session} exactly once, the daemon checks when it reads the file.
///
/// Schema: agent-definition-v1.schema.json#.
public struct ConfigAgentDefinition: Codable, Sendable, Equatable, Hashable {
    /// No longer drawn; kept so that a definition of an older version loads.
    public var color: String?
    /// The command the agent runs as.
    public var command: String?
    public var configFiles: [ConfigAgentDefinition.ConfigFilesItem]?
    /// What Aviary knows of the agent's context window and its files.
    public var context: ConfigAgentDefinition.Context?
    /// What a person can change in a live run on a cluster, and what Aviary types into the agent's
    /// terminal for it. Without a member the agent does not have that control.
    public var controls: ConfigAgentDefinition.Controls?
    /// The agent's credentials. They are alternatives: a run signs in with one.
    public var credentials: [ConfigAgentDefinition.CredentialsItem]?
    /// The decoder the gateway uses for the agent's model traffic.
    public var decoder: String?
    /// Where Aviary's files for a run go. A part that is missing is a file the agent has no place
    /// for.
    public var files: ConfigAgentDefinition.Files?
    /// The guests the agent runs in.
    public var guests: [ConfigAgentDefinition.GuestsItem]?
    /// Where the agent guide is written: an absolute path, or ~/ and a path.
    public var guidePath: String?
    /// Files in the agent's home that are filled in or joined in the VM. Any other file is written
    /// whole.
    public var home: [ConfigAgentDefinition.HomeItem]?
    /// How the agent takes hooks.
    public var hooks: ConfigAgentDefinition.Hooks?
    /// The agent id, equal to the file name without .json.
    public var id: String?
    /// What a person may bring from the Mac.
    public var importFromHost: [String]?
    /// How the agent enters its base image.
    public var install: ConfigAgentDefinition.Install?
    /// How the agent starts.
    public var launch: ConfigAgentDefinition.Launch?
    /// The agent's MCP servers on the Mac. How they reach the agent is context.mcpArgs or
    /// files.servers.
    public var mcp: ConfigAgentDefinition.Mcp?
    /// What is known of the agent's models. A model that is not listed has no price.
    public var models: ConfigAgentDefinition.Models?
    /// The name shown to the person. At most 64 characters and 105 bytes.
    public var name: String?
    /// Files and folders below the guest's home that are kept between runs.
    public var persist: [String]?
    /// The ids of the built-in network rules every run of the agent gets.
    public var rules: [String]?
    public var serverTools: [String]?
    /// Where the agent keeps its sessions, and how the id is read from a path. Without it Aviary
    /// cannot tell which session a run used.
    public var sessions: ConfigAgentDefinition.Sessions?
    /// What ends a turn.
    public var turnEnd: [String]?

    public init(
        color: String? = nil,
        command: String? = nil,
        configFiles: [ConfigAgentDefinition.ConfigFilesItem]? = nil,
        context: ConfigAgentDefinition.Context? = nil,
        controls: ConfigAgentDefinition.Controls? = nil,
        credentials: [ConfigAgentDefinition.CredentialsItem]? = nil,
        decoder: String? = nil,
        files: ConfigAgentDefinition.Files? = nil,
        guests: [ConfigAgentDefinition.GuestsItem]? = nil,
        guidePath: String? = nil,
        home: [ConfigAgentDefinition.HomeItem]? = nil,
        hooks: ConfigAgentDefinition.Hooks? = nil,
        id: String? = nil,
        importFromHost: [String]? = nil,
        install: ConfigAgentDefinition.Install? = nil,
        launch: ConfigAgentDefinition.Launch? = nil,
        mcp: ConfigAgentDefinition.Mcp? = nil,
        models: ConfigAgentDefinition.Models? = nil,
        name: String? = nil,
        persist: [String]? = nil,
        rules: [String]? = nil,
        serverTools: [String]? = nil,
        sessions: ConfigAgentDefinition.Sessions? = nil,
        turnEnd: [String]? = nil
    ) {
        self.color = color
        self.command = command
        self.configFiles = configFiles
        self.context = context
        self.controls = controls
        self.credentials = credentials
        self.decoder = decoder
        self.files = files
        self.guests = guests
        self.guidePath = guidePath
        self.home = home
        self.hooks = hooks
        self.id = id
        self.importFromHost = importFromHost
        self.install = install
        self.launch = launch
        self.mcp = mcp
        self.models = models
        self.name = name
        self.persist = persist
        self.rules = rules
        self.serverTools = serverTools
        self.sessions = sessions
        self.turnEnd = turnEnd
    }

    /// A file of the base image.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/configFiles/items.
    public struct ConfigFilesItem: Codable, Sendable, Equatable, Hashable {
        public var mode: String?
        public var owner: String?
        public var path: String?
        public var template: String?

        public init(
            mode: String? = nil,
            owner: String? = nil,
            path: String? = nil,
            template: String? = nil
        ) {
            self.mode = mode
            self.owner = owner
            self.path = path
            self.template = template
        }
    }

    /// What Aviary knows of the agent's context window and its files.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/context.
    public struct Context: Codable, Sendable, Equatable, Hashable {
        public var files: [ConfigAgentDefinition.Context.FilesItem]?
        /// The hook sets the agent takes.
        public var hookSets: [String]?
        /// The settings file Aviary writes for a run, below /etc/<id>/.
        public var managedSettings: String?
        /// Arguments that name the run's MCP server file. {file} is a whole entry or the value of
        /// --name={file}.
        public var mcpArgs: [String]?
        /// How Sift is attached: after the command, or around it.
        public var sift: ConfigAgentDefinition.Context.Sift?
        /// The reader of token use.
        public var usage: String?
        public var windows: [ConfigAgentDefinition.Context.WindowsItem]?

        public init(
            files: [ConfigAgentDefinition.Context.FilesItem]? = nil,
            hookSets: [String]? = nil,
            managedSettings: String? = nil,
            mcpArgs: [String]? = nil,
            sift: ConfigAgentDefinition.Context.Sift? = nil,
            usage: String? = nil,
            windows: [ConfigAgentDefinition.Context.WindowsItem]? = nil
        ) {
            self.files = files
            self.hookSets = hookSets
            self.managedSettings = managedSettings
            self.mcpArgs = mcpArgs
            self.sift = sift
            self.usage = usage
            self.windows = windows
        }

        /// A file or folder of the guest that Aviary may list and read.
        ///
        /// Schema: agent-definition-v1.schema.json#/properties/context/properties/files/items.
        public struct FilesItem: Codable, Sendable, Equatable, Hashable {
            /// What path is relative to.
            public var base: ConfigAgentDefinition.Context.FilesItem.Base?
            /// True for a folder, whose files are listed.
            public var folder: Bool?
            /// The id the app asks for the file by.
            public var id: String?
            /// A clean relative path.
            public var path: String?
            /// The name shown to the person.
            public var title: String?

            public init(
                base: ConfigAgentDefinition.Context.FilesItem.Base? = nil,
                folder: Bool? = nil,
                id: String? = nil,
                path: String? = nil,
                title: String? = nil
            ) {
                self.base = base
                self.folder = folder
                self.id = id
                self.path = path
                self.title = title
            }

            /// What path is relative to.
            ///
            /// Schema:
            /// agent-definition-v1.schema.json#/properties/context/properties/files/items/properties/base.
            public enum Base: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
                case home
                case workspace
            }
        }

        /// How Sift is attached: after the command, or around it.
        ///
        /// Schema: agent-definition-v1.schema.json#/properties/context/properties/sift.
        public enum Sift: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
            case post
            case wrap
        }

        /// The window of the models with a matching name.
        ///
        /// Schema: agent-definition-v1.schema.json#/properties/context/properties/windows/items.
        public struct WindowsItem: Codable, Sendable, Equatable, Hashable {
            /// The tokens at which the agent compacts by itself.
            public var autoCompact: Int?
            /// A model name; * stands for any characters.
            public var model: String?
            /// The model's context window.
            public var tokens: Int?

            public init(
                autoCompact: Int? = nil,
                model: String? = nil,
                tokens: Int? = nil
            ) {
                self.autoCompact = autoCompact
                self.model = model
                self.tokens = tokens
            }
        }
    }

    /// What a person can change in a live run on a cluster, and what Aviary types into the agent's
    /// terminal for it. Without a member the agent does not have that control.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/controls.
    public struct Controls: Codable, Sendable, Equatable, Hashable {
        /// The effort level.
        public var effort: ConfigAgentDefinition.Controls.Effort?
        /// The permission mode.
        public var mode: ConfigAgentDefinition.Controls.Mode?
        /// The model.
        public var model: ConfigAgentDefinition.Controls.Model?

        public init(
            effort: ConfigAgentDefinition.Controls.Effort? = nil,
            mode: ConfigAgentDefinition.Controls.Mode? = nil,
            model: ConfigAgentDefinition.Controls.Model? = nil
        ) {
            self.effort = effort
            self.mode = mode
            self.model = model
        }

        /// The effort level.
        ///
        /// Schema: agent-definition-v1.schema.json#/properties/controls/properties/effort.
        public struct Effort: Codable, Sendable, Equatable, Hashable {
            /// The line that a person would type; {value} is the new value.
            public var line: String?

            public init(
                line: String? = nil
            ) {
                self.line = line
            }
        }

        /// The permission mode.
        ///
        /// Schema: agent-definition-v1.schema.json#/properties/controls/properties/mode.
        public struct Mode: Codable, Sendable, Equatable, Hashable {
            /// The key that goes to the next mode.
            public var key: ConfigAgentDefinition.Controls.Mode.Key?
            /// The modes in the order of the key, in the words of the agent's hook.
            public var values: [String]?
            /// The modes that are there only when the agent started with
            /// launch.skipPermissionsArgs.
            public var withSkip: [String]?

            public init(
                key: ConfigAgentDefinition.Controls.Mode.Key? = nil,
                values: [String]? = nil,
                withSkip: [String]? = nil
            ) {
                self.key = key
                self.values = values
                self.withSkip = withSkip
            }

            /// The key that goes to the next mode.
            ///
            /// Schema:
            /// agent-definition-v1.schema.json#/properties/controls/properties/mode/properties/key.
            public enum Key: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
                case shiftTab = "shift+tab"
            }
        }

        /// The model.
        ///
        /// Schema: agent-definition-v1.schema.json#/properties/controls/properties/model.
        public struct Model: Codable, Sendable, Equatable, Hashable {
            /// The line that a person would type; {value} is the new value.
            public var line: String?

            public init(
                line: String? = nil
            ) {
                self.line = line
            }
        }
    }

    /// One credential of the agent.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/credentials/items.
    public struct CredentialsItem: Codable, Sendable, Equatable, Hashable {
        /// The ways to fill the slot.
        public var choices: [ConfigAgentDefinition.CredentialsItem.ChoicesItem]?
        /// The hosts the secret may be sent to.
        public var hosts: [String]?
        /// The schema of the requests that carry the slot's secret. A slot of a sign-in Aviary
        /// knows names the schema the code fixes.
        public var schema: String?
        /// The credential's name, as the rules name it.
        public var slot: String?

        public init(
            choices: [ConfigAgentDefinition.CredentialsItem.ChoicesItem]? = nil,
            hosts: [String]? = nil,
            schema: String? = nil,
            slot: String? = nil
        ) {
            self.choices = choices
            self.hosts = hosts
            self.schema = schema
            self.slot = slot
        }

        /// One way to sign in.
        ///
        /// Schema:
        /// agent-definition-v1.schema.json#/properties/credentials/items/properties/choices/items.
        public struct ChoicesItem: Codable, Sendable, Equatable, Hashable {
            /// The variable the agent reads.
            public var env: String?
            /// What the header holds: a prefix and {secret}.
            public var format: String?
            /// The header the secret is sent in.
            public var header: String?
            /// One plain sentence for the person.
            public var hint: String?
            /// The way's id. Its slot is <slot>-<id>.
            public var id: String?
            /// Arguments added after launch.argv when a run signs in this way.
            public var launchArgs: [String]?
            /// This way signs in at the model gateway of run.agent.modelGateway.address and not at
            /// the provider. {gateway} in launchArgs is its address. Only with setup.paste.
            public var modelGateway: ConfigAgentDefinition.CredentialsItem.ChoicesItem.ModelGateway?
            /// How the secret reaches Aviary: exactly one of paste, hostCommand, hostKeychain and
            /// hostFile.
            public var setup: ConfigAgentDefinition.CredentialsItem.ChoicesItem.Setup?
            /// A sign-in file the VM gets, with a placeholder and no secret. Only with
            /// setup.hostFile.
            public var signInFile: ConfigAgentDefinition.CredentialsItem.ChoicesItem.SignInFile?
            /// The name shown to the person.
            public var title: String?

            public init(
                env: String? = nil,
                format: String? = nil,
                header: String? = nil,
                hint: String? = nil,
                id: String? = nil,
                launchArgs: [String]? = nil,
                modelGateway: ConfigAgentDefinition.CredentialsItem.ChoicesItem.ModelGateway? = nil,
                setup: ConfigAgentDefinition.CredentialsItem.ChoicesItem.Setup? = nil,
                signInFile: ConfigAgentDefinition.CredentialsItem.ChoicesItem.SignInFile? = nil,
                title: String? = nil
            ) {
                self.env = env
                self.format = format
                self.header = header
                self.hint = hint
                self.id = id
                self.launchArgs = launchArgs
                self.modelGateway = modelGateway
                self.setup = setup
                self.signInFile = signInFile
                self.title = title
            }

            /// This way signs in at the model gateway of run.agent.modelGateway.address and not at
            /// the provider. {gateway} in launchArgs is its address. Only with setup.paste.
            ///
            /// Schema:
            /// agent-definition-v1.schema.json#/properties/credentials/items/properties/choices/items/properties/modelGateway.
            public struct ModelGateway: Codable, Sendable, Equatable, Hashable {
                /// The variable that takes the address of the gateway.
                public var variable: String?

                public init(
                    variable: String? = nil
                ) {
                    self.variable = variable
                }
            }

            /// How the secret reaches Aviary: exactly one of paste, hostCommand, hostKeychain and
            /// hostFile.
            ///
            /// Schema:
            /// agent-definition-v1.schema.json#/properties/credentials/items/properties/choices/items/properties/setup.
            public struct Setup: Codable, Sendable, Equatable, Hashable {
                /// The keys of the account id, with dots.
                public var accountPath: String?
                /// The keys of the time the token ends, with dots.
                public var expiresAtPath: String?
                /// The app runs this command on the Mac and reads a token from its output. Only a
                /// command of the fixed list of Aviary is accepted.
                public var hostCommand: [String]?
                /// The sign-in file of another program, read at each run start. Only a file Aviary
                /// lists is accepted.
                public var hostFile: String?
                /// The Keychain item of another program, read at each run start. Only an item
                /// Aviary lists is accepted.
                public var hostKeychain: String?
                /// The person pastes the secret.
                public var paste: Bool?
                /// The keys of the token in the item or file, with dots.
                public var tokenPath: String?
                /// How the token starts.
                public var tokenPrefix: String?

                public init(
                    accountPath: String? = nil,
                    expiresAtPath: String? = nil,
                    hostCommand: [String]? = nil,
                    hostFile: String? = nil,
                    hostKeychain: String? = nil,
                    paste: Bool? = nil,
                    tokenPath: String? = nil,
                    tokenPrefix: String? = nil
                ) {
                    self.accountPath = accountPath
                    self.expiresAtPath = expiresAtPath
                    self.hostCommand = hostCommand
                    self.hostFile = hostFile
                    self.hostKeychain = hostKeychain
                    self.paste = paste
                    self.tokenPath = tokenPath
                    self.tokenPrefix = tokenPrefix
                }
            }

            /// A sign-in file the VM gets, with a placeholder and no secret. Only with
            /// setup.hostFile.
            ///
            /// Schema:
            /// agent-definition-v1.schema.json#/properties/credentials/items/properties/choices/items/properties/signInFile.
            public struct SignInFile: Codable, Sendable, Equatable, Hashable {
                /// The form of the file.
                public var form: ConfigAgentDefinition.CredentialsItem.ChoicesItem.SignInFile.Form?
                /// The file's path below the agent's home.
                public var path: String?

                public init(
                    form: ConfigAgentDefinition.CredentialsItem.ChoicesItem.SignInFile.Form? = nil,
                    path: String? = nil
                ) {
                    self.form = form
                    self.path = path
                }

                /// The form of the file.
                ///
                /// Schema:
                /// agent-definition-v1.schema.json#/properties/credentials/items/properties/choices/items/properties/signInFile/properties/form.
                public enum Form: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
                    case openaiChatgptAuth = "openai-chatgpt-auth"
                }
            }
        }
    }

    /// Where Aviary's files for a run go. A part that is missing is a file the agent has no place
    /// for.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/files.
    public struct Files: Codable, Sendable, Equatable, Hashable {
        /// The read-only copy of the shared memory. At the guide's own path it follows the guide.
        public var notebook: ConfigAgentDefinition.Files.Notebook?
        /// The folder of a person's own subagents, below the home and below a project.
        public var ownSubagents: String?
        /// The agent's own file of MCP servers, for an agent that takes none as an argument.
        public var servers: ConfigAgentDefinition.Files.Servers?
        /// The file of a skill; {name} is its name.
        public var skill: String?
        /// The file of a subagent; {name} is its name.
        public var subagents: String?

        public init(
            notebook: ConfigAgentDefinition.Files.Notebook? = nil,
            ownSubagents: String? = nil,
            servers: ConfigAgentDefinition.Files.Servers? = nil,
            skill: String? = nil,
            subagents: String? = nil
        ) {
            self.notebook = notebook
            self.ownSubagents = ownSubagents
            self.servers = servers
            self.skill = skill
            self.subagents = subagents
        }

        /// The read-only copy of the shared memory. At the guide's own path it follows the guide.
        ///
        /// Schema: agent-definition-v1.schema.json#/properties/files/properties/notebook.
        public struct Notebook: Codable, Sendable, Equatable, Hashable {
            /// The memory file that names an absolute path.
            public var importIn: String?
            /// The line that names it; {path} is the path.
            public var importLine: String?
            /// A file only root can change (an absolute path), or one in the home folder (~/ and a
            /// path).
            public var path: String?

            public init(
                importIn: String? = nil,
                importLine: String? = nil,
                path: String? = nil
            ) {
                self.importIn = importIn
                self.importLine = importLine
                self.path = path
            }
        }

        /// The agent's own file of MCP servers, for an agent that takes none as an argument.
        ///
        /// Schema: agent-definition-v1.schema.json#/properties/files/properties/servers.
        public struct Servers: Codable, Sendable, Equatable, Hashable {
            public var format: ConfigAgentDefinition.Files.Servers.Format?
            /// ~/ and a path.
            public var path: String?
            /// The key or the table that holds the servers by name.
            public var table: String?

            public init(
                format: ConfigAgentDefinition.Files.Servers.Format? = nil,
                path: String? = nil,
                table: String? = nil
            ) {
                self.format = format
                self.path = path
                self.table = table
            }

            /// Schema:
            /// agent-definition-v1.schema.json#/properties/files/properties/servers/properties/format.
            public enum Format: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
                case json
                case toml
            }
        }
    }

    /// Schema: agent-definition-v1.schema.json#/properties/guests/items.
    public enum GuestsItem: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
        case linux
        case macos
    }

    /// Schema: agent-definition-v1.schema.json#/properties/home/items.
    public struct HomeItem: Codable, Sendable, Equatable, Hashable {
        /// The name in the marks of a block.
        public var block: String?
        /// The seed is written when the agent starts with this argument.
        public var ifArgument: String?
        /// The seed is written when one of these variables is set.
        public var ifVariables: [String]?
        /// How a new version joins the file that is there: json sets keys, jsonAdds only adds the
        /// ones that are missing, block replaces a marked part of a text.
        public var join: ConfigAgentDefinition.HomeItem.Join?
        /// The keys of a json file that are joined below the top level.
        public var keys: [ConfigAgentDefinition.HomeItem.KeysItem]?
        /// Below the home folder.
        public var path: String?
        /// A JSON object, written as text, for the start of a run, so that the agent does not ask
        /// its first questions. {folder} is the folder the agent starts in, and {tail:NAME} the end
        /// of the variable NAME, which holds a placeholder.
        public var seed: String?

        public init(
            block: String? = nil,
            ifArgument: String? = nil,
            ifVariables: [String]? = nil,
            join: ConfigAgentDefinition.HomeItem.Join? = nil,
            keys: [ConfigAgentDefinition.HomeItem.KeysItem]? = nil,
            path: String? = nil,
            seed: String? = nil
        ) {
            self.block = block
            self.ifArgument = ifArgument
            self.ifVariables = ifVariables
            self.join = join
            self.keys = keys
            self.path = path
            self.seed = seed
        }

        /// How a new version joins the file that is there: json sets keys, jsonAdds only adds the
        /// ones that are missing, block replaces a marked part of a text.
        ///
        /// Schema: agent-definition-v1.schema.json#/properties/home/items/properties/join.
        public enum Join: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
            case json
            case jsonAdds
            case block
        }

        /// Schema: agent-definition-v1.schema.json#/properties/home/items/properties/keys/items.
        public struct KeysItem: Codable, Sendable, Equatable, Hashable {
            /// Keys whose value in the file wins: the person decided it.
            public var keep: [String]?
            public var levels: Int?
            public var name: String?
            /// A value that is not an object is an error, and the file stays as it is.
            public var strict: Bool?

            public init(
                keep: [String]? = nil,
                levels: Int? = nil,
                name: String? = nil,
                strict: Bool? = nil
            ) {
                self.keep = keep
                self.levels = levels
                self.name = name
                self.strict = strict
            }
        }
    }

    /// How the agent takes hooks.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/hooks.
    public struct Hooks: Codable, Sendable, Equatable, Hashable {
        /// Files and folders where the agent may have rules of its own for commands. A hook changes
        /// no command when one is there, or when this is left out.
        public var commandRules: ConfigAgentDefinition.Hooks.CommandRules?
        /// Whether hooks run for the tool calls of a subagent. Left out: not known.
        public var coversSubagents: Bool?
        /// The agent's own file of hooks: an absolute path. Without it hooks go into
        /// context.managedSettings.
        public var file: String?
        /// The agent's name for each moment a hook of Aviary runs at. A moment that is missing has
        /// no hook.
        public var moments: ConfigAgentDefinition.Hooks.Moments?
        /// The permission mode in which the agent asks nothing. Only then does a hook change a
        /// command.
        public var neverAsks: String?
        /// Where a hook finds each value in its input: keys with a dot between them. A value that
        /// is missing is one the agent does not send.
        public var payload: ConfigAgentDefinition.Hooks.Payload?
        /// The agent's names of the tools that a hook asks for by name.
        public var tools: ConfigAgentDefinition.Hooks.Tools?

        public init(
            commandRules: ConfigAgentDefinition.Hooks.CommandRules? = nil,
            coversSubagents: Bool? = nil,
            file: String? = nil,
            moments: ConfigAgentDefinition.Hooks.Moments? = nil,
            neverAsks: String? = nil,
            payload: ConfigAgentDefinition.Hooks.Payload? = nil,
            tools: ConfigAgentDefinition.Hooks.Tools? = nil
        ) {
            self.commandRules = commandRules
            self.coversSubagents = coversSubagents
            self.file = file
            self.moments = moments
            self.neverAsks = neverAsks
            self.payload = payload
            self.tools = tools
        }

        /// Files and folders where the agent may have rules of its own for commands. A hook changes
        /// no command when one is there, or when this is left out.
        ///
        /// Schema: agent-definition-v1.schema.json#/properties/hooks/properties/commandRules.
        public struct CommandRules: Codable, Sendable, Equatable, Hashable {
            /// A variable that names another home of the agent.
            public var env: String?
            /// Paths below that home.
            public var envPaths: [String]?
            /// Paths below the home folder.
            public var home: [String]?
            /// Paths below the working folder and each folder above it.
            public var project: [String]?
            /// Absolute paths.
            public var system: [String]?

            public init(
                env: String? = nil,
                envPaths: [String]? = nil,
                home: [String]? = nil,
                project: [String]? = nil,
                system: [String]? = nil
            ) {
                self.env = env
                self.envPaths = envPaths
                self.home = home
                self.project = project
                self.system = system
            }
        }

        /// The agent's name for each moment a hook of Aviary runs at. A moment that is missing has
        /// no hook.
        ///
        /// Schema: agent-definition-v1.schema.json#/properties/hooks/properties/moments.
        public struct Moments: Codable, Sendable, Equatable, Hashable {
            public var afterTool: String?
            public var beforeTool: String?
            /// The person sends a prompt.
            public var prompt: String?
            public var turnEnd: String?

            public init(
                afterTool: String? = nil,
                beforeTool: String? = nil,
                prompt: String? = nil,
                turnEnd: String? = nil
            ) {
                self.afterTool = afterTool
                self.beforeTool = beforeTool
                self.prompt = prompt
                self.turnEnd = turnEnd
            }
        }

        /// Where a hook finds each value in its input: keys with a dot between them. A value that
        /// is missing is one the agent does not send.
        ///
        /// Schema: agent-definition-v1.schema.json#/properties/hooks/properties/payload.
        public struct Payload: Codable, Sendable, Equatable, Hashable {
            public var cwd: String?
            public var event: String?
            public var input: String?
            public var mode: String?
            public var output: String?
            public var session: String?
            public var subagentId: String?
            public var subagentType: String?
            public var tool: String?

            public init(
                cwd: String? = nil,
                event: String? = nil,
                input: String? = nil,
                mode: String? = nil,
                output: String? = nil,
                session: String? = nil,
                subagentId: String? = nil,
                subagentType: String? = nil,
                tool: String? = nil
            ) {
                self.cwd = cwd
                self.event = event
                self.input = input
                self.mode = mode
                self.output = output
                self.session = session
                self.subagentId = subagentId
                self.subagentType = subagentType
                self.tool = tool
            }
        }

        /// The agent's names of the tools that a hook asks for by name.
        ///
        /// Schema: agent-definition-v1.schema.json#/properties/hooks/properties/tools.
        public struct Tools: Codable, Sendable, Equatable, Hashable {
            public var read: String?
            /// What the name of every tool of an MCP server starts with.
            public var servers: String?
            public var shell: String?
            public var subagent: String?

            public init(
                read: String? = nil,
                servers: String? = nil,
                shell: String? = nil,
                subagent: String? = nil
            ) {
                self.read = read
                self.servers = servers
                self.shell = shell
                self.subagent = subagent
            }
        }
    }

    /// How the agent enters its base image.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/install.
    public struct Install: Codable, Sendable, Equatable, Hashable {
        /// The script run when the base image is built. ${version} stands for the version.
        public var script: String?
        /// The command that checks the installed agent.
        public var verify: String?
        /// The pinned version.
        public var version: String?

        public init(
            script: String? = nil,
            verify: String? = nil,
            version: String? = nil
        ) {
            self.script = script
            self.verify = verify
            self.version = version
        }
    }

    /// How the agent starts.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/launch.
    public struct Launch: Codable, Sendable, Equatable, Hashable {
        /// The program and its arguments.
        public var argv: [String]?
        /// Arguments that continue the latest session.
        public var continueArgs: [String]?
        /// Arguments that choose the effort level. {effort} is one whole element, or the value of
        /// one <key>={effort} element.
        public var effortArgs: [String]?
        /// The effort levels the agent accepts.
        public var effortLevels: [String]?
        /// Variables of every run. The person's own variables win.
        public var environment: [String: String]?
        /// How the agent takes a task with nobody there. Without it no such run starts.
        public var headless: ConfigAgentDefinition.Launch.Headless?
        /// Arguments that choose the model. {model} is one whole element.
        public var modelArgs: [String]?
        /// Where the app reads the agent's own model list.
        public var modelList: String?
        /// Model names the app suggests.
        public var models: [String]?
        /// Arguments that pass the task text. They end with -- and {prompt}.
        public var promptArgs: [String]?
        /// Arguments that resume one session. They hold {session} exactly once.
        public var resumeArgs: [String]?
        /// Variables set when the agent runs as root.
        public var rootEnv: [String: String]?
        /// Arguments that skip the agent's own permission prompts.
        public var skipPermissionsArgs: [String]?

        public init(
            argv: [String]? = nil,
            continueArgs: [String]? = nil,
            effortArgs: [String]? = nil,
            effortLevels: [String]? = nil,
            environment: [String: String]? = nil,
            headless: ConfigAgentDefinition.Launch.Headless? = nil,
            modelArgs: [String]? = nil,
            modelList: String? = nil,
            models: [String]? = nil,
            promptArgs: [String]? = nil,
            resumeArgs: [String]? = nil,
            rootEnv: [String: String]? = nil,
            skipPermissionsArgs: [String]? = nil
        ) {
            self.argv = argv
            self.continueArgs = continueArgs
            self.effortArgs = effortArgs
            self.effortLevels = effortLevels
            self.environment = environment
            self.headless = headless
            self.modelArgs = modelArgs
            self.modelList = modelList
            self.models = models
            self.promptArgs = promptArgs
            self.resumeArgs = resumeArgs
            self.rootEnv = rootEnv
            self.skipPermissionsArgs = skipPermissionsArgs
        }

        /// How the agent takes a task with nobody there. Without it no such run starts.
        ///
        /// Schema: agent-definition-v1.schema.json#/properties/launch/properties/headless.
        public struct Headless: Codable, Sendable, Equatable, Hashable {
            /// The program and its arguments for a task, without the task.
            public var argv: [String]?
            /// Whether the program refuses a tool call that needs an answer when permissions are
            /// asked. Without it asking protects nothing in a task.
            public var refusesWithoutAnswer: Bool?
            /// The reader of the program's standard output.
            public var result: String?
            /// Used in place of launch.skipPermissionsArgs for a task.
            public var skipPermissionsArgs: [String]?

            public init(
                argv: [String]? = nil,
                refusesWithoutAnswer: Bool? = nil,
                result: String? = nil,
                skipPermissionsArgs: [String]? = nil
            ) {
                self.argv = argv
                self.refusesWithoutAnswer = refusesWithoutAnswer
                self.result = result
                self.skipPermissionsArgs = skipPermissionsArgs
            }
        }
    }

    /// The agent's MCP servers on the Mac. How they reach the agent is context.mcpArgs or
    /// files.servers.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/mcp.
    public struct Mcp: Codable, Sendable, Equatable, Hashable {
        /// Where a person's own MCP servers are listed. Only the files of McpSourceAllowed are
        /// accepted.
        public var onMac: ConfigAgentDefinition.Mcp.OnMac?

        public init(
            onMac: ConfigAgentDefinition.Mcp.OnMac? = nil
        ) {
            self.onMac = onMac
        }

        /// Where a person's own MCP servers are listed. Only the files of McpSourceAllowed are
        /// accepted.
        ///
        /// Schema: agent-definition-v1.schema.json#/properties/mcp/properties/onMac.
        public struct OnMac: Codable, Sendable, Equatable, Hashable {
            /// The key or the table that holds the servers by name.
            public var key: String?
            /// A file of the home folder of this Mac, ~/ and a path.
            public var path: String?

            public init(
                key: String? = nil,
                path: String? = nil
            ) {
                self.key = key
                self.path = path
            }
        }
    }

    /// What is known of the agent's models. A model that is not listed has no price.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/models.
    public struct Models: Codable, Sendable, Equatable, Hashable {
        /// How the agent's full model ids begin.
        public var idPrefix: String?
        public var prices: [ConfigAgentDefinition.Models.PricesItem]?
        /// The day the prices were read.
        public var pricesReadOn: String?

        public init(
            idPrefix: String? = nil,
            prices: [ConfigAgentDefinition.Models.PricesItem]? = nil,
            pricesReadOn: String? = nil
        ) {
            self.idPrefix = idPrefix
            self.prices = prices
            self.pricesReadOn = pricesReadOn
        }

        /// The price of one group of models.
        ///
        /// Schema: agent-definition-v1.schema.json#/properties/models/properties/prices/items.
        public struct PricesItem: Codable, Sendable, Equatable, Hashable {
            /// The short name the agent's command takes.
            public var alias: String?
            /// Dollars for a million tokens.
            public var cacheRead: Double?
            /// Dollars for a million tokens.
            public var cacheWrite: Double?
            /// The model ids with this price, the alias's first.
            public var ids: [String]?
            /// Dollars for a million tokens.
            public var input: Double?
            /// Dollars for a million tokens of a long request.
            public var longCacheRead: Double?
            /// Dollars for a million tokens of a long request.
            public var longCacheWrite: Double?
            /// A prompt longer than this has the long prices.
            public var longFrom: Int?
            /// Dollars for a million tokens of a long request.
            public var longInput: Double?
            /// Dollars for a million tokens of a long request.
            public var longOutput: Double?
            /// Dollars for a million tokens.
            public var output: Double?

            public init(
                alias: String? = nil,
                cacheRead: Double? = nil,
                cacheWrite: Double? = nil,
                ids: [String]? = nil,
                input: Double? = nil,
                longCacheRead: Double? = nil,
                longCacheWrite: Double? = nil,
                longFrom: Int? = nil,
                longInput: Double? = nil,
                longOutput: Double? = nil,
                output: Double? = nil
            ) {
                self.alias = alias
                self.cacheRead = cacheRead
                self.cacheWrite = cacheWrite
                self.ids = ids
                self.input = input
                self.longCacheRead = longCacheRead
                self.longCacheWrite = longCacheWrite
                self.longFrom = longFrom
                self.longInput = longInput
                self.longOutput = longOutput
                self.output = output
            }
        }
    }

    /// Where the agent keeps its sessions, and how the id is read from a path. Without it Aviary
    /// cannot tell which session a run used.
    ///
    /// Schema: agent-definition-v1.schema.json#/properties/sessions.
    public struct Sessions: Codable, Sendable, Equatable, Hashable {
        /// The path of a session file below root. {session} is the id, {folder} a whole part with
        /// any name, {digits:N} N digits, {stamp} a time.
        public var pattern: String?
        /// The folder of the session files.
        public var root: String?

        public init(
            pattern: String? = nil,
            root: String? = nil
        ) {
            self.pattern = pattern
            self.root = root
        }
    }
}

/// A BaseImage file, ~/.aviary/bases/<base-name>.yaml: a base definition shared by several
/// projects, which name it in image.base. Every key is a build setting. Version 1 refuses this
/// kind. It takes the keys that provision an image (packages, runtimes, tools, users, env, files,
/// steps); verify, build.network and the platform keys (os, distro, arch, base, disk, rosetta) are
/// not here. name, os and from are required, because the meaning pass needs the OS and the starting
/// point.
///
/// Schema: config-baseimage-v1.schema.json#.
public struct ConfigBaseImage: Codable, Sendable, Equatable, Hashable {
    /// The agents a base image is built for from this definition.
    public var agents: [String]?
    /// Written to /etc/environment.
    public var env: [String: String]?
    /// Copied at build time; from can't be inside a project.
    public var files: [ConfigImage.FilesItem]?
    /// The base definition this one starts from: ubuntu-24.04, a macOS base made by the wizard, or
    /// another BaseImage file. Same pattern as image.base.
    public var from: String?
    public var kind: String?
    /// The base definition name that image.base refers to; equal to the file name without .yaml.
    /// Same pattern as image.base.
    public var name: String?
    public var os: ConfigGuestOS?
    /// Package names, optionally name=version.
    public var packages: ConfigImage.Packages?
    /// Map of mise tool names to exact versions.
    public var runtimes: [String: String]?
    /// Currently 1; the version gate handles other values.
    public var schema: Int?
    /// Run as root, in order.
    public var steps: [ConfigImage.StepsItem]?
    /// $DOWNLOAD holds the downloaded file's path.
    public var tools: [ConfigImage.ToolsItem]?
    /// agent and root always exist.
    public var users: [ConfigImage.UsersItem]?

    public init(
        agents: [String]? = nil,
        env: [String: String]? = nil,
        files: [ConfigImage.FilesItem]? = nil,
        from: String? = nil,
        kind: String? = nil,
        name: String? = nil,
        os: ConfigGuestOS? = nil,
        packages: ConfigImage.Packages? = nil,
        runtimes: [String: String]? = nil,
        schema: Int? = nil,
        steps: [ConfigImage.StepsItem]? = nil,
        tools: [ConfigImage.ToolsItem]? = nil,
        users: [ConfigImage.UsersItem]? = nil
    ) {
        self.agents = agents
        self.env = env
        self.files = files
        self.from = from
        self.kind = kind
        self.name = name
        self.os = os
        self.packages = packages
        self.runtimes = runtimes
        self.schema = schema
        self.steps = steps
        self.tools = tools
        self.users = users
    }
}

/// Schema: defs-v1.schema.json#/$defs/changeApply.
public enum ConfigChangeApply: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case manual
    case automatic
}

/// turn-end is reserved and refused in version 1.
///
/// Schema: defs-v1.schema.json#/$defs/changeReview.
public enum ConfigChangeReview: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case runEnd = "run-end"
    case turnEnd = "turn-end"
}

/// Schema: defs-v1.schema.json#/$defs/filesystemMode.
public enum ConfigFilesystemMode: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case isolated
    case direct
}

/// Schema: defs-v1.schema.json#/$defs/foldMode.
public enum ConfigFoldMode: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case off
    case rules
    case model
}

/// The Global file, ~/.aviary/config.yaml.
///
/// Schema: config-global-v1.schema.json#.
public struct ConfigGlobal: Codable, Sendable, Equatable, Hashable {
    public var access: ConfigGlobal.Access?
    public var advanced: ConfigGlobal.Advanced?
    /// One entry per agent id, such as claude-code, codex or droid.
    public var agents: [String: ConfigGlobal.AgentsEntry]?
    public var app: ConfigGlobal.App?
    public var desktop: ConfigGlobal.Desktop?
    public var features: ConfigGlobal.Features?
    public var images: ConfigGlobal.Images?
    public var integrations: ConfigGlobal.Integrations?
    public var kind: String?
    public var log: ConfigGlobal.Log?
    /// The way each MCP server of the Mac reaches a run.
    public var mcp: ConfigMcp?
    /// The run section shared by every kind. Each key carries the levels that may set it; a key set
    /// at another level is refused after the schema pass.
    public var run: ConfigRun?
    /// Currently 1; the version gate handles other values.
    public var schema: Int?
    public var security: ConfigGlobal.Security?
    public var server: ConfigGlobal.Server?
    public var storage: ConfigGlobal.Storage?
    public var vm: ConfigGlobal.Vm?

    public init(
        access: ConfigGlobal.Access? = nil,
        advanced: ConfigGlobal.Advanced? = nil,
        agents: [String: ConfigGlobal.AgentsEntry]? = nil,
        app: ConfigGlobal.App? = nil,
        desktop: ConfigGlobal.Desktop? = nil,
        features: ConfigGlobal.Features? = nil,
        images: ConfigGlobal.Images? = nil,
        integrations: ConfigGlobal.Integrations? = nil,
        kind: String? = nil,
        log: ConfigGlobal.Log? = nil,
        mcp: ConfigMcp? = nil,
        run: ConfigRun? = nil,
        schema: Int? = nil,
        security: ConfigGlobal.Security? = nil,
        server: ConfigGlobal.Server? = nil,
        storage: ConfigGlobal.Storage? = nil,
        vm: ConfigGlobal.Vm? = nil
    ) {
        self.access = access
        self.advanced = advanced
        self.agents = agents
        self.app = app
        self.desktop = desktop
        self.features = features
        self.images = images
        self.integrations = integrations
        self.kind = kind
        self.log = log
        self.mcp = mcp
        self.run = run
        self.schema = schema
        self.security = security
        self.server = server
        self.storage = storage
        self.vm = vm
    }

    /// Schema: config-global-v1.schema.json#/properties/access.
    public struct Access: Codable, Sendable, Equatable, Hashable {
        /// At most 120 s, as the agent in the VM waits 125 s and aviary-request 130 s; a longer
        /// wait needs the host to send it to the guest first.
        public var answerTimeoutSeconds: Int?
        /// The answers the access dialog offers. Deny is always offered; an answer not listed is
        /// not offered and is refused if sent.
        public var answers: [ConfigGlobal.Access.AnswersItem]?
        /// The kinds of access request the agent may raise. A kind not listed is denied at once,
        /// with an event that names the policy.
        public var kinds: [ConfigGlobal.Access.KindsItem]?

        public init(
            answerTimeoutSeconds: Int? = nil,
            answers: [ConfigGlobal.Access.AnswersItem]? = nil,
            kinds: [ConfigGlobal.Access.KindsItem]? = nil
        ) {
            self.answerTimeoutSeconds = answerTimeoutSeconds
            self.answers = answers
            self.kinds = kinds
        }

        /// Schema: config-global-v1.schema.json#/properties/access/properties/answers/items.
        public enum AnswersItem: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
            case once
            case session
            case project
        }

        /// Schema: config-global-v1.schema.json#/properties/access/properties/kinds/items.
        public enum KindsItem: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
            case host
            case port
            case folder
            case root
            case ssh
            case path
            case key
        }
    }

    /// Schema: config-global-v1.schema.json#/properties/advanced.
    public struct Advanced: Codable, Sendable, Equatable, Hashable {
        public var keepVM: Bool?
        public var logLevel: ConfigGlobal.Advanced.LogLevel?

        public init(
            keepVM: Bool? = nil,
            logLevel: ConfigGlobal.Advanced.LogLevel? = nil
        ) {
            self.keepVM = keepVM
            self.logLevel = logLevel
        }

        /// Schema: config-global-v1.schema.json#/properties/advanced/properties/logLevel.
        public enum LogLevel: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
            case error
            case warning
            case info
            case debug
        }
    }

    /// Schema: config-global-v1.schema.json#/properties/agents/additionalProperties.
    public struct AgentsEntry: Codable, Sendable, Equatable, Hashable {
        public var enabled: Bool?

        public init(
            enabled: Bool? = nil
        ) {
            self.enabled = enabled
        }
    }

    /// Schema: config-global-v1.schema.json#/properties/app.
    public struct App: Codable, Sendable, Equatable, Hashable {
        public var banner: Bool?
        public var launchAtLogin: Bool?
        public var menuBarIcon: Bool?
        public var terminalApp: ConfigGlobal.App.TerminalApp?
        public var unlockMinutes: Int?

        public init(
            banner: Bool? = nil,
            launchAtLogin: Bool? = nil,
            menuBarIcon: Bool? = nil,
            terminalApp: ConfigGlobal.App.TerminalApp? = nil,
            unlockMinutes: Int? = nil
        ) {
            self.banner = banner
            self.launchAtLogin = launchAtLogin
            self.menuBarIcon = menuBarIcon
            self.terminalApp = terminalApp
            self.unlockMinutes = unlockMinutes
        }

        /// Schema: config-global-v1.schema.json#/properties/app/properties/terminalApp.
        public enum TerminalApp: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
            case terminal
            case iterm2
        }
    }

    /// Schema: config-global-v1.schema.json#/properties/desktop.
    public struct Desktop: Codable, Sendable, Equatable, Hashable {
        public var idleMinutes: Int?

        public init(
            idleMinutes: Int? = nil
        ) {
            self.idleMinutes = idleMinutes
        }
    }

    /// Schema: config-global-v1.schema.json#/properties/features.
    public struct Features: Codable, Sendable, Equatable, Hashable {
        /// Off: the agent browser's calls are refused with a message that names the policy, and
        /// nothing of the feature starts.
        public var browser: Bool?
        /// Off: the container calls of a run are refused with a message that names the policy, and
        /// nothing of the feature starts.
        public var containers: Bool?
        /// Off: the context file calls are refused with a message that names the policy, and
        /// nothing of the feature starts.
        public var contextFiles: Bool?
        /// Off: the image sessions and custom image changes are refused with a message that names
        /// the policy, and nothing of the feature starts.
        public var customImages: Bool?
        /// Off: the Desktop run and its calls are refused with a message that names the policy, and
        /// nothing of the feature starts.
        public var desktopSSH: Bool?
        /// Off: the memory calls are refused with a message that names the policy, and nothing of
        /// the feature starts.
        public var memory: Bool?

        public init(
            browser: Bool? = nil,
            containers: Bool? = nil,
            contextFiles: Bool? = nil,
            customImages: Bool? = nil,
            desktopSSH: Bool? = nil,
            memory: Bool? = nil
        ) {
            self.browser = browser
            self.containers = containers
            self.contextFiles = contextFiles
            self.customImages = customImages
            self.desktopSSH = desktopSSH
            self.memory = memory
        }
    }

    /// Schema: config-global-v1.schema.json#/properties/images.
    public struct Images: Codable, Sendable, Equatable, Hashable {
        public var autoRebuild: Bool?
        public var concurrentBuilds: Int?
        public var containerCacheLimitGiB: Int?
        public var keepVersions: Int?
        public var maxAgeDays: Int?
        public var sessionIdleMinutes: Int?

        public init(
            autoRebuild: Bool? = nil,
            concurrentBuilds: Int? = nil,
            containerCacheLimitGiB: Int? = nil,
            keepVersions: Int? = nil,
            maxAgeDays: Int? = nil,
            sessionIdleMinutes: Int? = nil
        ) {
            self.autoRebuild = autoRebuild
            self.concurrentBuilds = concurrentBuilds
            self.containerCacheLimitGiB = containerCacheLimitGiB
            self.keepVersions = keepVersions
            self.maxAgeDays = maxAgeDays
            self.sessionIdleMinutes = sessionIdleMinutes
        }
    }

    /// Schema: config-global-v1.schema.json#/properties/integrations.
    public struct Integrations: Codable, Sendable, Equatable, Hashable {
        /// Only an https address without a path gets anything. Nothing is sent while
        /// integrations.trace is off.
        public var otlpEndpoint: String?
        /// A run keeps the value it was made with, and a later value can only make it less.
        public var trace: ConfigGlobal.Integrations.Trace?

        public init(
            otlpEndpoint: String? = nil,
            trace: ConfigGlobal.Integrations.Trace? = nil
        ) {
            self.otlpEndpoint = otlpEndpoint
            self.trace = trace
        }

        /// A run keeps the value it was made with, and a later value can only make it less.
        ///
        /// Schema: config-global-v1.schema.json#/properties/integrations/properties/trace.
        public enum Trace: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
            case off
            case facts
            case content
        }
    }

    /// Schema: config-global-v1.schema.json#/properties/log.
    public struct Log: Codable, Sendable, Equatable, Hashable {
        public var heartbeatSeconds: Int?
        /// Hybrid needs ML-DSA-87 and ECDSA P-384; pq needs ML-DSA-87 only. aviary log verify
        /// --policy pq checks it.
        public var sealPolicy: ConfigGlobal.Log.SealPolicy?

        public init(
            heartbeatSeconds: Int? = nil,
            sealPolicy: ConfigGlobal.Log.SealPolicy? = nil
        ) {
            self.heartbeatSeconds = heartbeatSeconds
            self.sealPolicy = sealPolicy
        }

        /// Hybrid needs ML-DSA-87 and ECDSA P-384; pq needs ML-DSA-87 only. aviary log verify
        /// --policy pq checks it.
        ///
        /// Schema: config-global-v1.schema.json#/properties/log/properties/sealPolicy.
        public enum SealPolicy: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
            case hybrid
            case pq
        }
    }

    /// Schema: config-global-v1.schema.json#/properties/security.
    public struct Security: Codable, Sendable, Equatable, Hashable {
        public var canaries: Bool?
        public var pauseOnCanary: Bool?
        public var terminalFilter: Bool?

        public init(
            canaries: Bool? = nil,
            pauseOnCanary: Bool? = nil,
            terminalFilter: Bool? = nil
        ) {
            self.canaries = canaries
            self.pauseOnCanary = pauseOnCanary
            self.terminalFilter = terminalFilter
        }
    }

    /// Schema: config-global-v1.schema.json#/properties/server.
    public struct Server: Codable, Sendable, Equatable, Hashable {
        public var address: String?
        public var clientId: String?

        public init(
            address: String? = nil,
            clientId: String? = nil
        ) {
            self.address = address
            self.clientId = clientId
        }
    }

    /// Schema: config-global-v1.schema.json#/properties/storage.
    public struct Storage: Codable, Sendable, Equatable, Hashable {
        public var bodyRetentionDays: Int?
        /// 0 keeps runs forever.
        public var keepRunsDays: Int?
        public var root: String?
        public var undoRetentionDays: Int?
        public var workspaceRetentionDays: Int?

        public init(
            bodyRetentionDays: Int? = nil,
            keepRunsDays: Int? = nil,
            root: String? = nil,
            undoRetentionDays: Int? = nil,
            workspaceRetentionDays: Int? = nil
        ) {
            self.bodyRetentionDays = bodyRetentionDays
            self.keepRunsDays = keepRunsDays
            self.root = root
            self.undoRetentionDays = undoRetentionDays
            self.workspaceRetentionDays = workspaceRetentionDays
        }
    }

    /// Schema: config-global-v1.schema.json#/properties/vm.
    public struct Vm: Codable, Sendable, Equatable, Hashable {
        /// The floor of 2 GB keeps the disk from filling.
        public var freeSpacePauseGB: Int?
        /// The floor of 5 GB keeps the disk from filling. Not below vm.freeSpacePauseGB.
        public var freeSpaceStartGB: Int?
        public var memoryBudgetPercent: Int?
        /// The built-in standard profile's memory is the smaller of 12GB and 40% of physical
        /// memory.
        public var profiles: [String: ConfigGlobal.Vm.ProfilesEntry]?
        public var standbyIdleSeconds: Int?
        public var warm: ConfigGlobal.Vm.Warm?

        public init(
            freeSpacePauseGB: Int? = nil,
            freeSpaceStartGB: Int? = nil,
            memoryBudgetPercent: Int? = nil,
            profiles: [String: ConfigGlobal.Vm.ProfilesEntry]? = nil,
            standbyIdleSeconds: Int? = nil,
            warm: ConfigGlobal.Vm.Warm? = nil
        ) {
            self.freeSpacePauseGB = freeSpacePauseGB
            self.freeSpaceStartGB = freeSpaceStartGB
            self.memoryBudgetPercent = memoryBudgetPercent
            self.profiles = profiles
            self.standbyIdleSeconds = standbyIdleSeconds
            self.warm = warm
        }

        /// Schema:
        /// config-global-v1.schema.json#/properties/vm/properties/profiles/additionalProperties.
        public struct ProfilesEntry: Codable, Sendable, Equatable, Hashable {
            public var cpus: Int?
            /// Binary units: 1 MB is 1024 * 1024 bytes, 1 GB is 1024 MB. Units are case-sensitive;
            /// one optional space before the unit.
            public var memory: String?

            public init(
                cpus: Int? = nil,
                memory: String? = nil
            ) {
                self.cpus = cpus
                self.memory = memory
            }
        }

        /// Schema: config-global-v1.schema.json#/properties/vm/properties/warm.
        public struct Warm: Codable, Sendable, Equatable, Hashable {
            public var linux: Int?
            public var macos: Int?

            public init(
                linux: Int? = nil,
                macos: Int? = nil
            ) {
                self.linux = linux
                self.macos = macos
            }
        }
    }
}

/// Schema: defs-v1.schema.json#/$defs/guestOS.
public enum ConfigGuestOS: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case linux
    case macos
}

/// Build settings, set only in a Project or BaseImage file.
///
/// Schema: defs-v1.schema.json#/$defs/image.
public struct ConfigImage: Codable, Sendable, Equatable, Hashable {
    /// The only VM architecture; x86-64 binaries need image.rosetta.
    public var arch: ConfigImage.Arch?
    /// A base definition name; its OS must equal image.os. Default: ubuntu-24.04, or the default
    /// macOS base.
    public var base: String?
    public var build: ConfigImage.Build?
    /// Binary units: 1 MB is 1024 * 1024 bytes, 1 GB is 1024 MB. Units are case-sensitive; one
    /// optional space before the unit.
    public var disk: String?
    /// Linux only.
    public var distro: ConfigImage.Distro?
    /// Written to /etc/environment.
    public var env: [String: String]?
    /// Copied at build time; from can't be inside a project.
    public var files: [ConfigImage.FilesItem]?
    public var os: ConfigGuestOS?
    /// Package names, optionally name=version.
    public var packages: ConfigImage.Packages?
    /// Linux only. Holds from the next start of a run, a resume included. A build VM never gets
    /// Rosetta. On a Mac without Rosetta the run does not start; Aviary does not install it.
    public var rosetta: Bool?
    /// Map of mise tool names to exact versions.
    public var runtimes: [String: String]?
    /// Run as root, in order.
    public var steps: [ConfigImage.StepsItem]?
    /// $DOWNLOAD holds the downloaded file's path.
    public var tools: [ConfigImage.ToolsItem]?
    /// agent and root always exist.
    public var users: [ConfigImage.UsersItem]?
    public var verify: [String]?

    public init(
        arch: ConfigImage.Arch? = nil,
        base: String? = nil,
        build: ConfigImage.Build? = nil,
        disk: String? = nil,
        distro: ConfigImage.Distro? = nil,
        env: [String: String]? = nil,
        files: [ConfigImage.FilesItem]? = nil,
        os: ConfigGuestOS? = nil,
        packages: ConfigImage.Packages? = nil,
        rosetta: Bool? = nil,
        runtimes: [String: String]? = nil,
        steps: [ConfigImage.StepsItem]? = nil,
        tools: [ConfigImage.ToolsItem]? = nil,
        users: [ConfigImage.UsersItem]? = nil,
        verify: [String]? = nil
    ) {
        self.arch = arch
        self.base = base
        self.build = build
        self.disk = disk
        self.distro = distro
        self.env = env
        self.files = files
        self.os = os
        self.packages = packages
        self.rosetta = rosetta
        self.runtimes = runtimes
        self.steps = steps
        self.tools = tools
        self.users = users
        self.verify = verify
    }

    /// The only VM architecture; x86-64 binaries need image.rosetta.
    ///
    /// Schema: defs-v1.schema.json#/$defs/image/properties/arch.
    public enum Arch: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
        case arm64
    }

    /// Schema: defs-v1.schema.json#/$defs/image/properties/build.
    public struct Build: Codable, Sendable, Equatable, Hashable {
        /// mode and allow as for runs. Defaults add the OS archive and the hosts of runtimes and
        /// tools.
        public var network: ConfigImage.Build.Network?

        public init(
            network: ConfigImage.Build.Network? = nil
        ) {
            self.network = network
        }

        /// mode and allow as for runs. Defaults add the OS archive and the hosts of runtimes and
        /// tools.
        ///
        /// Schema: defs-v1.schema.json#/$defs/image/properties/build/properties/network.
        public struct Network: Codable, Sendable, Equatable, Hashable {
            public var allow: [ConfigRule]?
            public var mode: ConfigNetworkMode?

            public init(
                allow: [ConfigRule]? = nil,
                mode: ConfigNetworkMode? = nil
            ) {
                self.allow = allow
                self.mode = mode
            }
        }
    }

    /// Linux only.
    ///
    /// Schema: defs-v1.schema.json#/$defs/image/properties/distro.
    public enum Distro: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
        case ubuntu2404 = "ubuntu-24.04"
    }

    /// Schema: defs-v1.schema.json#/$defs/image/properties/files/items.
    public struct FilesItem: Codable, Sendable, Equatable, Hashable {
        public var from: String?
        public var mode: String?
        public var to: String?

        public init(
            from: String? = nil,
            mode: String? = nil,
            to: String? = nil
        ) {
            self.from = from
            self.mode = mode
            self.to = to
        }
    }

    /// Package names, optionally name=version.
    ///
    /// Schema: defs-v1.schema.json#/$defs/image/properties/packages.
    public struct Packages: Codable, Sendable, Equatable, Hashable {
        public var apt: [String]?
        public var brew: [String]?

        public init(
            apt: [String]? = nil,
            brew: [String]? = nil
        ) {
            self.apt = apt
            self.brew = brew
        }
    }

    /// Schema: defs-v1.schema.json#/$defs/image/properties/steps/items.
    public struct StepsItem: Codable, Sendable, Equatable, Hashable {
        public var name: String?
        public var run: String?
        /// Default 30 minutes.
        public var timeout: String?

        public init(
            name: String? = nil,
            run: String? = nil,
            timeout: String? = nil
        ) {
            self.name = name
            self.run = run
            self.timeout = timeout
        }
    }

    /// Schema: defs-v1.schema.json#/$defs/image/properties/tools/items.
    public struct ToolsItem: Codable, Sendable, Equatable, Hashable {
        public var install: String?
        public var name: String?
        public var sha256: String?
        public var url: String?

        public init(
            install: String? = nil,
            name: String? = nil,
            sha256: String? = nil,
            url: String? = nil
        ) {
            self.install = install
            self.name = name
            self.sha256 = sha256
            self.url = url
        }
    }

    /// Schema: defs-v1.schema.json#/$defs/image/properties/users/items.
    public struct UsersItem: Codable, Sendable, Equatable, Hashable {
        /// agent, root, or a name declared in image.users.
        public var name: String?
        public var sudo: Bool?
        public var uid: Int?

        public init(
            name: String? = nil,
            sudo: Bool? = nil,
            uid: Int? = nil
        ) {
            self.name = name
            self.sudo = sudo
            self.uid = uid
        }
    }
}

/// The way each MCP server of the Mac reaches a run.
///
/// Schema: defs-v1.schema.json#/$defs/mcp.
public struct ConfigMcp: Codable, Sendable, Equatable, Hashable {
    /// One entry per MCP server name of the project's .mcp.json or of the agent's own config on the
    /// Mac, at most 32. A server not listed is off. A Project file's entry overrides the Global
    /// entry key by key.
    public var servers: [String: ConfigMcp.ServersEntry]?

    public init(
        servers: [String: ConfigMcp.ServersEntry]? = nil
    ) {
        self.servers = servers
    }

    /// Schema: defs-v1.schema.json#/$defs/mcp/properties/servers/additionalProperties.
    public struct ServersEntry: Codable, Sendable, Equatable, Hashable {
        /// The hosts the server reaches, at most 32. In way copy or connect they become rules of
        /// the run.
        public var hosts: [String]?
        /// off: the server stays on the Mac. copy: its entry goes into the VM and runs there.
        /// connect: the VM connects to the server, through the gateway.
        public var way: ConfigMcpWay?

        public init(
            hosts: [String]? = nil,
            way: ConfigMcpWay? = nil
        ) {
            self.hosts = hosts
            self.way = way
        }
    }
}

/// off: the server stays on the Mac. copy: its entry goes into the VM and runs there. connect: the
/// VM connects to the server, through the gateway.
///
/// Schema: defs-v1.schema.json#/$defs/mcpWay.
public enum ConfigMcpWay: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case off
    case copy
    case connect
}

/// Schema: defs-v1.schema.json#/$defs/networkMode.
public enum ConfigNetworkMode: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case allowlist
    case open
    case blocked
    case agentMcp = "agent-mcp"
}

/// A Policy file, /Library/Application Support/Aviary/policy.yaml or ~/.aviary/policy.yaml. It is
/// never a level of its own and never lives in a kind folder. `force` and `defaults` take the keys
/// of the Global and Project files; that a key is of class policy (x-aviary-policy) is checked in
/// code, not here.
///
/// Schema: config-policy-v1.schema.json#.
public struct ConfigPolicy: Codable, Sendable, Equatable, Hashable {
    /// Per key path, what a lower level may choose: a list of values, a range with min and max, or
    /// for a ceiling list its patterns. The forms are checked in code, since the schema subset has
    /// no choice between types.
    public var allow: ConfigOpenObject?
    /// Values that replace the built-in defaults; the person may change them.
    public var defaults: ConfigPolicy.Defaults?
    /// Values no level may change.
    public var force: ConfigPolicy.Force?
    /// The policy's name, shown to the person.
    public var id: String?
    public var kind: String?
    /// Currently 1; the version gate handles other values.
    public var schema: Int?
    /// Rises with each change of the policy.
    public var version: Int?

    public init(
        allow: ConfigOpenObject? = nil,
        defaults: ConfigPolicy.Defaults? = nil,
        force: ConfigPolicy.Force? = nil,
        id: String? = nil,
        kind: String? = nil,
        schema: Int? = nil,
        version: Int? = nil
    ) {
        self.allow = allow
        self.defaults = defaults
        self.force = force
        self.id = id
        self.kind = kind
        self.schema = schema
        self.version = version
    }

    /// Values that replace the built-in defaults; the person may change them.
    ///
    /// Schema: config-policy-v1.schema.json#/properties/defaults.
    public struct Defaults: Codable, Sendable, Equatable, Hashable {
        public var access: ConfigGlobal.Access?
        public var advanced: ConfigGlobal.Advanced?
        /// One entry per agent id, such as claude-code, codex or droid.
        public var agents: [String: ConfigGlobal.AgentsEntry]?
        public var app: ConfigGlobal.App?
        public var desktop: ConfigGlobal.Desktop?
        /// Local log. On: when the log cannot be written, the project's runs are paused until the
        /// person resumes them. Off: the person is told and the log writes what it can, but nothing
        /// is paused; the run's first lifecycle event says failClosed false.
        public var failClosed: Bool?
        public var features: ConfigGlobal.Features?
        /// Build settings, set only in a Project or BaseImage file.
        public var image: ConfigImage?
        public var images: ConfigGlobal.Images?
        public var integrations: ConfigGlobal.Integrations?
        public var log: ConfigGlobal.Log?
        /// The way each MCP server of the Mac reaches a run.
        public var mcp: ConfigMcp?
        /// The run section shared by every kind. Each key carries the levels that may set it; a key
        /// set at another level is refused after the schema pass.
        public var run: ConfigRun?
        public var security: ConfigGlobal.Security?
        public var server: ConfigGlobal.Server?
        public var storage: ConfigGlobal.Storage?
        public var vm: ConfigGlobal.Vm?

        public init(
            access: ConfigGlobal.Access? = nil,
            advanced: ConfigGlobal.Advanced? = nil,
            agents: [String: ConfigGlobal.AgentsEntry]? = nil,
            app: ConfigGlobal.App? = nil,
            desktop: ConfigGlobal.Desktop? = nil,
            failClosed: Bool? = nil,
            features: ConfigGlobal.Features? = nil,
            image: ConfigImage? = nil,
            images: ConfigGlobal.Images? = nil,
            integrations: ConfigGlobal.Integrations? = nil,
            log: ConfigGlobal.Log? = nil,
            mcp: ConfigMcp? = nil,
            run: ConfigRun? = nil,
            security: ConfigGlobal.Security? = nil,
            server: ConfigGlobal.Server? = nil,
            storage: ConfigGlobal.Storage? = nil,
            vm: ConfigGlobal.Vm? = nil
        ) {
            self.access = access
            self.advanced = advanced
            self.agents = agents
            self.app = app
            self.desktop = desktop
            self.failClosed = failClosed
            self.features = features
            self.image = image
            self.images = images
            self.integrations = integrations
            self.log = log
            self.mcp = mcp
            self.run = run
            self.security = security
            self.server = server
            self.storage = storage
            self.vm = vm
        }
    }

    /// Values no level may change.
    ///
    /// Schema: config-policy-v1.schema.json#/properties/force.
    public struct Force: Codable, Sendable, Equatable, Hashable {
        public var access: ConfigGlobal.Access?
        public var advanced: ConfigGlobal.Advanced?
        /// One entry per agent id, such as claude-code, codex or droid.
        public var agents: [String: ConfigGlobal.AgentsEntry]?
        public var app: ConfigGlobal.App?
        public var desktop: ConfigGlobal.Desktop?
        /// Local log. On: when the log cannot be written, the project's runs are paused until the
        /// person resumes them. Off: the person is told and the log writes what it can, but nothing
        /// is paused; the run's first lifecycle event says failClosed false.
        public var failClosed: Bool?
        public var features: ConfigGlobal.Features?
        /// Build settings, set only in a Project or BaseImage file.
        public var image: ConfigImage?
        public var images: ConfigGlobal.Images?
        public var integrations: ConfigGlobal.Integrations?
        public var log: ConfigGlobal.Log?
        /// The way each MCP server of the Mac reaches a run.
        public var mcp: ConfigMcp?
        /// The run section shared by every kind. Each key carries the levels that may set it; a key
        /// set at another level is refused after the schema pass.
        public var run: ConfigRun?
        public var security: ConfigGlobal.Security?
        public var server: ConfigGlobal.Server?
        public var storage: ConfigGlobal.Storage?
        public var vm: ConfigGlobal.Vm?

        public init(
            access: ConfigGlobal.Access? = nil,
            advanced: ConfigGlobal.Advanced? = nil,
            agents: [String: ConfigGlobal.AgentsEntry]? = nil,
            app: ConfigGlobal.App? = nil,
            desktop: ConfigGlobal.Desktop? = nil,
            failClosed: Bool? = nil,
            features: ConfigGlobal.Features? = nil,
            image: ConfigImage? = nil,
            images: ConfigGlobal.Images? = nil,
            integrations: ConfigGlobal.Integrations? = nil,
            log: ConfigGlobal.Log? = nil,
            mcp: ConfigMcp? = nil,
            run: ConfigRun? = nil,
            security: ConfigGlobal.Security? = nil,
            server: ConfigGlobal.Server? = nil,
            storage: ConfigGlobal.Storage? = nil,
            vm: ConfigGlobal.Vm? = nil
        ) {
            self.access = access
            self.advanced = advanced
            self.agents = agents
            self.app = app
            self.desktop = desktop
            self.failClosed = failClosed
            self.features = features
            self.image = image
            self.images = images
            self.integrations = integrations
            self.log = log
            self.mcp = mcp
            self.run = run
            self.security = security
            self.server = server
            self.storage = storage
            self.vm = vm
        }
    }
}

/// A Project file, ~/.aviary/projects/<project-id>/config.yaml. Its run section and every
/// agents.<agent-id>.run section are the Project level (P); image keys are build settings.
///
/// Schema: config-project-v1.schema.json#.
public struct ConfigProject: Codable, Sendable, Equatable, Hashable {
    /// One entry per agent id: the Project level for that agent only, with the run keys the Project
    /// level may set. Version 1 refuses this section.
    public var agents: [String: ConfigProject.AgentsEntry]?
    /// Local log. On: when the log cannot be written, the project's runs are paused until the
    /// person resumes them. Off: the person is told and the log writes what it can, but nothing is
    /// paused; the run's first lifecycle event says failClosed false.
    public var failClosed: Bool?
    /// Build settings, set only in a Project or BaseImage file.
    public var image: ConfigImage?
    public var kind: String?
    /// The way each MCP server of the Mac reaches a run.
    public var mcp: ConfigMcp?
    /// All three keys are required: the project is found by its path.
    public var project: ConfigProject.Project?
    /// The run section shared by every kind. Each key carries the levels that may set it; a key set
    /// at another level is refused after the schema pass.
    public var run: ConfigRun?
    /// Currently 1; the version gate handles other values.
    public var schema: Int?

    public init(
        agents: [String: ConfigProject.AgentsEntry]? = nil,
        failClosed: Bool? = nil,
        image: ConfigImage? = nil,
        kind: String? = nil,
        mcp: ConfigMcp? = nil,
        project: ConfigProject.Project? = nil,
        run: ConfigRun? = nil,
        schema: Int? = nil
    ) {
        self.agents = agents
        self.failClosed = failClosed
        self.image = image
        self.kind = kind
        self.mcp = mcp
        self.project = project
        self.run = run
        self.schema = schema
    }

    /// Schema: config-project-v1.schema.json#/properties/agents/additionalProperties.
    public struct AgentsEntry: Codable, Sendable, Equatable, Hashable {
        /// The run section shared by every kind. Each key carries the levels that may set it; a key
        /// set at another level is refused after the schema pass.
        public var run: ConfigRun?

        public init(
            run: ConfigRun? = nil
        ) {
            self.run = run
        }
    }

    /// All three keys are required: the project is found by its path.
    ///
    /// Schema: config-project-v1.schema.json#/properties/project.
    public struct Project: Codable, Sendable, Equatable, Hashable {
        /// The folder name plus 6 hex characters of a hash of its path at creation, such as
        /// payments-api-3f9a2c. The hex digits are in lower case.
        public var id: String?
        public var name: String?
        /// The project's folder on the Mac; the project is found by this path. Whether it exists
        /// and is a folder that Aviary allows is checked in the meaning pass.
        public var path: String?

        public init(
            id: String? = nil,
            name: String? = nil,
            path: String? = nil
        ) {
            self.id = id
            self.name = name
            self.path = path
        }
    }
}

/// Schema: rule.schema.json#.
public struct ConfigRule: Codable, Sendable, Equatable, Hashable {
    /// A credential slot, or absent.
    public var credential: String?
    /// An exact host name, or *.example.com for every subdomain of example.com but not example.com
    /// itself.
    public var host: String?
    /// Rule ids, credential slot names and request schema names.
    public var id: String?
    /// 1 MiB unless the rule says otherwise.
    public var maxRequestBytes: Int?
    public var methods: [String]?
    public var name: String?
    public var paths: [String]?
    public var port: Int?
    /// http is HTTP or HTTPS; tcp is an opaque stream to one host and port and can't carry a
    /// credential.
    public var `protocol`: ConfigRule.ProtocolValue?
    /// A request schema the body must match.
    public var schema: String?
    public var websocket: Bool?

    public init(
        credential: String? = nil,
        host: String? = nil,
        id: String? = nil,
        maxRequestBytes: Int? = nil,
        methods: [String]? = nil,
        name: String? = nil,
        paths: [String]? = nil,
        port: Int? = nil,
        `protocol`: ConfigRule.ProtocolValue? = nil,
        schema: String? = nil,
        websocket: Bool? = nil
    ) {
        self.credential = credential
        self.host = host
        self.id = id
        self.maxRequestBytes = maxRequestBytes
        self.methods = methods
        self.name = name
        self.paths = paths
        self.port = port
        self.protocol = `protocol`
        self.schema = schema
        self.websocket = websocket
    }

    /// http is HTTP or HTTPS; tcp is an opaque stream to one host and port and can't carry a
    /// credential.
    ///
    /// Schema: rule.schema.json#/properties/protocol.
    public enum ProtocolValue: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
        case http
        case tcp
    }
}

/// The run section shared by every kind. Each key carries the levels that may set it; a key set at
/// another level is refused after the schema pass.
///
/// Schema: defs-v1.schema.json#/$defs/run.
public struct ConfigRun: Codable, Sendable, Equatable, Hashable {
    public var agent: ConfigRun.Agent?
    public var changes: ConfigRun.Changes?
    public var context: ConfigRun.Context?
    /// Merged; never secrets, which belong in credential slots.
    public var env: [String: String]?
    public var filesystem: ConfigRun.Filesystem?
    public var guest: ConfigRun.Guest?
    public var image: ConfigRun.Image?
    public var keepRunning: Bool?
    /// No default in the file: a session run has no limit and a task run ends after 120 minutes.
    public var maxMinutes: Int?
    /// No default: without a value nothing is counted.
    public var maxModelCalls: Int?
    public var network: ConfigRun.Network?
    /// Ports of the VM forwarded to 127.0.0.1 and ::1 of the Mac, at most 16, each Mac port at or
    /// above 1024 and listed once. The Run level's list replaces the Project's list.
    public var ports: [String]?
    /// Expands to the four dimensions.
    public var profile: ConfigSecurityProfile?
    public var restart: ConfigRun.Restart?
    public var security: ConfigRun.Security?
    public var vm: ConfigRun.Vm?

    public init(
        agent: ConfigRun.Agent? = nil,
        changes: ConfigRun.Changes? = nil,
        context: ConfigRun.Context? = nil,
        env: [String: String]? = nil,
        filesystem: ConfigRun.Filesystem? = nil,
        guest: ConfigRun.Guest? = nil,
        image: ConfigRun.Image? = nil,
        keepRunning: Bool? = nil,
        maxMinutes: Int? = nil,
        maxModelCalls: Int? = nil,
        network: ConfigRun.Network? = nil,
        ports: [String]? = nil,
        profile: ConfigSecurityProfile? = nil,
        restart: ConfigRun.Restart? = nil,
        security: ConfigRun.Security? = nil,
        vm: ConfigRun.Vm? = nil
    ) {
        self.agent = agent
        self.changes = changes
        self.context = context
        self.env = env
        self.filesystem = filesystem
        self.guest = guest
        self.image = image
        self.keepRunning = keepRunning
        self.maxMinutes = maxMinutes
        self.maxModelCalls = maxModelCalls
        self.network = network
        self.ports = ports
        self.profile = profile
        self.restart = restart
        self.security = security
        self.vm = vm
    }

    /// Schema: defs-v1.schema.json#/$defs/run/properties/agent.
    public struct Agent: Codable, Sendable, Equatable, Hashable {
        /// Added before the user's own arguments.
        public var args: [String]?
        /// The agent's effort level, one of the agent definition's effortLevels; passed through its
        /// effortArgs.
        public var effort: String?
        /// How Aviary replaces the finished turns of a Claude Code conversation with a summary when
        /// the prompt cache has expired or the context is full: off, rules (a summary made by
        /// rules) or model (the agent writes a turn summary). Not set: off.
        public var fold: ConfigFoldMode?
        /// The hook set of the agent's definition (context.hookSets) that Aviary adds to the run,
        /// or none. Not set: none. The guest runs it as the agent's managed hooks.
        public var hookSet: String?
        public var importSettings: Bool?
        public var mcp: ConfigRun.Agent.Mcp?
        /// The agent's model, passed through the agent definition's modelArgs. Letters, digits,
        /// '.', '-', '_', '[', ']'; at most 64 characters; not starting with '-'.
        public var model: String?
        public var modelGateway: ConfigRun.Agent.ModelGateway?
        /// The sign-in way of the run's agent: the id of a way in the credentials block of the
        /// agent's definition. Not set: the only way that has a stored credential, or the first in
        /// the definition's order when several have one.
        public var signIn: String?
        public var skipPermissions: Bool?
        /// Whether a Claude Code run gets Aviary's subagents and its work method. Not set: true.
        public var subagents: Bool?

        public init(
            args: [String]? = nil,
            effort: String? = nil,
            fold: ConfigFoldMode? = nil,
            hookSet: String? = nil,
            importSettings: Bool? = nil,
            mcp: ConfigRun.Agent.Mcp? = nil,
            model: String? = nil,
            modelGateway: ConfigRun.Agent.ModelGateway? = nil,
            signIn: String? = nil,
            skipPermissions: Bool? = nil,
            subagents: Bool? = nil
        ) {
            self.args = args
            self.effort = effort
            self.fold = fold
            self.hookSet = hookSet
            self.importSettings = importSettings
            self.mcp = mcp
            self.model = model
            self.modelGateway = modelGateway
            self.signIn = signIn
            self.skipPermissions = skipPermissions
            self.subagents = subagents
        }

        /// Schema: defs-v1.schema.json#/$defs/run/properties/agent/properties/mcp.
        public struct Mcp: Codable, Sendable, Equatable, Hashable {
            /// The MCP servers of the project's .mcp.json the agent may load, at most 32. Not set:
            /// Aviary adds nothing and the agent loads what it has. An empty list: no MCP server at
            /// all. The Run level's list replaces the Project's list.
            public var allow: [String]?

            public init(
                allow: [String]? = nil
            ) {
                self.allow = allow
            }
        }

        /// Schema: defs-v1.schema.json#/$defs/run/properties/agent/properties/modelGateway.
        public struct ModelGateway: Codable, Sendable, Equatable, Hashable {
            /// The address of a model gateway in the place of the provider, with what stands before
            /// the paths of the provider's API and no slash at the end. It is on port 443. The
            /// agent then signs in with a key for this address, and the hosts of its providers are
            /// closed. Not a project key: a project's file could send the key to another host. Not
            /// set: the provider.
            public var address: String?
            /// What one run may cost at the model gateway, in the gateway's own unit. The gateway
            /// counts and refuses. Without an address it does nothing.
            public var ceiling: Int?

            public init(
                address: String? = nil,
                ceiling: Int? = nil
            ) {
                self.address = address
                self.ceiling = ceiling
            }
        }
    }

    /// Schema: defs-v1.schema.json#/$defs/run/properties/changes.
    public struct Changes: Codable, Sendable, Equatable, Hashable {
        /// Isolated workspace only.
        public var apply: ConfigChangeApply?
        public var limits: ConfigRun.Changes.Limits?
        public var openReviewWindow: Bool?
        /// Union, added to the defaults.
        public var protected: [String]?
        public var protectedDefaults: Bool?
        /// turn-end is reserved and refused in version 1.
        public var review: ConfigChangeReview?

        public init(
            apply: ConfigChangeApply? = nil,
            limits: ConfigRun.Changes.Limits? = nil,
            openReviewWindow: Bool? = nil,
            protected: [String]? = nil,
            protectedDefaults: Bool? = nil,
            review: ConfigChangeReview? = nil
        ) {
            self.apply = apply
            self.limits = limits
            self.openReviewWindow = openReviewWindow
            self.protected = protected
            self.protectedDefaults = protectedDefaults
            self.review = review
        }

        /// Schema: defs-v1.schema.json#/$defs/run/properties/changes/properties/limits.
        public struct Limits: Codable, Sendable, Equatable, Hashable {
            /// Binary units: 1 MB is 1024 * 1024 bytes, 1 GB is 1024 MB. Units are case-sensitive;
            /// one optional space before the unit.
            public var maxBytes: String?
            public var maxDeletionPercent: Int?
            public var maxDeletions: Int?
            public var maxFiles: Int?

            public init(
                maxBytes: String? = nil,
                maxDeletionPercent: Int? = nil,
                maxDeletions: Int? = nil,
                maxFiles: Int? = nil
            ) {
                self.maxBytes = maxBytes
                self.maxDeletionPercent = maxDeletionPercent
                self.maxDeletions = maxDeletions
                self.maxFiles = maxFiles
            }
        }
    }

    /// Schema: defs-v1.schema.json#/$defs/run/properties/context.
    public struct Context: Codable, Sendable, Equatable, Hashable {
        /// Sift on the agent's tool results, for an agent whose definition has context.sift. cap:
        /// cut a very long output; smart: shorten by rules as well.
        public var sift: ConfigRun.Context.Sift?

        public init(
            sift: ConfigRun.Context.Sift? = nil
        ) {
            self.sift = sift
        }

        /// Sift on the agent's tool results, for an agent whose definition has context.sift. cap:
        /// cut a very long output; smart: shorten by rules as well.
        ///
        /// Schema: defs-v1.schema.json#/$defs/run/properties/context/properties/sift.
        public enum Sift: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
            case off
            case cap
            case smart
        }
    }

    /// Schema: defs-v1.schema.json#/$defs/run/properties/filesystem.
    public struct Filesystem: Codable, Sendable, Equatable, Hashable {
        public var direct: ConfigRun.Filesystem.Direct?
        public var mode: ConfigFilesystemMode?
        /// Files changed on the Mac during an isolated run reach the workspace when the agent has
        /// not changed them; a path changed on both sides is listed, not written.
        public var syncFromMac: Bool?
        /// Replaces the default list.
        public var vmLocal: [String]?
        /// Further folders of the Mac, cloned into the run and read-only in the VM at the same
        /// path. At most 8, each listed once; no folder may be or lie under another. The Run
        /// level's list replaces the Project's list.
        public var volumes: [String]?

        public init(
            direct: ConfigRun.Filesystem.Direct? = nil,
            mode: ConfigFilesystemMode? = nil,
            syncFromMac: Bool? = nil,
            vmLocal: [String]? = nil,
            volumes: [String]? = nil
        ) {
            self.direct = direct
            self.mode = mode
            self.syncFromMac = syncFromMac
            self.vmLocal = vmLocal
            self.volumes = volumes
        }

        /// Schema: defs-v1.schema.json#/$defs/run/properties/filesystem/properties/direct.
        public struct Direct: Codable, Sendable, Equatable, Hashable {
            /// Start snapshot.
            public var snapshot: Bool?

            public init(
                snapshot: Bool? = nil
            ) {
                self.snapshot = snapshot
            }
        }
    }

    /// Schema: defs-v1.schema.json#/$defs/run/properties/guest.
    public struct Guest: Codable, Sendable, Equatable, Hashable {
        /// Linux only for values other than agent.
        public var user: String?

        public init(
            user: String? = nil
        ) {
            self.user = user
        }
    }

    /// Schema: defs-v1.schema.json#/$defs/run/properties/image.
    public struct Image: Codable, Sendable, Equatable, Hashable {
        /// Pins a retained Ready version (--image v3).
        public var version: Int?

        public init(
            version: Int? = nil
        ) {
            self.version = version
        }
    }

    /// Schema: defs-v1.schema.json#/$defs/run/properties/network.
    public struct Network: Codable, Sendable, Equatable, Hashable {
        /// Union across levels; Run adds with --allow host[:port].
        public var allow: [ConfigRule]?
        /// Union; CIDR ranges within the private ranges.
        public var allowPrivate: [String]?
        /// Union; IPv4 or IPv6 addresses and ranges a run may not reach, at most 256. It only
        /// blocks; it never opens an address.
        public var blockAddresses: [String]?
        /// The countries whose addresses a run may not reach, at most 250. The highest level that
        /// sets the list wins, so an empty list lifts the default.
        public var blockCountries: [String]?
        /// Union; applies in both modes.
        public var deny: [String]?
        /// Union; lists allow-rule ids to drop; can't drop the agent definition's own rules.
        public var disable: [String]?
        public var mode: ConfigNetworkMode?
        /// Open mode only.
        public var quic: Bool?
        /// Metadata is always recorded.
        public var recordBodies: Bool?
        public var registry: ConfigRun.Network.Registry?
        /// Union; the hosts whose TLS av-proxy does not end, port 443 only. In allowlist mode the
        /// host must also be allowed; deny and the firewall win.
        public var tlsPassthrough: [String]?

        public init(
            allow: [ConfigRule]? = nil,
            allowPrivate: [String]? = nil,
            blockAddresses: [String]? = nil,
            blockCountries: [String]? = nil,
            deny: [String]? = nil,
            disable: [String]? = nil,
            mode: ConfigNetworkMode? = nil,
            quic: Bool? = nil,
            recordBodies: Bool? = nil,
            registry: ConfigRun.Network.Registry? = nil,
            tlsPassthrough: [String]? = nil
        ) {
            self.allow = allow
            self.allowPrivate = allowPrivate
            self.blockAddresses = blockAddresses
            self.blockCountries = blockCountries
            self.deny = deny
            self.disable = disable
            self.mode = mode
            self.quic = quic
            self.recordBodies = recordBodies
            self.registry = registry
            self.tlsPassthrough = tlsPassthrough
        }

        /// Schema: defs-v1.schema.json#/$defs/run/properties/network/properties/registry.
        public struct Registry: Codable, Sendable, Equatable, Hashable {
            public var cooldownDays: Int?
            public var installScripts: Bool?

            public init(
                cooldownDays: Int? = nil,
                installScripts: Bool? = nil
            ) {
                self.cooldownDays = cooldownDays
                self.installScripts = installScripts
            }
        }
    }

    /// Schema: defs-v1.schema.json#/$defs/run/properties/restart.
    public enum Restart: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
        case afterRestart = "after-restart"
        case always
        case never
    }

    /// Schema: defs-v1.schema.json#/$defs/run/properties/security.
    public struct Security: Codable, Sendable, Equatable, Hashable {
        /// Union, added to the built-in list.
        public var exclude: [String]?

        public init(
            exclude: [String]? = nil
        ) {
            self.exclude = exclude
        }
    }

    /// Schema: defs-v1.schema.json#/$defs/run/properties/vm.
    public struct Vm: Codable, Sendable, Equatable, Hashable {
        /// Overrides the profile's value.
        public var cpus: Int?
        /// Overrides the profile's value.
        public var memory: String?
        /// A name in vm.profiles.
        public var profile: String?

        public init(
            cpus: Int? = nil,
            memory: String? = nil,
            profile: String? = nil
        ) {
            self.cpus = cpus
            self.memory = memory
            self.profile = profile
        }
    }
}

/// Schema: defs-v1.schema.json#/$defs/securityProfile.
public enum ConfigSecurityProfile: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case strict
    case openNetwork = "open-network"
    case direct
    case fullAccess = "full-access"
}

// MARK: - Key table

/// Every key path of each configuration kind, read from the schemas: the one place a key is
/// defined. `*` stands for any key of a map.
public enum ConfigKeyTable {
    /// The key paths of a kind, sorted.
    public static func keys(for kind: ConfigKind) -> [ConfigKeyInfo] {
        switch kind {
        case .agent: return agent
        case .baseImage: return baseImage
        case .global: return global
        case .policy: return policy
        case .project: return project
        }
    }

    /// The keys of the Agent kind (config-agent-v1.schema.json).
    public static let agent: [ConfigKeyInfo] = [
        ConfigKeyInfo(path: "baseImage", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "baseImage.version",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(path: "definition", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(path: "id", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(path: "kind", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(path: "run", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(path: "run.agent", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "run.agent.args",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .replace,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Free text for the agent; what an argument opens only the agent knows.",
            title: "Agent arguments",
            group: "Agent",
            help: "Sets the command line arguments passed to the agent."
        ),
        ConfigKeyInfo(
            path: "run.agent.effort",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It changes the cost of a turn, not what the agent may do.",
            title: "Effort",
            group: "Agent",
            help: "Sets how much effort the agent puts into each answer."
        ),
        ConfigKeyInfo(
            path: "run.agent.fold",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: "use off, rules or model",
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It changes what the model reads, not what the agent may do.",
            title: "Fold turns",
            group: "Agent",
            help: "Replaces finished turns with a summary to keep the context small."
        ),
        ConfigKeyInfo(
            path: "run.agent.hookSet",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "The sets are names in the definition of the agent.",
            title: "Hook set",
            group: "Agent",
            help: "Picks the set of hooks Aviary adds to the agent, or none."
        ),
        ConfigKeyInfo(
            path: "run.agent.importSettings",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: false,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only false, so nothing tells two values apart.",
            title: "Import settings",
            group: "Agent",
            help: "Not used in this version. True is refused."
        ),
        ConfigKeyInfo(
            path: "run.agent.mcp",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.mcp.allow",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .both,
            part: .agent,
            order: .fewer,
            orderReason: "Only listed servers are loaded. No list at all loads every server.",
            title: "MCP servers",
            group: "Agent",
            help: "Lists the MCP servers of the project the agent may load."
        ),
        ConfigKeyInfo(
            path: "run.agent.model",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "The models are names; none is stricter.",
            title: "Model",
            group: "Agent",
            help: "Sets the model the agent uses."
        ),
        ConfigKeyInfo(
            path: "run.agent.modelGateway",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.modelGateway.address",
            keyClass: .run,
            levels: [.global, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "No address is stricter than another.",
            title: "Model gateway",
            group: "Agent",
            help: "Sends the agent's calls to this address and not to the provider."
        ),
        ConfigKeyInfo(
            path: "run.agent.modelGateway.ceiling",
            keyClass: .run,
            levels: [.global, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: .lower,
            orderReason: "The run may cost less. Without a value the gateway's own ceilings hold.",
            title: "Ceiling of a run",
            group: "Agent",
            help: "The most that one run may cost at the model gateway, in the gateway's unit."
        ),
        ConfigKeyInfo(
            path: "run.agent.signIn",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "The ways are names in the definition of the agent.",
            title: "Sign-in",
            group: "Agent",
            help: "Picks the way the agent signs in."
        ),
        ConfigKeyInfo(
            path: "run.agent.skipPermissions",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: .chains([[false, true]]),
            orderReason: "Off: the agent starts by asking before it acts.",
            title: "Permissions",
            group: "Agent",
            help: "Lets the agent act without asking for each permission. The VM still limits it."
        ),
        ConfigKeyInfo(
            path: "run.agent.subagents",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It adds files the agent reads, and no right.",
            title: "Subagents",
            group: "Agent",
            help: "Gives a Claude Code run Aviary's subagents and its work method."
        ),
        ConfigKeyInfo(
            path: "run.changes",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.apply",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "manual",
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only manual, so nothing tells two values apart.",
            title: "Apply changes",
            group: "Changes",
            help: "Sets how changes apply. Only manual works in this version; you apply them."
        ),
        ConfigKeyInfo(
            path: "run.changes.limits",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: [
                "maxBytes": "20 MB",
                "maxDeletionPercent": 20,
                "maxDeletions": 50,
                "maxFiles": 200,
            ],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.limits.maxBytes",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: "20 MB",
            hint: "write a whole number and MB or GB, for example 16GB or 20 MB",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Most bytes changed",
            group: "Changes",
            help: "Not used in this version. A limit is refused."
        ),
        ConfigKeyInfo(
            path: "run.changes.limits.maxDeletionPercent",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 20,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Most deletion share",
            group: "Changes",
            help: "Not used in this version. A limit is refused."
        ),
        ConfigKeyInfo(
            path: "run.changes.limits.maxDeletions",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 50,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Most deletions",
            group: "Changes",
            help: "Not used in this version. A limit is refused."
        ),
        ConfigKeyInfo(
            path: "run.changes.limits.maxFiles",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 200,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Most files changed",
            group: "Changes",
            help: "Not used in this version. A limit is refused."
        ),
        ConfigKeyInfo(
            path: "run.changes.openReviewWindow",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil,
            policyClass: .preference,
            title: "Open review window",
            group: "Changes",
            help: "Not used in this version. Open the review window yourself from the app."
        ),
        ConfigKeyInfo(
            path: "run.changes.protected",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "A listed file is changed only with an approval of its own.",
            title: "Protected files",
            group: "Changes",
            help: "Lists file patterns the agent may not change without your approval."
        ),
        ConfigKeyInfo(
            path: "run.changes.protectedDefaults",
            keyClass: .run,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([[true, false]]),
            orderReason: "On: the built-in list of protected files holds too.",
            title: "Built-in protected files",
            group: "Changes",
            help: "Protects files such as .git and shell profiles. Off drops the built-in list."
        ),
        ConfigKeyInfo(
            path: "run.changes.review",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: "run-end",
            hint: "use run-end",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only run-end, so nothing tells two values apart.",
            title: "Review changes",
            group: "Changes",
            help: "Sets when you review changes. Only run-end works in this version."
        ),
        ConfigKeyInfo(
            path: "run.context",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.context.sift",
            keyClass: .run,
            levels: [.global, .project, .run],
            defaultValue: "off",
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It shortens what the agent reads; the log keeps the whole.",
            title: "Output sifting",
            group: "Context",
            help: "Shortens long command output before the agent reads it."
        ),
        ConfigKeyInfo(
            path: "run.env",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Free text; two values of one variable cannot be compared.",
            title: "Environment variables",
            group: "Advanced",
            help: "Sets environment variables in the VM. A forced entry of a policy wins."
        ),
        ConfigKeyInfo(
            path: "run.filesystem",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.filesystem.direct",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.filesystem.direct.snapshot",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .chains([[true, false]]),
            orderReason: "On: there is a copy to go back to.",
            title: "Snapshot direct runs",
            group: "Folders",
            help: "Takes a snapshot before a run that works on the folder itself, so you can undo."
        ),
        ConfigKeyInfo(
            path: "run.filesystem.mode",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "isolated",
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([["isolated", "direct"]]),
            orderReason: "isolated works on a copy, direct on the folder itself.",
            title: "Folder access",
            group: "Folders",
            help: "Sets how the agent reaches the project folder: a copy, or the folder itself."
        ),
        ConfigKeyInfo(
            path: "run.filesystem.syncFromMac",
            keyClass: .run,
            levels: [.global, .project, .run],
            defaultValue: true,
            hint: nil,
            policyClass: .preference,
            title: "Sync from the Mac",
            group: "Folders",
            help: "Copies files changed on the Mac into the workspace of an isolated run."
        ),
        ConfigKeyInfo(
            path: "run.filesystem.vmLocal",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: [
                "node_modules",
                ".venv",
                "venv",
                "target",
                ".gradle",
                "DerivedData",
                "__pycache__",
                ".pytest_cache",
            ],
            hint: nil,
            policyClass: .preference,
            title: "VM-only paths",
            group: "Folders",
            help: "Lists paths that stay inside the VM and never sync back to the Mac."
        ),
        ConfigKeyInfo(
            path: "run.filesystem.volumes",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .mac,
            part: .run,
            order: .fewer,
            orderReason: "Each entry is one more folder of the Mac in the machine.",
            title: "Further folders",
            group: "Folders",
            help: "Lists more Mac folders that the VM may mount."
        ),
        ConfigKeyInfo(path: "run.guest", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "run.guest.user",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "agent",
            hint: "use agent, root or a user declared in image.users",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only agent, so nothing tells two values apart.",
            title: "Guest user",
            group: "Access",
            help: "Names the user the agent runs as in the VM. Only agent works in this version."
        ),
        ConfigKeyInfo(path: "run.image", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "run.image.version",
            keyClass: .run,
            levels: [.run],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Image",
            group: "Image",
            help: "Shows the image version the run booted."
        ),
        ConfigKeyInfo(
            path: "run.keepRunning",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: false,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .chains([[false, true]]),
            orderReason: "Off: a restart ends the run.",
            title: "Keep running",
            group: "Virtual machine",
            help: "Keeps a run up until you stop it, also across a restart of the Mac."
        ),
        ConfigKeyInfo(
            path: "run.maxMinutes",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "The run ends sooner. Without a value a session has no limit.",
            title: "Longest run",
            group: "Virtual machine",
            help: "Ends a run after this many minutes. Not set: 120 for a task, else no limit."
        ),
        ConfigKeyInfo(
            path: "run.maxModelCalls",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "The run ends sooner. Without a value a run has no limit.",
            title: "Most model calls",
            group: "Virtual machine",
            help: "Ends a run at more than this many calls to a model. Not set: no limit."
        ),
        ConfigKeyInfo(
            path: "run.network",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.allow",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "A rule opens a host in mode allowlist, but limits its host in mode open.",
            title: "Allowed hosts",
            group: "Network",
            help: "Lists the hosts the VM may reach in allow list mode."
        ),
        ConfigKeyInfo(
            path: "run.network.allowPrivate",
            keyClass: .run,
            levels: [.project],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .both,
            part: .run,
            order: .fewer,
            orderReason: "Private addresses are closed but for the listed ones.",
            title: "Private addresses",
            group: "Firewall",
            help: "Lists private network addresses the VM may reach. All others stay blocked."
        ),
        ConfigKeyInfo(
            path: "run.network.blockAddresses",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "A listed address is never reached.",
            title: "Blocked addresses",
            group: "Firewall",
            help: "Lists addresses and CIDR ranges the VM may never reach."
        ),
        ConfigKeyInfo(
            path: "run.network.blockCountries",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: ["KP"],
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "An address of a listed country is never reached.",
            title: "Blocked countries",
            group: "Firewall",
            help: "Lists countries by two-letter code. The VM may not reach hosts there."
        ),
        ConfigKeyInfo(
            path: "run.network.deny",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "A listed host is never reached, in every mode.",
            title: "Blocked domains",
            group: "Firewall",
            help: "Lists domains the VM may never reach, whatever else is allowed."
        ),
        ConfigKeyInfo(
            path: "run.network.disable",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It takes rules away; see run.network.allow.",
            title: "Disabled rules",
            group: "Network",
            help: "Switches off built-in allow rules by name. It never removes a rule of a policy."
        ),
        ConfigKeyInfo(
            path: "run.network.mode",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "open",
            hint: "deny-by-default is \"allowlist\"",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([["blocked", "allowlist", "open"], ["blocked", "agent-mcp"]]),
            orderReason: "Each reaches more than the last; only agent-mcp opens ports of the Mac.",
            title: "Mode",
            group: "Network",
            help: "Sets the network mode: an allow list, or open with a block list."
        ),
        ConfigKeyInfo(
            path: "run.network.quic",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: false,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only false, so nothing tells two values apart.",
            title: "Allow QUIC",
            group: "Network",
            help: "Not used in this version. QUIC stays off and true is refused."
        ),
        ConfigKeyInfo(
            path: "run.network.recordBodies",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "On keeps more proof, off less private text; each is strict for somebody.",
            title: "Record bodies",
            group: "Network",
            help: "Saves request and response bodies. Off keeps headers and the conversation."
        ),
        ConfigKeyInfo(
            path: "run.network.registry",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.registry.cooldownDays",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 7,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only 0, so nothing tells two values apart.",
            title: "Package cooldown",
            group: "Network",
            help: "Not used in this version. Only 0 is accepted."
        ),
        ConfigKeyInfo(
            path: "run.network.registry.installScripts",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: false,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only true, so nothing tells two values apart.",
            title: "Install scripts",
            group: "Network",
            help: "Not used in this version. Install scripts stay allowed; false is refused."
        ),
        ConfigKeyInfo(
            path: "run.network.tlsPassthrough",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .both,
            part: .run,
            order: .fewer,
            orderReason: "The traffic of a listed host is not read or checked.",
            title: "Bypass hosts",
            group: "Firewall",
            help: "Lists hosts whose encrypted traffic passes the proxy without inspection."
        ),
        ConfigKeyInfo(
            path: "run.ports",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .mac,
            part: .run,
            order: .fewer,
            orderReason: "Each entry opens one port of the machine to the Mac.",
            title: "Ports",
            group: "Ports",
            help: "Lists ports forwarded from the VM to the Mac."
        ),
        ConfigKeyInfo(
            path: "run.profile",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "open-network",
            hint: "use strict or open-network",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([["strict", "open-network", "direct", "full-access"]]),
            orderReason: "In each key it sets, a profile is at least as open as the last.",
            title: "Security profile",
            group: "Security",
            help: "Sets the security profile: strict, open-network or direct. Not full-access."
        ),
        ConfigKeyInfo(
            path: "run.restart",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: "after-restart",
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .chains([["never", "after-restart", "always"]]),
            orderReason: "The run comes back in fewer cases.",
            title: "Restart rule",
            group: "Virtual machine",
            help: "When a kept run comes back: after a restart, always or never."
        ),
        ConfigKeyInfo(
            path: "run.security",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.security.exclude",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "A listed file never enters the machine.",
            title: "Excluded files",
            group: "Security",
            help: "Lists file patterns Aviary keeps out of the VM."
        ),
        ConfigKeyInfo(path: "run.vm", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "run.vm.cpus",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "The run gets less of the computer.",
            title: "CPUs",
            group: "Virtual machine",
            help: "Sets how many CPUs the VM gets."
        ),
        ConfigKeyInfo(
            path: "run.vm.memory",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: "write a whole number and MB or GB, for example 16GB or 20 MB",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "The run gets less of the computer.",
            title: "Memory",
            group: "Virtual machine",
            help: "Sets how much memory the VM gets."
        ),
        ConfigKeyInfo(
            path: "run.vm.profile",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "standard",
            hint: "use a profile name from vm.profiles, such as small, standard or large",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "The sizes are names a person may define.",
            title: "Profile",
            group: "Virtual machine",
            help: "Picks the named VM size for the run."
        ),
        ConfigKeyInfo(path: "schema", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
    ]

    /// The keys of the BaseImage kind (config-baseimage-v1.schema.json).
    public static let baseImage: [ConfigKeyInfo] = [
        ConfigKeyInfo(path: "agents", keyClass: .image, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "env",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Image variables",
            group: "Image",
            help: "Not used in this version. Image variables are refused."
        ),
        ConfigKeyInfo(
            path: "files",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Image files",
            group: "Image",
            help: "Not used in this version. Image files are refused."
        ),
        ConfigKeyInfo(
            path: "from",
            keyClass: .image,
            levels: [],
            defaultValue: nil,
            hint: "write a base definition name such as ubuntu-24.04"
        ),
        ConfigKeyInfo(path: "kind", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "name",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: "use lowercase letters, digits, dots, hyphens and underscores"
        ),
        ConfigKeyInfo(path: "os", keyClass: .image, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "packages",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Packages",
            group: "Image",
            help: "Lists the system packages to install in the image."
        ),
        ConfigKeyInfo(
            path: "packages.apt",
            keyClass: .image,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "packages.brew",
            keyClass: .image,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "runtimes",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Runtimes",
            group: "Image",
            help: "Not used in this version. Runtimes are refused."
        ),
        ConfigKeyInfo(path: "schema", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "steps",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Build steps",
            group: "Image",
            help: "Lists commands the build runs in the image."
        ),
        ConfigKeyInfo(
            path: "tools",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Tools",
            group: "Image",
            help: "Not used in this version. Extra tools are refused."
        ),
        ConfigKeyInfo(
            path: "users",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only an empty list.",
            title: "Image users",
            group: "Image",
            help: "Not used in this version. Extra image users are refused."
        ),
    ]

    /// The keys of the Global kind (config-global-v1.schema.json).
    public static let global: [ConfigKeyInfo] = [
        ConfigKeyInfo(path: "access", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "access.answerTimeoutSeconds",
            keyClass: nil,
            levels: [.global],
            defaultValue: 120,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "An unanswered request ends as denied, sooner with less time.",
            title: "Access answer wait",
            group: "Access",
            help: "Sets the seconds to wait for an access answer. Applies after Aviary restarts."
        ),
        ConfigKeyInfo(
            path: "access.answers",
            keyClass: nil,
            levels: [.global],
            defaultValue: ["once", "session", "project"],
            hint: nil,
            policyClass: .policy,
            merge: .replace,
            applies: .both,
            part: .run,
            order: .fewer,
            orderReason: "An answer that is not listed is not offered and is refused.",
            title: "Access answers",
            group: "Access",
            help: "Lists the answers the access dialog offers. Deny is always offered."
        ),
        ConfigKeyInfo(
            path: "access.kinds",
            keyClass: nil,
            levels: [.global],
            defaultValue: ["host", "port", "folder", "root", "ssh", "path", "key"],
            hint: nil,
            policyClass: .policy,
            merge: .replace,
            applies: .both,
            part: .run,
            order: .fewer,
            orderReason: "A kind that is not listed is denied at once.",
            title: "Access request kinds",
            group: "Access",
            help: "Lists the kinds of access the agent may ask for. Other kinds are denied at once."
        ),
        ConfigKeyInfo(path: "advanced", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "advanced.keepVM",
            keyClass: nil,
            levels: [.global],
            defaultValue: false,
            hint: nil,
            policyClass: .preference,
            title: "Keep VM after run",
            group: "Advanced",
            help: "Keeps the VM after a run ends, so you can inspect it."
        ),
        ConfigKeyInfo(
            path: "advanced.logLevel",
            keyClass: nil,
            levels: [.global],
            defaultValue: "info",
            hint: nil,
            policyClass: .preference,
            title: "Log level",
            group: "Advanced",
            help: "Not used in this version. The log always has the same detail."
        ),
        ConfigKeyInfo(path: "agents", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "agents.*.enabled",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: .chains([[false, true]]),
            orderReason: "Off: the agent starts no run.",
            title: "Agent enabled",
            group: "Features",
            help: "Turns one agent on or off. A disabled agent cannot start a run."
        ),
        ConfigKeyInfo(path: "app", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "app.banner",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .preference,
            title: "Run banner",
            group: "App",
            help: "Shows a banner in the terminal while a run is active."
        ),
        ConfigKeyInfo(
            path: "app.launchAtLogin",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .preference,
            title: "Launch at login",
            group: "App",
            help: "Not used in this version. Use Open at login in the app's own Settings instead."
        ),
        ConfigKeyInfo(
            path: "app.menuBarIcon",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .preference,
            title: "Menu bar icon",
            group: "App",
            help: "Not used in this version. The app always shows its menu bar icon."
        ),
        ConfigKeyInfo(
            path: "app.terminalApp",
            keyClass: nil,
            levels: [.global],
            defaultValue: "terminal",
            hint: "use terminal or iterm2",
            policyClass: .preference,
            title: "Terminal app",
            group: "App",
            help: "Not used in this version. A run's shell opens in the Aviary app itself."
        ),
        ConfigKeyInfo(
            path: "app.unlockMinutes",
            keyClass: nil,
            levels: [.global],
            defaultValue: 5,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .lower,
            orderReason: "The password is asked for again sooner.",
            title: "Keep unlocked for",
            group: "App",
            help: "Sets the minutes that one password keeps Aviary's lock open. 0 asks each time."
        ),
        ConfigKeyInfo(path: "desktop", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "desktop.idleMinutes",
            keyClass: nil,
            levels: [.global],
            defaultValue: 30,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .agent,
            order: .lower,
            orderReason: "An idle Desktop run ends sooner.",
            title: "Desktop idle time",
            group: "Features",
            help: "Sets the idle minutes before a Desktop run stops. Applies after Aviary restarts."
        ),
        ConfigKeyInfo(path: "features", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "features.browser",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .agent,
            order: .chains([[false, true]]),
            orderReason: "Off refuses every call of the feature.",
            title: "Agent browser",
            group: "Features",
            help: "Lets runs use the agent browser. Off refuses every browser call."
        ),
        ConfigKeyInfo(
            path: "features.containers",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .chains([[false, true]]),
            orderReason: "Off refuses every call of the feature.",
            title: "Containers",
            group: "Features",
            help: "Lets runs show and control their containers. Off refuses every container call."
        ),
        ConfigKeyInfo(
            path: "features.contextFiles",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: .chains([[false, true]]),
            orderReason: "Off refuses every call of the feature.",
            title: "Context files",
            group: "Features",
            help: "Lets the person read a run's context files. Off refuses them."
        ),
        ConfigKeyInfo(
            path: "features.customImages",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .chains([[false, true]]),
            orderReason: "Off starts no image session.",
            title: "Custom images",
            group: "Features",
            help: "Lets the person make custom images. Off does not start an image session."
        ),
        ConfigKeyInfo(
            path: "features.desktopSSH",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .agent,
            order: .chains([[false, true]]),
            orderReason: "Off starts no Desktop run.",
            title: "Claude Desktop over SSH",
            group: "Features",
            help: "Lets Claude Desktop work in a VM over SSH. Off does not start the Desktop run."
        ),
        ConfigKeyInfo(
            path: "features.memory",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: .chains([[false, true]]),
            orderReason: "Off refuses every call of the feature.",
            title: "Memory",
            group: "Features",
            help: "Lets the person read and link the agent's memory. Off refuses every memory call."
        ),
        ConfigKeyInfo(path: "images", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "images.autoRebuild",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .preference,
            title: "Rebuild automatically",
            group: "Images",
            help: "Rebuilds an image in the background when its definition changes."
        ),
        ConfigKeyInfo(
            path: "images.concurrentBuilds",
            keyClass: nil,
            levels: [.global],
            defaultValue: 1,
            hint: nil,
            policyClass: .preference,
            title: "Parallel builds",
            group: "Images",
            help: "Sets how many images build at once. Only 1 works in this version."
        ),
        ConfigKeyInfo(
            path: "images.containerCacheLimitGiB",
            keyClass: nil,
            levels: [.global],
            defaultValue: 20,
            hint: nil,
            policyClass: .preference,
            title: "Container cache size",
            group: "Images",
            help: "Sets the container image cache limit in GiB. The oldest content goes first."
        ),
        ConfigKeyInfo(
            path: "images.keepVersions",
            keyClass: nil,
            levels: [.global],
            defaultValue: 2,
            hint: nil,
            policyClass: .preference,
            title: "Versions to keep",
            group: "Images",
            help: "Sets how many old versions of an image stay on disk. A lower value frees space."
        ),
        ConfigKeyInfo(
            path: "images.maxAgeDays",
            keyClass: nil,
            levels: [.global],
            defaultValue: 14,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .lower,
            orderReason: "An image is outdated sooner; images.autoRebuild then builds it again.",
            title: "Image age limit",
            group: "Images",
            help: "Sets the age in days at which Aviary rebuilds an image. Lower means fresher."
        ),
        ConfigKeyInfo(
            path: "images.sessionIdleMinutes",
            keyClass: nil,
            levels: [.global],
            defaultValue: 120,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .lower,
            orderReason: "An idle image session ends sooner.",
            title: "Image session idle time",
            group: "Images",
            help: "Sets the idle minutes of an image session. Applies after Aviary restarts."
        ),
        ConfigKeyInfo(
            path: "integrations",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "integrations.otlpEndpoint",
            keyClass: nil,
            levels: [.global],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It names one server; no server is stricter than another.",
            title: "Trace server",
            group: "Integrations",
            help: "The https address of the Odin server that gets the trace of runs."
        ),
        ConfigKeyInfo(
            path: "integrations.trace",
            keyClass: nil,
            levels: [.global],
            defaultValue: "off",
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .chains([["off", "facts", "content"]]),
            orderReason: "Less of a run leaves the Mac.",
            title: "Send the trace",
            group: "Integrations",
            help: "For new runs. Facts: no text of a run. Content: also short texts."
        ),
        ConfigKeyInfo(path: "kind", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(path: "log", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "log.heartbeatSeconds",
            keyClass: nil,
            levels: [.global],
            defaultValue: 60,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "Less time passes between two signed marks of the log.",
            title: "Log heartbeat",
            group: "Log",
            help: "Sets the seconds between signed log marks. Applies after Aviary restarts."
        ),
        ConfigKeyInfo(
            path: "log.sealPolicy",
            keyClass: nil,
            levels: [.global],
            defaultValue: "hybrid",
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([["hybrid", "pq"]]),
            orderReason: "hybrid needs two signatures on a seal, pq one of the two.",
            title: "Log seal policy",
            group: "Log",
            help: "Sets the signatures a log seal needs. Applies after Aviary restarts."
        ),
        ConfigKeyInfo(path: "mcp", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "mcp.servers",
            keyClass: nil,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "mcp.servers.*.hosts",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Each host becomes a rule of the run; see run.network.allow.",
            title: "MCP server hosts",
            group: "Integrations",
            help: "Lists the hosts one MCP server may reach."
        ),
        ConfigKeyInfo(
            path: "mcp.servers.*.way",
            keyClass: nil,
            levels: [],
            defaultValue: "off",
            hint: "use off, copy or connect",
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: .chains([["off", "copy"], ["off", "connect"]]),
            orderReason: "copy puts its secrets in the machine, connect opens a port of the Mac.",
            title: "MCP server way",
            group: "Integrations",
            help: "Sets how one MCP server is used: off, copied to the VM, or via the gateway."
        ),
        ConfigKeyInfo(path: "run", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(path: "run.agent", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "run.agent.args",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .replace,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Free text for the agent; what an argument opens only the agent knows.",
            title: "Agent arguments",
            group: "Agent",
            help: "Sets the command line arguments passed to the agent."
        ),
        ConfigKeyInfo(
            path: "run.agent.effort",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It changes the cost of a turn, not what the agent may do.",
            title: "Effort",
            group: "Agent",
            help: "Sets how much effort the agent puts into each answer."
        ),
        ConfigKeyInfo(
            path: "run.agent.fold",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: "use off, rules or model",
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It changes what the model reads, not what the agent may do.",
            title: "Fold turns",
            group: "Agent",
            help: "Replaces finished turns with a summary to keep the context small."
        ),
        ConfigKeyInfo(
            path: "run.agent.hookSet",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "The sets are names in the definition of the agent.",
            title: "Hook set",
            group: "Agent",
            help: "Picks the set of hooks Aviary adds to the agent, or none."
        ),
        ConfigKeyInfo(
            path: "run.agent.importSettings",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: false,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only false, so nothing tells two values apart.",
            title: "Import settings",
            group: "Agent",
            help: "Not used in this version. True is refused."
        ),
        ConfigKeyInfo(
            path: "run.agent.mcp",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.mcp.allow",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .both,
            part: .agent,
            order: .fewer,
            orderReason: "Only listed servers are loaded. No list at all loads every server.",
            title: "MCP servers",
            group: "Agent",
            help: "Lists the MCP servers of the project the agent may load."
        ),
        ConfigKeyInfo(
            path: "run.agent.model",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "The models are names; none is stricter.",
            title: "Model",
            group: "Agent",
            help: "Sets the model the agent uses."
        ),
        ConfigKeyInfo(
            path: "run.agent.modelGateway",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.modelGateway.address",
            keyClass: .run,
            levels: [.global, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "No address is stricter than another.",
            title: "Model gateway",
            group: "Agent",
            help: "Sends the agent's calls to this address and not to the provider."
        ),
        ConfigKeyInfo(
            path: "run.agent.modelGateway.ceiling",
            keyClass: .run,
            levels: [.global, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: .lower,
            orderReason: "The run may cost less. Without a value the gateway's own ceilings hold.",
            title: "Ceiling of a run",
            group: "Agent",
            help: "The most that one run may cost at the model gateway, in the gateway's unit."
        ),
        ConfigKeyInfo(
            path: "run.agent.signIn",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "The ways are names in the definition of the agent.",
            title: "Sign-in",
            group: "Agent",
            help: "Picks the way the agent signs in."
        ),
        ConfigKeyInfo(
            path: "run.agent.skipPermissions",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: .chains([[false, true]]),
            orderReason: "Off: the agent starts by asking before it acts.",
            title: "Permissions",
            group: "Agent",
            help: "Lets the agent act without asking for each permission. The VM still limits it."
        ),
        ConfigKeyInfo(
            path: "run.agent.subagents",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It adds files the agent reads, and no right.",
            title: "Subagents",
            group: "Agent",
            help: "Gives a Claude Code run Aviary's subagents and its work method."
        ),
        ConfigKeyInfo(
            path: "run.changes",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.apply",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "manual",
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only manual, so nothing tells two values apart.",
            title: "Apply changes",
            group: "Changes",
            help: "Sets how changes apply. Only manual works in this version; you apply them."
        ),
        ConfigKeyInfo(
            path: "run.changes.limits",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: [
                "maxBytes": "20 MB",
                "maxDeletionPercent": 20,
                "maxDeletions": 50,
                "maxFiles": 200,
            ],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.limits.maxBytes",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: "20 MB",
            hint: "write a whole number and MB or GB, for example 16GB or 20 MB",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Most bytes changed",
            group: "Changes",
            help: "Not used in this version. A limit is refused."
        ),
        ConfigKeyInfo(
            path: "run.changes.limits.maxDeletionPercent",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 20,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Most deletion share",
            group: "Changes",
            help: "Not used in this version. A limit is refused."
        ),
        ConfigKeyInfo(
            path: "run.changes.limits.maxDeletions",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 50,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Most deletions",
            group: "Changes",
            help: "Not used in this version. A limit is refused."
        ),
        ConfigKeyInfo(
            path: "run.changes.limits.maxFiles",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 200,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Most files changed",
            group: "Changes",
            help: "Not used in this version. A limit is refused."
        ),
        ConfigKeyInfo(
            path: "run.changes.openReviewWindow",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil,
            policyClass: .preference,
            title: "Open review window",
            group: "Changes",
            help: "Not used in this version. Open the review window yourself from the app."
        ),
        ConfigKeyInfo(
            path: "run.changes.protected",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "A listed file is changed only with an approval of its own.",
            title: "Protected files",
            group: "Changes",
            help: "Lists file patterns the agent may not change without your approval."
        ),
        ConfigKeyInfo(
            path: "run.changes.protectedDefaults",
            keyClass: .run,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([[true, false]]),
            orderReason: "On: the built-in list of protected files holds too.",
            title: "Built-in protected files",
            group: "Changes",
            help: "Protects files such as .git and shell profiles. Off drops the built-in list."
        ),
        ConfigKeyInfo(
            path: "run.changes.review",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: "run-end",
            hint: "use run-end",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only run-end, so nothing tells two values apart.",
            title: "Review changes",
            group: "Changes",
            help: "Sets when you review changes. Only run-end works in this version."
        ),
        ConfigKeyInfo(
            path: "run.context",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.context.sift",
            keyClass: .run,
            levels: [.global, .project, .run],
            defaultValue: "off",
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It shortens what the agent reads; the log keeps the whole.",
            title: "Output sifting",
            group: "Context",
            help: "Shortens long command output before the agent reads it."
        ),
        ConfigKeyInfo(
            path: "run.env",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Free text; two values of one variable cannot be compared.",
            title: "Environment variables",
            group: "Advanced",
            help: "Sets environment variables in the VM. A forced entry of a policy wins."
        ),
        ConfigKeyInfo(
            path: "run.filesystem",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.filesystem.direct",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.filesystem.direct.snapshot",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .chains([[true, false]]),
            orderReason: "On: there is a copy to go back to.",
            title: "Snapshot direct runs",
            group: "Folders",
            help: "Takes a snapshot before a run that works on the folder itself, so you can undo."
        ),
        ConfigKeyInfo(
            path: "run.filesystem.mode",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "isolated",
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([["isolated", "direct"]]),
            orderReason: "isolated works on a copy, direct on the folder itself.",
            title: "Folder access",
            group: "Folders",
            help: "Sets how the agent reaches the project folder: a copy, or the folder itself."
        ),
        ConfigKeyInfo(
            path: "run.filesystem.syncFromMac",
            keyClass: .run,
            levels: [.global, .project, .run],
            defaultValue: true,
            hint: nil,
            policyClass: .preference,
            title: "Sync from the Mac",
            group: "Folders",
            help: "Copies files changed on the Mac into the workspace of an isolated run."
        ),
        ConfigKeyInfo(
            path: "run.filesystem.vmLocal",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: [
                "node_modules",
                ".venv",
                "venv",
                "target",
                ".gradle",
                "DerivedData",
                "__pycache__",
                ".pytest_cache",
            ],
            hint: nil,
            policyClass: .preference,
            title: "VM-only paths",
            group: "Folders",
            help: "Lists paths that stay inside the VM and never sync back to the Mac."
        ),
        ConfigKeyInfo(
            path: "run.filesystem.volumes",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .mac,
            part: .run,
            order: .fewer,
            orderReason: "Each entry is one more folder of the Mac in the machine.",
            title: "Further folders",
            group: "Folders",
            help: "Lists more Mac folders that the VM may mount."
        ),
        ConfigKeyInfo(path: "run.guest", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "run.guest.user",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "agent",
            hint: "use agent, root or a user declared in image.users",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only agent, so nothing tells two values apart.",
            title: "Guest user",
            group: "Access",
            help: "Names the user the agent runs as in the VM. Only agent works in this version."
        ),
        ConfigKeyInfo(path: "run.image", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "run.image.version",
            keyClass: .run,
            levels: [.run],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Image",
            group: "Image",
            help: "Shows the image version the run booted."
        ),
        ConfigKeyInfo(
            path: "run.keepRunning",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: false,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .chains([[false, true]]),
            orderReason: "Off: a restart ends the run.",
            title: "Keep running",
            group: "Virtual machine",
            help: "Keeps a run up until you stop it, also across a restart of the Mac."
        ),
        ConfigKeyInfo(
            path: "run.maxMinutes",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "The run ends sooner. Without a value a session has no limit.",
            title: "Longest run",
            group: "Virtual machine",
            help: "Ends a run after this many minutes. Not set: 120 for a task, else no limit."
        ),
        ConfigKeyInfo(
            path: "run.maxModelCalls",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "The run ends sooner. Without a value a run has no limit.",
            title: "Most model calls",
            group: "Virtual machine",
            help: "Ends a run at more than this many calls to a model. Not set: no limit."
        ),
        ConfigKeyInfo(
            path: "run.network",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.allow",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "A rule opens a host in mode allowlist, but limits its host in mode open.",
            title: "Allowed hosts",
            group: "Network",
            help: "Lists the hosts the VM may reach in allow list mode."
        ),
        ConfigKeyInfo(
            path: "run.network.allowPrivate",
            keyClass: .run,
            levels: [.project],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .both,
            part: .run,
            order: .fewer,
            orderReason: "Private addresses are closed but for the listed ones.",
            title: "Private addresses",
            group: "Firewall",
            help: "Lists private network addresses the VM may reach. All others stay blocked."
        ),
        ConfigKeyInfo(
            path: "run.network.blockAddresses",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "A listed address is never reached.",
            title: "Blocked addresses",
            group: "Firewall",
            help: "Lists addresses and CIDR ranges the VM may never reach."
        ),
        ConfigKeyInfo(
            path: "run.network.blockCountries",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: ["KP"],
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "An address of a listed country is never reached.",
            title: "Blocked countries",
            group: "Firewall",
            help: "Lists countries by two-letter code. The VM may not reach hosts there."
        ),
        ConfigKeyInfo(
            path: "run.network.deny",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "A listed host is never reached, in every mode.",
            title: "Blocked domains",
            group: "Firewall",
            help: "Lists domains the VM may never reach, whatever else is allowed."
        ),
        ConfigKeyInfo(
            path: "run.network.disable",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It takes rules away; see run.network.allow.",
            title: "Disabled rules",
            group: "Network",
            help: "Switches off built-in allow rules by name. It never removes a rule of a policy."
        ),
        ConfigKeyInfo(
            path: "run.network.mode",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "open",
            hint: "deny-by-default is \"allowlist\"",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([["blocked", "allowlist", "open"], ["blocked", "agent-mcp"]]),
            orderReason: "Each reaches more than the last; only agent-mcp opens ports of the Mac.",
            title: "Mode",
            group: "Network",
            help: "Sets the network mode: an allow list, or open with a block list."
        ),
        ConfigKeyInfo(
            path: "run.network.quic",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: false,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only false, so nothing tells two values apart.",
            title: "Allow QUIC",
            group: "Network",
            help: "Not used in this version. QUIC stays off and true is refused."
        ),
        ConfigKeyInfo(
            path: "run.network.recordBodies",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "On keeps more proof, off less private text; each is strict for somebody.",
            title: "Record bodies",
            group: "Network",
            help: "Saves request and response bodies. Off keeps headers and the conversation."
        ),
        ConfigKeyInfo(
            path: "run.network.registry",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.registry.cooldownDays",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 7,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only 0, so nothing tells two values apart.",
            title: "Package cooldown",
            group: "Network",
            help: "Not used in this version. Only 0 is accepted."
        ),
        ConfigKeyInfo(
            path: "run.network.registry.installScripts",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: false,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only true, so nothing tells two values apart.",
            title: "Install scripts",
            group: "Network",
            help: "Not used in this version. Install scripts stay allowed; false is refused."
        ),
        ConfigKeyInfo(
            path: "run.network.tlsPassthrough",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .both,
            part: .run,
            order: .fewer,
            orderReason: "The traffic of a listed host is not read or checked.",
            title: "Bypass hosts",
            group: "Firewall",
            help: "Lists hosts whose encrypted traffic passes the proxy without inspection."
        ),
        ConfigKeyInfo(
            path: "run.ports",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .mac,
            part: .run,
            order: .fewer,
            orderReason: "Each entry opens one port of the machine to the Mac.",
            title: "Ports",
            group: "Ports",
            help: "Lists ports forwarded from the VM to the Mac."
        ),
        ConfigKeyInfo(
            path: "run.profile",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "open-network",
            hint: "use strict or open-network",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([["strict", "open-network", "direct", "full-access"]]),
            orderReason: "In each key it sets, a profile is at least as open as the last.",
            title: "Security profile",
            group: "Security",
            help: "Sets the security profile: strict, open-network or direct. Not full-access."
        ),
        ConfigKeyInfo(
            path: "run.restart",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: "after-restart",
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .chains([["never", "after-restart", "always"]]),
            orderReason: "The run comes back in fewer cases.",
            title: "Restart rule",
            group: "Virtual machine",
            help: "When a kept run comes back: after a restart, always or never."
        ),
        ConfigKeyInfo(
            path: "run.security",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.security.exclude",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "A listed file never enters the machine.",
            title: "Excluded files",
            group: "Security",
            help: "Lists file patterns Aviary keeps out of the VM."
        ),
        ConfigKeyInfo(path: "run.vm", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "run.vm.cpus",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "The run gets less of the computer.",
            title: "CPUs",
            group: "Virtual machine",
            help: "Sets how many CPUs the VM gets."
        ),
        ConfigKeyInfo(
            path: "run.vm.memory",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: "write a whole number and MB or GB, for example 16GB or 20 MB",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "The run gets less of the computer.",
            title: "Memory",
            group: "Virtual machine",
            help: "Sets how much memory the VM gets."
        ),
        ConfigKeyInfo(
            path: "run.vm.profile",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "standard",
            hint: "use a profile name from vm.profiles, such as small, standard or large",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "The sizes are names a person may define.",
            title: "Profile",
            group: "Virtual machine",
            help: "Picks the named VM size for the run."
        ),
        ConfigKeyInfo(path: "schema", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(path: "security", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "security.canaries",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only false, so nothing tells two values apart.",
            title: "Canary files",
            group: "Security",
            help: "Not used in this version. True is refused."
        ),
        ConfigKeyInfo(
            path: "security.pauseOnCanary",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only false, so nothing tells two values apart.",
            title: "Pause on canary",
            group: "Security",
            help: "Not used in this version. True is refused."
        ),
        ConfigKeyInfo(
            path: "security.terminalFilter",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([[true, false]]),
            orderReason: "On: control codes of the program do not reach the terminal.",
            title: "Terminal filter",
            group: "Security",
            help: "Removes control codes from agent output before it reaches your terminal."
        ),
        ConfigKeyInfo(path: "server", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "server.address",
            keyClass: nil,
            levels: [.global],
            defaultValue: nil,
            hint: "write the https address of a server of Aviary",
            policyClass: .preference,
            title: "Server address",
            group: "App",
            help: "The server you sign in to. An administrator may set it for this Mac."
        ),
        ConfigKeyInfo(
            path: "server.clientId",
            keyClass: nil,
            levels: [.global],
            defaultValue: nil,
            hint: "write the client id the server gave you: letters, digits, _ and -",
            policyClass: .preference,
            title: "Server client id",
            group: "App",
            help: "How this Mac names itself to the server you sign in to."
        ),
        ConfigKeyInfo(path: "storage", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "storage.bodyRetentionDays",
            keyClass: nil,
            levels: [.global],
            defaultValue: 30,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Keep bodies for",
            group: "Storage",
            help: "Not used in this version. Recorded bodies stay until you delete the run."
        ),
        ConfigKeyInfo(
            path: "storage.keepRunsDays",
            keyClass: nil,
            levels: [.global],
            defaultValue: 0,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Keep runs for",
            group: "Storage",
            help: "Not used in this version. Finished runs stay until you delete them."
        ),
        ConfigKeyInfo(
            path: "storage.root",
            keyClass: nil,
            levels: [.global],
            defaultValue: "~/Library/Application Support/Aviary",
            hint: "write an absolute path, or one that starts with ~/",
            policyClass: .preference,
            title: "Storage folder",
            group: "Storage",
            help: "Sets the folder where Aviary keeps runs, images and logs."
        ),
        ConfigKeyInfo(
            path: "storage.undoRetentionDays",
            keyClass: nil,
            levels: [.global],
            defaultValue: 30,
            hint: nil,
            policyClass: .preference,
            title: "Keep undo data",
            group: "Storage",
            help: "Not used in this version. No undo data is deleted because of its age."
        ),
        ConfigKeyInfo(
            path: "storage.workspaceRetentionDays",
            keyClass: nil,
            levels: [.global],
            defaultValue: 7,
            hint: nil,
            policyClass: .preference,
            title: "Keep workspaces for",
            group: "Storage",
            help: "Not used in this version. No workspace is deleted because of its age."
        ),
        ConfigKeyInfo(path: "vm", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "vm.freeSpacePauseGB",
            keyClass: nil,
            levels: [.global],
            defaultValue: 2,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .higher,
            orderReason: "Runs are paused while more space is free.",
            title: "Pause below free space",
            group: "Virtual machine",
            help: "Free GB to pause runs at; can only be raised. Applies after Aviary restarts."
        ),
        ConfigKeyInfo(
            path: "vm.freeSpaceStartGB",
            keyClass: nil,
            levels: [.global],
            defaultValue: 5,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .higher,
            orderReason: "A run needs more free space to start.",
            title: "Start needs free space",
            group: "Virtual machine",
            help: "Free GB to start a run; not below the pause mark. Applies after Aviary restarts."
        ),
        ConfigKeyInfo(
            path: "vm.memoryBudgetPercent",
            keyClass: nil,
            levels: [.global],
            defaultValue: 75,
            hint: "use a value from 25 to 90",
            policyClass: .preference,
            title: "Memory budget",
            group: "Virtual machine",
            help: "Sets the share of Mac memory all VMs may use. Runs wait when it is full."
        ),
        ConfigKeyInfo(
            path: "vm.profiles",
            keyClass: nil,
            levels: [.global],
            defaultValue: [
                "large": ["cpus": 8, "memory": "24GB"],
                "small": ["cpus": 2, "memory": "4GB"],
                "standard": ["cpus": 4, "memory": "12GB"],
            ],
            hint: nil,
            policyClass: .preference,
            title: "VM profiles",
            group: "Virtual machine",
            help: "Defines named VM sizes with their CPUs and memory. A run picks one by name."
        ),
        ConfigKeyInfo(
            path: "vm.profiles.*.cpus",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "vm.profiles.*.memory",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: "write a whole number and MB or GB, for example 16GB or 20 MB"
        ),
        ConfigKeyInfo(
            path: "vm.standbyIdleSeconds",
            keyClass: nil,
            levels: [.global],
            defaultValue: 60,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "A sleeping VM saves power; it changes nothing a run may do.",
            title: "Standby wait",
            group: "Virtual machine",
            help: "Sets the idle seconds before a run's VM sleeps. Applies after Aviary restarts."
        ),
        ConfigKeyInfo(path: "vm.warm", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "vm.warm.linux",
            keyClass: nil,
            levels: [.global],
            defaultValue: 1,
            hint: nil,
            policyClass: .preference,
            title: "Warm Linux VMs",
            group: "Virtual machine",
            help: "Not used in this version. Only 0 is accepted."
        ),
        ConfigKeyInfo(
            path: "vm.warm.macos",
            keyClass: nil,
            levels: [.global],
            defaultValue: 0,
            hint: nil,
            policyClass: .preference,
            title: "Warm macOS VMs",
            group: "Virtual machine",
            help: "Not used in this version. Only 0 is accepted."
        ),
    ]

    /// The keys of the Policy kind (config-policy-v1.schema.json).
    public static let policy: [ConfigKeyInfo] = [
        ConfigKeyInfo(path: "allow", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(path: "defaults", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "defaults.access",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.access.answerTimeoutSeconds",
            keyClass: nil,
            levels: [.global],
            defaultValue: 120,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "An unanswered request ends as denied, sooner with less time.",
            title: "Access answer wait",
            group: "Access",
            help: "Sets the seconds to wait for an access answer. Applies after Aviary restarts."
        ),
        ConfigKeyInfo(
            path: "defaults.access.answers",
            keyClass: nil,
            levels: [.global],
            defaultValue: ["once", "session", "project"],
            hint: nil,
            policyClass: .policy,
            merge: .replace,
            applies: .both,
            part: .run,
            order: .fewer,
            orderReason: "An answer that is not listed is not offered and is refused.",
            title: "Access answers",
            group: "Access",
            help: "Lists the answers the access dialog offers. Deny is always offered."
        ),
        ConfigKeyInfo(
            path: "defaults.access.kinds",
            keyClass: nil,
            levels: [.global],
            defaultValue: ["host", "port", "folder", "root", "ssh", "path", "key"],
            hint: nil,
            policyClass: .policy,
            merge: .replace,
            applies: .both,
            part: .run,
            order: .fewer,
            orderReason: "A kind that is not listed is denied at once.",
            title: "Access request kinds",
            group: "Access",
            help: "Lists the kinds of access the agent may ask for. Other kinds are denied at once."
        ),
        ConfigKeyInfo(
            path: "defaults.advanced",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.advanced.keepVM",
            keyClass: nil,
            levels: [.global],
            defaultValue: false,
            hint: nil,
            policyClass: .preference,
            title: "Keep VM after run",
            group: "Advanced",
            help: "Keeps the VM after a run ends, so you can inspect it."
        ),
        ConfigKeyInfo(
            path: "defaults.advanced.logLevel",
            keyClass: nil,
            levels: [.global],
            defaultValue: "info",
            hint: nil,
            policyClass: .preference,
            title: "Log level",
            group: "Advanced",
            help: "Not used in this version. The log always has the same detail."
        ),
        ConfigKeyInfo(
            path: "defaults.agents",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.agents.*.enabled",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: .chains([[false, true]]),
            orderReason: "Off: the agent starts no run.",
            title: "Agent enabled",
            group: "Features",
            help: "Turns one agent on or off. A disabled agent cannot start a run."
        ),
        ConfigKeyInfo(
            path: "defaults.app",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.app.banner",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .preference,
            title: "Run banner",
            group: "App",
            help: "Shows a banner in the terminal while a run is active."
        ),
        ConfigKeyInfo(
            path: "defaults.app.launchAtLogin",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .preference,
            title: "Launch at login",
            group: "App",
            help: "Not used in this version. Use Open at login in the app's own Settings instead."
        ),
        ConfigKeyInfo(
            path: "defaults.app.menuBarIcon",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .preference,
            title: "Menu bar icon",
            group: "App",
            help: "Not used in this version. The app always shows its menu bar icon."
        ),
        ConfigKeyInfo(
            path: "defaults.app.terminalApp",
            keyClass: nil,
            levels: [.global],
            defaultValue: "terminal",
            hint: "use terminal or iterm2",
            policyClass: .preference,
            title: "Terminal app",
            group: "App",
            help: "Not used in this version. A run's shell opens in the Aviary app itself."
        ),
        ConfigKeyInfo(
            path: "defaults.app.unlockMinutes",
            keyClass: nil,
            levels: [.global],
            defaultValue: 5,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .lower,
            orderReason: "The password is asked for again sooner.",
            title: "Keep unlocked for",
            group: "App",
            help: "Sets the minutes that one password keeps Aviary's lock open. 0 asks each time."
        ),
        ConfigKeyInfo(
            path: "defaults.desktop",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.desktop.idleMinutes",
            keyClass: nil,
            levels: [.global],
            defaultValue: 30,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .agent,
            order: .lower,
            orderReason: "An idle Desktop run ends sooner.",
            title: "Desktop idle time",
            group: "Features",
            help: "Sets the idle minutes before a Desktop run stops. Applies after Aviary restarts."
        ),
        ConfigKeyInfo(
            path: "defaults.failClosed",
            keyClass: nil,
            levels: [],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([[true, false]]),
            orderReason: "On: a run is paused until a person resumes it when its log fails.",
            title: "Fail closed",
            group: "Log",
            help: "Pauses a run when Aviary cannot write its log. Off lets the run go on."
        ),
        ConfigKeyInfo(
            path: "defaults.features",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.features.browser",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .agent,
            order: .chains([[false, true]]),
            orderReason: "Off refuses every call of the feature.",
            title: "Agent browser",
            group: "Features",
            help: "Lets runs use the agent browser. Off refuses every browser call."
        ),
        ConfigKeyInfo(
            path: "defaults.features.containers",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .chains([[false, true]]),
            orderReason: "Off refuses every call of the feature.",
            title: "Containers",
            group: "Features",
            help: "Lets runs show and control their containers. Off refuses every container call."
        ),
        ConfigKeyInfo(
            path: "defaults.features.contextFiles",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: .chains([[false, true]]),
            orderReason: "Off refuses every call of the feature.",
            title: "Context files",
            group: "Features",
            help: "Lets the person read a run's context files. Off refuses them."
        ),
        ConfigKeyInfo(
            path: "defaults.features.customImages",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .chains([[false, true]]),
            orderReason: "Off starts no image session.",
            title: "Custom images",
            group: "Features",
            help: "Lets the person make custom images. Off does not start an image session."
        ),
        ConfigKeyInfo(
            path: "defaults.features.desktopSSH",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .agent,
            order: .chains([[false, true]]),
            orderReason: "Off starts no Desktop run.",
            title: "Claude Desktop over SSH",
            group: "Features",
            help: "Lets Claude Desktop work in a VM over SSH. Off does not start the Desktop run."
        ),
        ConfigKeyInfo(
            path: "defaults.features.memory",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: .chains([[false, true]]),
            orderReason: "Off refuses every call of the feature.",
            title: "Memory",
            group: "Features",
            help: "Lets the person read and link the agent's memory. Off refuses every memory call."
        ),
        ConfigKeyInfo(
            path: "defaults.image",
            keyClass: .image,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.image.arch",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Architecture",
            group: "Image",
            help: "Sets the CPU architecture of the image."
        ),
        ConfigKeyInfo(
            path: "defaults.image.base",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only ubuntu-24.04.",
            title: "Base image",
            group: "Image",
            help: "Names the base image. Only ubuntu-24.04 works in this version."
        ),
        ConfigKeyInfo(
            path: "defaults.image.build",
            keyClass: .image,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.image.build.network",
            keyClass: .image,
            levels: [.project],
            defaultValue: ["mode": "allowlist"],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.image.build.network.allow",
            keyClass: .image,
            levels: [],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "A rule opens a host in mode allowlist, but limits its host in mode open.",
            title: "Build allowed hosts",
            group: "Image",
            help: "Lists the hosts the image build may reach."
        ),
        ConfigKeyInfo(
            path: "defaults.image.build.network.mode",
            keyClass: .image,
            levels: [],
            defaultValue: "allowlist",
            hint: "deny-by-default is \"allowlist\"",
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only allowlist for a build.",
            title: "Build network mode",
            group: "Image",
            help: "Sets the network mode of the image build."
        ),
        ConfigKeyInfo(
            path: "defaults.image.disk",
            keyClass: .image,
            levels: [.project],
            defaultValue: "100GB",
            hint: "write a whole number and MB or GB, for example 16GB or 20 MB",
            policyClass: .preference,
            title: "Disk size",
            group: "Image",
            help: "Sets the disk size of the image."
        ),
        ConfigKeyInfo(
            path: "defaults.image.distro",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Distribution",
            group: "Image",
            help: "Sets the Linux distribution of the image."
        ),
        ConfigKeyInfo(
            path: "defaults.image.env",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Image variables",
            group: "Image",
            help: "Not used in this version. Image variables are refused."
        ),
        ConfigKeyInfo(
            path: "defaults.image.files",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Image files",
            group: "Image",
            help: "Not used in this version. Image files are refused."
        ),
        ConfigKeyInfo(
            path: "defaults.image.os",
            keyClass: .image,
            levels: [.project],
            defaultValue: "linux",
            hint: nil,
            policyClass: .preference,
            title: "Guest system",
            group: "Image",
            help: "Sets the operating system of the image. macOS is not available in this version."
        ),
        ConfigKeyInfo(
            path: "defaults.image.packages",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Packages",
            group: "Image",
            help: "Lists the system packages to install in the image."
        ),
        ConfigKeyInfo(
            path: "defaults.image.packages.apt",
            keyClass: .image,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.image.packages.brew",
            keyClass: .image,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.image.rosetta",
            keyClass: .image,
            levels: [.project],
            defaultValue: false,
            hint: nil,
            policyClass: .preference,
            title: "Rosetta",
            group: "Image",
            help: "Lets runs start Intel programs and containers. Needs Rosetta."
        ),
        ConfigKeyInfo(
            path: "defaults.image.runtimes",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Runtimes",
            group: "Image",
            help: "Not used in this version. Runtimes are refused."
        ),
        ConfigKeyInfo(
            path: "defaults.image.steps",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Build steps",
            group: "Image",
            help: "Lists commands the build runs in the image."
        ),
        ConfigKeyInfo(
            path: "defaults.image.tools",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Tools",
            group: "Image",
            help: "Not used in this version. Extra tools are refused."
        ),
        ConfigKeyInfo(
            path: "defaults.image.users",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only an empty list.",
            title: "Image users",
            group: "Image",
            help: "Not used in this version. Extra image users are refused."
        ),
        ConfigKeyInfo(
            path: "defaults.image.verify",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Verify steps",
            group: "Image",
            help: "Lists commands that check the image after the build."
        ),
        ConfigKeyInfo(
            path: "defaults.images",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.images.autoRebuild",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .preference,
            title: "Rebuild automatically",
            group: "Images",
            help: "Rebuilds an image in the background when its definition changes."
        ),
        ConfigKeyInfo(
            path: "defaults.images.concurrentBuilds",
            keyClass: nil,
            levels: [.global],
            defaultValue: 1,
            hint: nil,
            policyClass: .preference,
            title: "Parallel builds",
            group: "Images",
            help: "Sets how many images build at once. Only 1 works in this version."
        ),
        ConfigKeyInfo(
            path: "defaults.images.containerCacheLimitGiB",
            keyClass: nil,
            levels: [.global],
            defaultValue: 20,
            hint: nil,
            policyClass: .preference,
            title: "Container cache size",
            group: "Images",
            help: "Sets the container image cache limit in GiB. The oldest content goes first."
        ),
        ConfigKeyInfo(
            path: "defaults.images.keepVersions",
            keyClass: nil,
            levels: [.global],
            defaultValue: 2,
            hint: nil,
            policyClass: .preference,
            title: "Versions to keep",
            group: "Images",
            help: "Sets how many old versions of an image stay on disk. A lower value frees space."
        ),
        ConfigKeyInfo(
            path: "defaults.images.maxAgeDays",
            keyClass: nil,
            levels: [.global],
            defaultValue: 14,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .lower,
            orderReason: "An image is outdated sooner; images.autoRebuild then builds it again.",
            title: "Image age limit",
            group: "Images",
            help: "Sets the age in days at which Aviary rebuilds an image. Lower means fresher."
        ),
        ConfigKeyInfo(
            path: "defaults.images.sessionIdleMinutes",
            keyClass: nil,
            levels: [.global],
            defaultValue: 120,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .lower,
            orderReason: "An idle image session ends sooner.",
            title: "Image session idle time",
            group: "Images",
            help: "Sets the idle minutes of an image session. Applies after Aviary restarts."
        ),
        ConfigKeyInfo(
            path: "defaults.integrations",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.integrations.otlpEndpoint",
            keyClass: nil,
            levels: [.global],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It names one server; no server is stricter than another.",
            title: "Trace server",
            group: "Integrations",
            help: "The https address of the Odin server that gets the trace of runs."
        ),
        ConfigKeyInfo(
            path: "defaults.integrations.trace",
            keyClass: nil,
            levels: [.global],
            defaultValue: "off",
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .chains([["off", "facts", "content"]]),
            orderReason: "Less of a run leaves the Mac.",
            title: "Send the trace",
            group: "Integrations",
            help: "For new runs. Facts: no text of a run. Content: also short texts."
        ),
        ConfigKeyInfo(
            path: "defaults.log",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.log.heartbeatSeconds",
            keyClass: nil,
            levels: [.global],
            defaultValue: 60,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "Less time passes between two signed marks of the log.",
            title: "Log heartbeat",
            group: "Log",
            help: "Sets the seconds between signed log marks. Applies after Aviary restarts."
        ),
        ConfigKeyInfo(
            path: "defaults.log.sealPolicy",
            keyClass: nil,
            levels: [.global],
            defaultValue: "hybrid",
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([["hybrid", "pq"]]),
            orderReason: "hybrid needs two signatures on a seal, pq one of the two.",
            title: "Log seal policy",
            group: "Log",
            help: "Sets the signatures a log seal needs. Applies after Aviary restarts."
        ),
        ConfigKeyInfo(
            path: "defaults.mcp",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.mcp.servers",
            keyClass: nil,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.mcp.servers.*.hosts",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Each host becomes a rule of the run; see run.network.allow.",
            title: "MCP server hosts",
            group: "Integrations",
            help: "Lists the hosts one MCP server may reach."
        ),
        ConfigKeyInfo(
            path: "defaults.mcp.servers.*.way",
            keyClass: nil,
            levels: [],
            defaultValue: "off",
            hint: "use off, copy or connect",
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: .chains([["off", "copy"], ["off", "connect"]]),
            orderReason: "copy puts its secrets in the machine, connect opens a port of the Mac.",
            title: "MCP server way",
            group: "Integrations",
            help: "Sets how one MCP server is used: off, copied to the VM, or via the gateway."
        ),
        ConfigKeyInfo(
            path: "defaults.run",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.run.agent",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.run.agent.args",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .replace,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Free text for the agent; what an argument opens only the agent knows.",
            title: "Agent arguments",
            group: "Agent",
            help: "Sets the command line arguments passed to the agent."
        ),
        ConfigKeyInfo(
            path: "defaults.run.agent.effort",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It changes the cost of a turn, not what the agent may do.",
            title: "Effort",
            group: "Agent",
            help: "Sets how much effort the agent puts into each answer."
        ),
        ConfigKeyInfo(
            path: "defaults.run.agent.fold",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: "use off, rules or model",
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It changes what the model reads, not what the agent may do.",
            title: "Fold turns",
            group: "Agent",
            help: "Replaces finished turns with a summary to keep the context small."
        ),
        ConfigKeyInfo(
            path: "defaults.run.agent.hookSet",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "The sets are names in the definition of the agent.",
            title: "Hook set",
            group: "Agent",
            help: "Picks the set of hooks Aviary adds to the agent, or none."
        ),
        ConfigKeyInfo(
            path: "defaults.run.agent.importSettings",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: false,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only false, so nothing tells two values apart.",
            title: "Import settings",
            group: "Agent",
            help: "Not used in this version. True is refused."
        ),
        ConfigKeyInfo(
            path: "defaults.run.agent.mcp",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.run.agent.mcp.allow",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .both,
            part: .agent,
            order: .fewer,
            orderReason: "Only listed servers are loaded. No list at all loads every server.",
            title: "MCP servers",
            group: "Agent",
            help: "Lists the MCP servers of the project the agent may load."
        ),
        ConfigKeyInfo(
            path: "defaults.run.agent.model",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "The models are names; none is stricter.",
            title: "Model",
            group: "Agent",
            help: "Sets the model the agent uses."
        ),
        ConfigKeyInfo(
            path: "defaults.run.agent.modelGateway",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.run.agent.modelGateway.address",
            keyClass: .run,
            levels: [.global, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "No address is stricter than another.",
            title: "Model gateway",
            group: "Agent",
            help: "Sends the agent's calls to this address and not to the provider."
        ),
        ConfigKeyInfo(
            path: "defaults.run.agent.modelGateway.ceiling",
            keyClass: .run,
            levels: [.global, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: .lower,
            orderReason: "The run may cost less. Without a value the gateway's own ceilings hold.",
            title: "Ceiling of a run",
            group: "Agent",
            help: "The most that one run may cost at the model gateway, in the gateway's unit."
        ),
        ConfigKeyInfo(
            path: "defaults.run.agent.signIn",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "The ways are names in the definition of the agent.",
            title: "Sign-in",
            group: "Agent",
            help: "Picks the way the agent signs in."
        ),
        ConfigKeyInfo(
            path: "defaults.run.agent.skipPermissions",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: .chains([[false, true]]),
            orderReason: "Off: the agent starts by asking before it acts.",
            title: "Permissions",
            group: "Agent",
            help: "Lets the agent act without asking for each permission. The VM still limits it."
        ),
        ConfigKeyInfo(
            path: "defaults.run.agent.subagents",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It adds files the agent reads, and no right.",
            title: "Subagents",
            group: "Agent",
            help: "Gives a Claude Code run Aviary's subagents and its work method."
        ),
        ConfigKeyInfo(
            path: "defaults.run.changes",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.run.changes.apply",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "manual",
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only manual, so nothing tells two values apart.",
            title: "Apply changes",
            group: "Changes",
            help: "Sets how changes apply. Only manual works in this version; you apply them."
        ),
        ConfigKeyInfo(
            path: "defaults.run.changes.limits",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: [
                "maxBytes": "20 MB",
                "maxDeletionPercent": 20,
                "maxDeletions": 50,
                "maxFiles": 200,
            ],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.run.changes.limits.maxBytes",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: "20 MB",
            hint: "write a whole number and MB or GB, for example 16GB or 20 MB",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Most bytes changed",
            group: "Changes",
            help: "Not used in this version. A limit is refused."
        ),
        ConfigKeyInfo(
            path: "defaults.run.changes.limits.maxDeletionPercent",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 20,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Most deletion share",
            group: "Changes",
            help: "Not used in this version. A limit is refused."
        ),
        ConfigKeyInfo(
            path: "defaults.run.changes.limits.maxDeletions",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 50,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Most deletions",
            group: "Changes",
            help: "Not used in this version. A limit is refused."
        ),
        ConfigKeyInfo(
            path: "defaults.run.changes.limits.maxFiles",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 200,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Most files changed",
            group: "Changes",
            help: "Not used in this version. A limit is refused."
        ),
        ConfigKeyInfo(
            path: "defaults.run.changes.openReviewWindow",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil,
            policyClass: .preference,
            title: "Open review window",
            group: "Changes",
            help: "Not used in this version. Open the review window yourself from the app."
        ),
        ConfigKeyInfo(
            path: "defaults.run.changes.protected",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "A listed file is changed only with an approval of its own.",
            title: "Protected files",
            group: "Changes",
            help: "Lists file patterns the agent may not change without your approval."
        ),
        ConfigKeyInfo(
            path: "defaults.run.changes.protectedDefaults",
            keyClass: .run,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([[true, false]]),
            orderReason: "On: the built-in list of protected files holds too.",
            title: "Built-in protected files",
            group: "Changes",
            help: "Protects files such as .git and shell profiles. Off drops the built-in list."
        ),
        ConfigKeyInfo(
            path: "defaults.run.changes.review",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: "run-end",
            hint: "use run-end",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only run-end, so nothing tells two values apart.",
            title: "Review changes",
            group: "Changes",
            help: "Sets when you review changes. Only run-end works in this version."
        ),
        ConfigKeyInfo(
            path: "defaults.run.context",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.run.context.sift",
            keyClass: .run,
            levels: [.global, .project, .run],
            defaultValue: "off",
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It shortens what the agent reads; the log keeps the whole.",
            title: "Output sifting",
            group: "Context",
            help: "Shortens long command output before the agent reads it."
        ),
        ConfigKeyInfo(
            path: "defaults.run.env",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Free text; two values of one variable cannot be compared.",
            title: "Environment variables",
            group: "Advanced",
            help: "Sets environment variables in the VM. A forced entry of a policy wins."
        ),
        ConfigKeyInfo(
            path: "defaults.run.filesystem",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.run.filesystem.direct",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.run.filesystem.direct.snapshot",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .chains([[true, false]]),
            orderReason: "On: there is a copy to go back to.",
            title: "Snapshot direct runs",
            group: "Folders",
            help: "Takes a snapshot before a run that works on the folder itself, so you can undo."
        ),
        ConfigKeyInfo(
            path: "defaults.run.filesystem.mode",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "isolated",
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([["isolated", "direct"]]),
            orderReason: "isolated works on a copy, direct on the folder itself.",
            title: "Folder access",
            group: "Folders",
            help: "Sets how the agent reaches the project folder: a copy, or the folder itself."
        ),
        ConfigKeyInfo(
            path: "defaults.run.filesystem.syncFromMac",
            keyClass: .run,
            levels: [.global, .project, .run],
            defaultValue: true,
            hint: nil,
            policyClass: .preference,
            title: "Sync from the Mac",
            group: "Folders",
            help: "Copies files changed on the Mac into the workspace of an isolated run."
        ),
        ConfigKeyInfo(
            path: "defaults.run.filesystem.vmLocal",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: [
                "node_modules",
                ".venv",
                "venv",
                "target",
                ".gradle",
                "DerivedData",
                "__pycache__",
                ".pytest_cache",
            ],
            hint: nil,
            policyClass: .preference,
            title: "VM-only paths",
            group: "Folders",
            help: "Lists paths that stay inside the VM and never sync back to the Mac."
        ),
        ConfigKeyInfo(
            path: "defaults.run.filesystem.volumes",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .mac,
            part: .run,
            order: .fewer,
            orderReason: "Each entry is one more folder of the Mac in the machine.",
            title: "Further folders",
            group: "Folders",
            help: "Lists more Mac folders that the VM may mount."
        ),
        ConfigKeyInfo(
            path: "defaults.run.guest",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.run.guest.user",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "agent",
            hint: "use agent, root or a user declared in image.users",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only agent, so nothing tells two values apart.",
            title: "Guest user",
            group: "Access",
            help: "Names the user the agent runs as in the VM. Only agent works in this version."
        ),
        ConfigKeyInfo(
            path: "defaults.run.image",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.run.image.version",
            keyClass: .run,
            levels: [.run],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Image",
            group: "Image",
            help: "Shows the image version the run booted."
        ),
        ConfigKeyInfo(
            path: "defaults.run.keepRunning",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: false,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .chains([[false, true]]),
            orderReason: "Off: a restart ends the run.",
            title: "Keep running",
            group: "Virtual machine",
            help: "Keeps a run up until you stop it, also across a restart of the Mac."
        ),
        ConfigKeyInfo(
            path: "defaults.run.maxMinutes",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "The run ends sooner. Without a value a session has no limit.",
            title: "Longest run",
            group: "Virtual machine",
            help: "Ends a run after this many minutes. Not set: 120 for a task, else no limit."
        ),
        ConfigKeyInfo(
            path: "defaults.run.maxModelCalls",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "The run ends sooner. Without a value a run has no limit.",
            title: "Most model calls",
            group: "Virtual machine",
            help: "Ends a run at more than this many calls to a model. Not set: no limit."
        ),
        ConfigKeyInfo(
            path: "defaults.run.network",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.run.network.allow",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "A rule opens a host in mode allowlist, but limits its host in mode open.",
            title: "Allowed hosts",
            group: "Network",
            help: "Lists the hosts the VM may reach in allow list mode."
        ),
        ConfigKeyInfo(
            path: "defaults.run.network.allowPrivate",
            keyClass: .run,
            levels: [.project],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .both,
            part: .run,
            order: .fewer,
            orderReason: "Private addresses are closed but for the listed ones.",
            title: "Private addresses",
            group: "Firewall",
            help: "Lists private network addresses the VM may reach. All others stay blocked."
        ),
        ConfigKeyInfo(
            path: "defaults.run.network.blockAddresses",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "A listed address is never reached.",
            title: "Blocked addresses",
            group: "Firewall",
            help: "Lists addresses and CIDR ranges the VM may never reach."
        ),
        ConfigKeyInfo(
            path: "defaults.run.network.blockCountries",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: ["KP"],
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "An address of a listed country is never reached.",
            title: "Blocked countries",
            group: "Firewall",
            help: "Lists countries by two-letter code. The VM may not reach hosts there."
        ),
        ConfigKeyInfo(
            path: "defaults.run.network.deny",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "A listed host is never reached, in every mode.",
            title: "Blocked domains",
            group: "Firewall",
            help: "Lists domains the VM may never reach, whatever else is allowed."
        ),
        ConfigKeyInfo(
            path: "defaults.run.network.disable",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It takes rules away; see run.network.allow.",
            title: "Disabled rules",
            group: "Network",
            help: "Switches off built-in allow rules by name. It never removes a rule of a policy."
        ),
        ConfigKeyInfo(
            path: "defaults.run.network.mode",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "open",
            hint: "deny-by-default is \"allowlist\"",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([["blocked", "allowlist", "open"], ["blocked", "agent-mcp"]]),
            orderReason: "Each reaches more than the last; only agent-mcp opens ports of the Mac.",
            title: "Mode",
            group: "Network",
            help: "Sets the network mode: an allow list, or open with a block list."
        ),
        ConfigKeyInfo(
            path: "defaults.run.network.quic",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: false,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only false, so nothing tells two values apart.",
            title: "Allow QUIC",
            group: "Network",
            help: "Not used in this version. QUIC stays off and true is refused."
        ),
        ConfigKeyInfo(
            path: "defaults.run.network.recordBodies",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "On keeps more proof, off less private text; each is strict for somebody.",
            title: "Record bodies",
            group: "Network",
            help: "Saves request and response bodies. Off keeps headers and the conversation."
        ),
        ConfigKeyInfo(
            path: "defaults.run.network.registry",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.run.network.registry.cooldownDays",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 7,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only 0, so nothing tells two values apart.",
            title: "Package cooldown",
            group: "Network",
            help: "Not used in this version. Only 0 is accepted."
        ),
        ConfigKeyInfo(
            path: "defaults.run.network.registry.installScripts",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: false,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only true, so nothing tells two values apart.",
            title: "Install scripts",
            group: "Network",
            help: "Not used in this version. Install scripts stay allowed; false is refused."
        ),
        ConfigKeyInfo(
            path: "defaults.run.network.tlsPassthrough",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .both,
            part: .run,
            order: .fewer,
            orderReason: "The traffic of a listed host is not read or checked.",
            title: "Bypass hosts",
            group: "Firewall",
            help: "Lists hosts whose encrypted traffic passes the proxy without inspection."
        ),
        ConfigKeyInfo(
            path: "defaults.run.ports",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .mac,
            part: .run,
            order: .fewer,
            orderReason: "Each entry opens one port of the machine to the Mac.",
            title: "Ports",
            group: "Ports",
            help: "Lists ports forwarded from the VM to the Mac."
        ),
        ConfigKeyInfo(
            path: "defaults.run.profile",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "open-network",
            hint: "use strict or open-network",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([["strict", "open-network", "direct", "full-access"]]),
            orderReason: "In each key it sets, a profile is at least as open as the last.",
            title: "Security profile",
            group: "Security",
            help: "Sets the security profile: strict, open-network or direct. Not full-access."
        ),
        ConfigKeyInfo(
            path: "defaults.run.restart",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: "after-restart",
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .chains([["never", "after-restart", "always"]]),
            orderReason: "The run comes back in fewer cases.",
            title: "Restart rule",
            group: "Virtual machine",
            help: "When a kept run comes back: after a restart, always or never."
        ),
        ConfigKeyInfo(
            path: "defaults.run.security",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.run.security.exclude",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "A listed file never enters the machine.",
            title: "Excluded files",
            group: "Security",
            help: "Lists file patterns Aviary keeps out of the VM."
        ),
        ConfigKeyInfo(
            path: "defaults.run.vm",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.run.vm.cpus",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "The run gets less of the computer.",
            title: "CPUs",
            group: "Virtual machine",
            help: "Sets how many CPUs the VM gets."
        ),
        ConfigKeyInfo(
            path: "defaults.run.vm.memory",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: "write a whole number and MB or GB, for example 16GB or 20 MB",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "The run gets less of the computer.",
            title: "Memory",
            group: "Virtual machine",
            help: "Sets how much memory the VM gets."
        ),
        ConfigKeyInfo(
            path: "defaults.run.vm.profile",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "standard",
            hint: "use a profile name from vm.profiles, such as small, standard or large",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "The sizes are names a person may define.",
            title: "Profile",
            group: "Virtual machine",
            help: "Picks the named VM size for the run."
        ),
        ConfigKeyInfo(
            path: "defaults.security",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.security.canaries",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only false, so nothing tells two values apart.",
            title: "Canary files",
            group: "Security",
            help: "Not used in this version. True is refused."
        ),
        ConfigKeyInfo(
            path: "defaults.security.pauseOnCanary",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only false, so nothing tells two values apart.",
            title: "Pause on canary",
            group: "Security",
            help: "Not used in this version. True is refused."
        ),
        ConfigKeyInfo(
            path: "defaults.security.terminalFilter",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([[true, false]]),
            orderReason: "On: control codes of the program do not reach the terminal.",
            title: "Terminal filter",
            group: "Security",
            help: "Removes control codes from agent output before it reaches your terminal."
        ),
        ConfigKeyInfo(
            path: "defaults.server",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.server.address",
            keyClass: nil,
            levels: [.global],
            defaultValue: nil,
            hint: "write the https address of a server of Aviary",
            policyClass: .preference,
            title: "Server address",
            group: "App",
            help: "The server you sign in to. An administrator may set it for this Mac."
        ),
        ConfigKeyInfo(
            path: "defaults.server.clientId",
            keyClass: nil,
            levels: [.global],
            defaultValue: nil,
            hint: "write the client id the server gave you: letters, digits, _ and -",
            policyClass: .preference,
            title: "Server client id",
            group: "App",
            help: "How this Mac names itself to the server you sign in to."
        ),
        ConfigKeyInfo(
            path: "defaults.storage",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.storage.bodyRetentionDays",
            keyClass: nil,
            levels: [.global],
            defaultValue: 30,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Keep bodies for",
            group: "Storage",
            help: "Not used in this version. Recorded bodies stay until you delete the run."
        ),
        ConfigKeyInfo(
            path: "defaults.storage.keepRunsDays",
            keyClass: nil,
            levels: [.global],
            defaultValue: 0,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Keep runs for",
            group: "Storage",
            help: "Not used in this version. Finished runs stay until you delete them."
        ),
        ConfigKeyInfo(
            path: "defaults.storage.root",
            keyClass: nil,
            levels: [.global],
            defaultValue: "~/Library/Application Support/Aviary",
            hint: "write an absolute path, or one that starts with ~/",
            policyClass: .preference,
            title: "Storage folder",
            group: "Storage",
            help: "Sets the folder where Aviary keeps runs, images and logs."
        ),
        ConfigKeyInfo(
            path: "defaults.storage.undoRetentionDays",
            keyClass: nil,
            levels: [.global],
            defaultValue: 30,
            hint: nil,
            policyClass: .preference,
            title: "Keep undo data",
            group: "Storage",
            help: "Not used in this version. No undo data is deleted because of its age."
        ),
        ConfigKeyInfo(
            path: "defaults.storage.workspaceRetentionDays",
            keyClass: nil,
            levels: [.global],
            defaultValue: 7,
            hint: nil,
            policyClass: .preference,
            title: "Keep workspaces for",
            group: "Storage",
            help: "Not used in this version. No workspace is deleted because of its age."
        ),
        ConfigKeyInfo(path: "defaults.vm", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "defaults.vm.freeSpacePauseGB",
            keyClass: nil,
            levels: [.global],
            defaultValue: 2,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .higher,
            orderReason: "Runs are paused while more space is free.",
            title: "Pause below free space",
            group: "Virtual machine",
            help: "Free GB to pause runs at; can only be raised. Applies after Aviary restarts."
        ),
        ConfigKeyInfo(
            path: "defaults.vm.freeSpaceStartGB",
            keyClass: nil,
            levels: [.global],
            defaultValue: 5,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .higher,
            orderReason: "A run needs more free space to start.",
            title: "Start needs free space",
            group: "Virtual machine",
            help: "Free GB to start a run; not below the pause mark. Applies after Aviary restarts."
        ),
        ConfigKeyInfo(
            path: "defaults.vm.memoryBudgetPercent",
            keyClass: nil,
            levels: [.global],
            defaultValue: 75,
            hint: "use a value from 25 to 90",
            policyClass: .preference,
            title: "Memory budget",
            group: "Virtual machine",
            help: "Sets the share of Mac memory all VMs may use. Runs wait when it is full."
        ),
        ConfigKeyInfo(
            path: "defaults.vm.profiles",
            keyClass: nil,
            levels: [.global],
            defaultValue: [
                "large": ["cpus": 8, "memory": "24GB"],
                "small": ["cpus": 2, "memory": "4GB"],
                "standard": ["cpus": 4, "memory": "12GB"],
            ],
            hint: nil,
            policyClass: .preference,
            title: "VM profiles",
            group: "Virtual machine",
            help: "Defines named VM sizes with their CPUs and memory. A run picks one by name."
        ),
        ConfigKeyInfo(
            path: "defaults.vm.profiles.*.cpus",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.vm.profiles.*.memory",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: "write a whole number and MB or GB, for example 16GB or 20 MB"
        ),
        ConfigKeyInfo(
            path: "defaults.vm.standbyIdleSeconds",
            keyClass: nil,
            levels: [.global],
            defaultValue: 60,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "A sleeping VM saves power; it changes nothing a run may do.",
            title: "Standby wait",
            group: "Virtual machine",
            help: "Sets the idle seconds before a run's VM sleeps. Applies after Aviary restarts."
        ),
        ConfigKeyInfo(
            path: "defaults.vm.warm",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "defaults.vm.warm.linux",
            keyClass: nil,
            levels: [.global],
            defaultValue: 1,
            hint: nil,
            policyClass: .preference,
            title: "Warm Linux VMs",
            group: "Virtual machine",
            help: "Not used in this version. Only 0 is accepted."
        ),
        ConfigKeyInfo(
            path: "defaults.vm.warm.macos",
            keyClass: nil,
            levels: [.global],
            defaultValue: 0,
            hint: nil,
            policyClass: .preference,
            title: "Warm macOS VMs",
            group: "Virtual machine",
            help: "Not used in this version. Only 0 is accepted."
        ),
        ConfigKeyInfo(path: "force", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "force.access",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.access.answerTimeoutSeconds",
            keyClass: nil,
            levels: [.global],
            defaultValue: 120,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "An unanswered request ends as denied, sooner with less time.",
            title: "Access answer wait",
            group: "Access",
            help: "Sets the seconds to wait for an access answer. Applies after Aviary restarts."
        ),
        ConfigKeyInfo(
            path: "force.access.answers",
            keyClass: nil,
            levels: [.global],
            defaultValue: ["once", "session", "project"],
            hint: nil,
            policyClass: .policy,
            merge: .replace,
            applies: .both,
            part: .run,
            order: .fewer,
            orderReason: "An answer that is not listed is not offered and is refused.",
            title: "Access answers",
            group: "Access",
            help: "Lists the answers the access dialog offers. Deny is always offered."
        ),
        ConfigKeyInfo(
            path: "force.access.kinds",
            keyClass: nil,
            levels: [.global],
            defaultValue: ["host", "port", "folder", "root", "ssh", "path", "key"],
            hint: nil,
            policyClass: .policy,
            merge: .replace,
            applies: .both,
            part: .run,
            order: .fewer,
            orderReason: "A kind that is not listed is denied at once.",
            title: "Access request kinds",
            group: "Access",
            help: "Lists the kinds of access the agent may ask for. Other kinds are denied at once."
        ),
        ConfigKeyInfo(
            path: "force.advanced",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.advanced.keepVM",
            keyClass: nil,
            levels: [.global],
            defaultValue: false,
            hint: nil,
            policyClass: .preference,
            title: "Keep VM after run",
            group: "Advanced",
            help: "Keeps the VM after a run ends, so you can inspect it."
        ),
        ConfigKeyInfo(
            path: "force.advanced.logLevel",
            keyClass: nil,
            levels: [.global],
            defaultValue: "info",
            hint: nil,
            policyClass: .preference,
            title: "Log level",
            group: "Advanced",
            help: "Not used in this version. The log always has the same detail."
        ),
        ConfigKeyInfo(
            path: "force.agents",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.agents.*.enabled",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: .chains([[false, true]]),
            orderReason: "Off: the agent starts no run.",
            title: "Agent enabled",
            group: "Features",
            help: "Turns one agent on or off. A disabled agent cannot start a run."
        ),
        ConfigKeyInfo(path: "force.app", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "force.app.banner",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .preference,
            title: "Run banner",
            group: "App",
            help: "Shows a banner in the terminal while a run is active."
        ),
        ConfigKeyInfo(
            path: "force.app.launchAtLogin",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .preference,
            title: "Launch at login",
            group: "App",
            help: "Not used in this version. Use Open at login in the app's own Settings instead."
        ),
        ConfigKeyInfo(
            path: "force.app.menuBarIcon",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .preference,
            title: "Menu bar icon",
            group: "App",
            help: "Not used in this version. The app always shows its menu bar icon."
        ),
        ConfigKeyInfo(
            path: "force.app.terminalApp",
            keyClass: nil,
            levels: [.global],
            defaultValue: "terminal",
            hint: "use terminal or iterm2",
            policyClass: .preference,
            title: "Terminal app",
            group: "App",
            help: "Not used in this version. A run's shell opens in the Aviary app itself."
        ),
        ConfigKeyInfo(
            path: "force.app.unlockMinutes",
            keyClass: nil,
            levels: [.global],
            defaultValue: 5,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .lower,
            orderReason: "The password is asked for again sooner.",
            title: "Keep unlocked for",
            group: "App",
            help: "Sets the minutes that one password keeps Aviary's lock open. 0 asks each time."
        ),
        ConfigKeyInfo(
            path: "force.desktop",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.desktop.idleMinutes",
            keyClass: nil,
            levels: [.global],
            defaultValue: 30,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .agent,
            order: .lower,
            orderReason: "An idle Desktop run ends sooner.",
            title: "Desktop idle time",
            group: "Features",
            help: "Sets the idle minutes before a Desktop run stops. Applies after Aviary restarts."
        ),
        ConfigKeyInfo(
            path: "force.failClosed",
            keyClass: nil,
            levels: [],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([[true, false]]),
            orderReason: "On: a run is paused until a person resumes it when its log fails.",
            title: "Fail closed",
            group: "Log",
            help: "Pauses a run when Aviary cannot write its log. Off lets the run go on."
        ),
        ConfigKeyInfo(
            path: "force.features",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.features.browser",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .agent,
            order: .chains([[false, true]]),
            orderReason: "Off refuses every call of the feature.",
            title: "Agent browser",
            group: "Features",
            help: "Lets runs use the agent browser. Off refuses every browser call."
        ),
        ConfigKeyInfo(
            path: "force.features.containers",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .chains([[false, true]]),
            orderReason: "Off refuses every call of the feature.",
            title: "Containers",
            group: "Features",
            help: "Lets runs show and control their containers. Off refuses every container call."
        ),
        ConfigKeyInfo(
            path: "force.features.contextFiles",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: .chains([[false, true]]),
            orderReason: "Off refuses every call of the feature.",
            title: "Context files",
            group: "Features",
            help: "Lets the person read a run's context files. Off refuses them."
        ),
        ConfigKeyInfo(
            path: "force.features.customImages",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .chains([[false, true]]),
            orderReason: "Off starts no image session.",
            title: "Custom images",
            group: "Features",
            help: "Lets the person make custom images. Off does not start an image session."
        ),
        ConfigKeyInfo(
            path: "force.features.desktopSSH",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .agent,
            order: .chains([[false, true]]),
            orderReason: "Off starts no Desktop run.",
            title: "Claude Desktop over SSH",
            group: "Features",
            help: "Lets Claude Desktop work in a VM over SSH. Off does not start the Desktop run."
        ),
        ConfigKeyInfo(
            path: "force.features.memory",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: .chains([[false, true]]),
            orderReason: "Off refuses every call of the feature.",
            title: "Memory",
            group: "Features",
            help: "Lets the person read and link the agent's memory. Off refuses every memory call."
        ),
        ConfigKeyInfo(
            path: "force.image",
            keyClass: .image,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.image.arch",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Architecture",
            group: "Image",
            help: "Sets the CPU architecture of the image."
        ),
        ConfigKeyInfo(
            path: "force.image.base",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only ubuntu-24.04.",
            title: "Base image",
            group: "Image",
            help: "Names the base image. Only ubuntu-24.04 works in this version."
        ),
        ConfigKeyInfo(
            path: "force.image.build",
            keyClass: .image,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.image.build.network",
            keyClass: .image,
            levels: [.project],
            defaultValue: ["mode": "allowlist"],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.image.build.network.allow",
            keyClass: .image,
            levels: [],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "A rule opens a host in mode allowlist, but limits its host in mode open.",
            title: "Build allowed hosts",
            group: "Image",
            help: "Lists the hosts the image build may reach."
        ),
        ConfigKeyInfo(
            path: "force.image.build.network.mode",
            keyClass: .image,
            levels: [],
            defaultValue: "allowlist",
            hint: "deny-by-default is \"allowlist\"",
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only allowlist for a build.",
            title: "Build network mode",
            group: "Image",
            help: "Sets the network mode of the image build."
        ),
        ConfigKeyInfo(
            path: "force.image.disk",
            keyClass: .image,
            levels: [.project],
            defaultValue: "100GB",
            hint: "write a whole number and MB or GB, for example 16GB or 20 MB",
            policyClass: .preference,
            title: "Disk size",
            group: "Image",
            help: "Sets the disk size of the image."
        ),
        ConfigKeyInfo(
            path: "force.image.distro",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Distribution",
            group: "Image",
            help: "Sets the Linux distribution of the image."
        ),
        ConfigKeyInfo(
            path: "force.image.env",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Image variables",
            group: "Image",
            help: "Not used in this version. Image variables are refused."
        ),
        ConfigKeyInfo(
            path: "force.image.files",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Image files",
            group: "Image",
            help: "Not used in this version. Image files are refused."
        ),
        ConfigKeyInfo(
            path: "force.image.os",
            keyClass: .image,
            levels: [.project],
            defaultValue: "linux",
            hint: nil,
            policyClass: .preference,
            title: "Guest system",
            group: "Image",
            help: "Sets the operating system of the image. macOS is not available in this version."
        ),
        ConfigKeyInfo(
            path: "force.image.packages",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Packages",
            group: "Image",
            help: "Lists the system packages to install in the image."
        ),
        ConfigKeyInfo(
            path: "force.image.packages.apt",
            keyClass: .image,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.image.packages.brew",
            keyClass: .image,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.image.rosetta",
            keyClass: .image,
            levels: [.project],
            defaultValue: false,
            hint: nil,
            policyClass: .preference,
            title: "Rosetta",
            group: "Image",
            help: "Lets runs start Intel programs and containers. Needs Rosetta."
        ),
        ConfigKeyInfo(
            path: "force.image.runtimes",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Runtimes",
            group: "Image",
            help: "Not used in this version. Runtimes are refused."
        ),
        ConfigKeyInfo(
            path: "force.image.steps",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Build steps",
            group: "Image",
            help: "Lists commands the build runs in the image."
        ),
        ConfigKeyInfo(
            path: "force.image.tools",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Tools",
            group: "Image",
            help: "Not used in this version. Extra tools are refused."
        ),
        ConfigKeyInfo(
            path: "force.image.users",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only an empty list.",
            title: "Image users",
            group: "Image",
            help: "Not used in this version. Extra image users are refused."
        ),
        ConfigKeyInfo(
            path: "force.image.verify",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Verify steps",
            group: "Image",
            help: "Lists commands that check the image after the build."
        ),
        ConfigKeyInfo(
            path: "force.images",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.images.autoRebuild",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .preference,
            title: "Rebuild automatically",
            group: "Images",
            help: "Rebuilds an image in the background when its definition changes."
        ),
        ConfigKeyInfo(
            path: "force.images.concurrentBuilds",
            keyClass: nil,
            levels: [.global],
            defaultValue: 1,
            hint: nil,
            policyClass: .preference,
            title: "Parallel builds",
            group: "Images",
            help: "Sets how many images build at once. Only 1 works in this version."
        ),
        ConfigKeyInfo(
            path: "force.images.containerCacheLimitGiB",
            keyClass: nil,
            levels: [.global],
            defaultValue: 20,
            hint: nil,
            policyClass: .preference,
            title: "Container cache size",
            group: "Images",
            help: "Sets the container image cache limit in GiB. The oldest content goes first."
        ),
        ConfigKeyInfo(
            path: "force.images.keepVersions",
            keyClass: nil,
            levels: [.global],
            defaultValue: 2,
            hint: nil,
            policyClass: .preference,
            title: "Versions to keep",
            group: "Images",
            help: "Sets how many old versions of an image stay on disk. A lower value frees space."
        ),
        ConfigKeyInfo(
            path: "force.images.maxAgeDays",
            keyClass: nil,
            levels: [.global],
            defaultValue: 14,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .lower,
            orderReason: "An image is outdated sooner; images.autoRebuild then builds it again.",
            title: "Image age limit",
            group: "Images",
            help: "Sets the age in days at which Aviary rebuilds an image. Lower means fresher."
        ),
        ConfigKeyInfo(
            path: "force.images.sessionIdleMinutes",
            keyClass: nil,
            levels: [.global],
            defaultValue: 120,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .lower,
            orderReason: "An idle image session ends sooner.",
            title: "Image session idle time",
            group: "Images",
            help: "Sets the idle minutes of an image session. Applies after Aviary restarts."
        ),
        ConfigKeyInfo(
            path: "force.integrations",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.integrations.otlpEndpoint",
            keyClass: nil,
            levels: [.global],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It names one server; no server is stricter than another.",
            title: "Trace server",
            group: "Integrations",
            help: "The https address of the Odin server that gets the trace of runs."
        ),
        ConfigKeyInfo(
            path: "force.integrations.trace",
            keyClass: nil,
            levels: [.global],
            defaultValue: "off",
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .chains([["off", "facts", "content"]]),
            orderReason: "Less of a run leaves the Mac.",
            title: "Send the trace",
            group: "Integrations",
            help: "For new runs. Facts: no text of a run. Content: also short texts."
        ),
        ConfigKeyInfo(path: "force.log", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "force.log.heartbeatSeconds",
            keyClass: nil,
            levels: [.global],
            defaultValue: 60,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "Less time passes between two signed marks of the log.",
            title: "Log heartbeat",
            group: "Log",
            help: "Sets the seconds between signed log marks. Applies after Aviary restarts."
        ),
        ConfigKeyInfo(
            path: "force.log.sealPolicy",
            keyClass: nil,
            levels: [.global],
            defaultValue: "hybrid",
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([["hybrid", "pq"]]),
            orderReason: "hybrid needs two signatures on a seal, pq one of the two.",
            title: "Log seal policy",
            group: "Log",
            help: "Sets the signatures a log seal needs. Applies after Aviary restarts."
        ),
        ConfigKeyInfo(path: "force.mcp", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "force.mcp.servers",
            keyClass: nil,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.mcp.servers.*.hosts",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Each host becomes a rule of the run; see run.network.allow.",
            title: "MCP server hosts",
            group: "Integrations",
            help: "Lists the hosts one MCP server may reach."
        ),
        ConfigKeyInfo(
            path: "force.mcp.servers.*.way",
            keyClass: nil,
            levels: [],
            defaultValue: "off",
            hint: "use off, copy or connect",
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: .chains([["off", "copy"], ["off", "connect"]]),
            orderReason: "copy puts its secrets in the machine, connect opens a port of the Mac.",
            title: "MCP server way",
            group: "Integrations",
            help: "Sets how one MCP server is used: off, copied to the VM, or via the gateway."
        ),
        ConfigKeyInfo(path: "force.run", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "force.run.agent",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.run.agent.args",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .replace,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Free text for the agent; what an argument opens only the agent knows.",
            title: "Agent arguments",
            group: "Agent",
            help: "Sets the command line arguments passed to the agent."
        ),
        ConfigKeyInfo(
            path: "force.run.agent.effort",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It changes the cost of a turn, not what the agent may do.",
            title: "Effort",
            group: "Agent",
            help: "Sets how much effort the agent puts into each answer."
        ),
        ConfigKeyInfo(
            path: "force.run.agent.fold",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: "use off, rules or model",
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It changes what the model reads, not what the agent may do.",
            title: "Fold turns",
            group: "Agent",
            help: "Replaces finished turns with a summary to keep the context small."
        ),
        ConfigKeyInfo(
            path: "force.run.agent.hookSet",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "The sets are names in the definition of the agent.",
            title: "Hook set",
            group: "Agent",
            help: "Picks the set of hooks Aviary adds to the agent, or none."
        ),
        ConfigKeyInfo(
            path: "force.run.agent.importSettings",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: false,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only false, so nothing tells two values apart.",
            title: "Import settings",
            group: "Agent",
            help: "Not used in this version. True is refused."
        ),
        ConfigKeyInfo(
            path: "force.run.agent.mcp",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.run.agent.mcp.allow",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .both,
            part: .agent,
            order: .fewer,
            orderReason: "Only listed servers are loaded. No list at all loads every server.",
            title: "MCP servers",
            group: "Agent",
            help: "Lists the MCP servers of the project the agent may load."
        ),
        ConfigKeyInfo(
            path: "force.run.agent.model",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "The models are names; none is stricter.",
            title: "Model",
            group: "Agent",
            help: "Sets the model the agent uses."
        ),
        ConfigKeyInfo(
            path: "force.run.agent.modelGateway",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.run.agent.modelGateway.address",
            keyClass: .run,
            levels: [.global, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "No address is stricter than another.",
            title: "Model gateway",
            group: "Agent",
            help: "Sends the agent's calls to this address and not to the provider."
        ),
        ConfigKeyInfo(
            path: "force.run.agent.modelGateway.ceiling",
            keyClass: .run,
            levels: [.global, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: .lower,
            orderReason: "The run may cost less. Without a value the gateway's own ceilings hold.",
            title: "Ceiling of a run",
            group: "Agent",
            help: "The most that one run may cost at the model gateway, in the gateway's unit."
        ),
        ConfigKeyInfo(
            path: "force.run.agent.signIn",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "The ways are names in the definition of the agent.",
            title: "Sign-in",
            group: "Agent",
            help: "Picks the way the agent signs in."
        ),
        ConfigKeyInfo(
            path: "force.run.agent.skipPermissions",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: .chains([[false, true]]),
            orderReason: "Off: the agent starts by asking before it acts.",
            title: "Permissions",
            group: "Agent",
            help: "Lets the agent act without asking for each permission. The VM still limits it."
        ),
        ConfigKeyInfo(
            path: "force.run.agent.subagents",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It adds files the agent reads, and no right.",
            title: "Subagents",
            group: "Agent",
            help: "Gives a Claude Code run Aviary's subagents and its work method."
        ),
        ConfigKeyInfo(
            path: "force.run.changes",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.run.changes.apply",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "manual",
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only manual, so nothing tells two values apart.",
            title: "Apply changes",
            group: "Changes",
            help: "Sets how changes apply. Only manual works in this version; you apply them."
        ),
        ConfigKeyInfo(
            path: "force.run.changes.limits",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: [
                "maxBytes": "20 MB",
                "maxDeletionPercent": 20,
                "maxDeletions": 50,
                "maxFiles": 200,
            ],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.run.changes.limits.maxBytes",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: "20 MB",
            hint: "write a whole number and MB or GB, for example 16GB or 20 MB",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Most bytes changed",
            group: "Changes",
            help: "Not used in this version. A limit is refused."
        ),
        ConfigKeyInfo(
            path: "force.run.changes.limits.maxDeletionPercent",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 20,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Most deletion share",
            group: "Changes",
            help: "Not used in this version. A limit is refused."
        ),
        ConfigKeyInfo(
            path: "force.run.changes.limits.maxDeletions",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 50,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Most deletions",
            group: "Changes",
            help: "Not used in this version. A limit is refused."
        ),
        ConfigKeyInfo(
            path: "force.run.changes.limits.maxFiles",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 200,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Most files changed",
            group: "Changes",
            help: "Not used in this version. A limit is refused."
        ),
        ConfigKeyInfo(
            path: "force.run.changes.openReviewWindow",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil,
            policyClass: .preference,
            title: "Open review window",
            group: "Changes",
            help: "Not used in this version. Open the review window yourself from the app."
        ),
        ConfigKeyInfo(
            path: "force.run.changes.protected",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "A listed file is changed only with an approval of its own.",
            title: "Protected files",
            group: "Changes",
            help: "Lists file patterns the agent may not change without your approval."
        ),
        ConfigKeyInfo(
            path: "force.run.changes.protectedDefaults",
            keyClass: .run,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([[true, false]]),
            orderReason: "On: the built-in list of protected files holds too.",
            title: "Built-in protected files",
            group: "Changes",
            help: "Protects files such as .git and shell profiles. Off drops the built-in list."
        ),
        ConfigKeyInfo(
            path: "force.run.changes.review",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: "run-end",
            hint: "use run-end",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only run-end, so nothing tells two values apart.",
            title: "Review changes",
            group: "Changes",
            help: "Sets when you review changes. Only run-end works in this version."
        ),
        ConfigKeyInfo(
            path: "force.run.context",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.run.context.sift",
            keyClass: .run,
            levels: [.global, .project, .run],
            defaultValue: "off",
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It shortens what the agent reads; the log keeps the whole.",
            title: "Output sifting",
            group: "Context",
            help: "Shortens long command output before the agent reads it."
        ),
        ConfigKeyInfo(
            path: "force.run.env",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Free text; two values of one variable cannot be compared.",
            title: "Environment variables",
            group: "Advanced",
            help: "Sets environment variables in the VM. A forced entry of a policy wins."
        ),
        ConfigKeyInfo(
            path: "force.run.filesystem",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.run.filesystem.direct",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.run.filesystem.direct.snapshot",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .chains([[true, false]]),
            orderReason: "On: there is a copy to go back to.",
            title: "Snapshot direct runs",
            group: "Folders",
            help: "Takes a snapshot before a run that works on the folder itself, so you can undo."
        ),
        ConfigKeyInfo(
            path: "force.run.filesystem.mode",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "isolated",
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([["isolated", "direct"]]),
            orderReason: "isolated works on a copy, direct on the folder itself.",
            title: "Folder access",
            group: "Folders",
            help: "Sets how the agent reaches the project folder: a copy, or the folder itself."
        ),
        ConfigKeyInfo(
            path: "force.run.filesystem.syncFromMac",
            keyClass: .run,
            levels: [.global, .project, .run],
            defaultValue: true,
            hint: nil,
            policyClass: .preference,
            title: "Sync from the Mac",
            group: "Folders",
            help: "Copies files changed on the Mac into the workspace of an isolated run."
        ),
        ConfigKeyInfo(
            path: "force.run.filesystem.vmLocal",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: [
                "node_modules",
                ".venv",
                "venv",
                "target",
                ".gradle",
                "DerivedData",
                "__pycache__",
                ".pytest_cache",
            ],
            hint: nil,
            policyClass: .preference,
            title: "VM-only paths",
            group: "Folders",
            help: "Lists paths that stay inside the VM and never sync back to the Mac."
        ),
        ConfigKeyInfo(
            path: "force.run.filesystem.volumes",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .mac,
            part: .run,
            order: .fewer,
            orderReason: "Each entry is one more folder of the Mac in the machine.",
            title: "Further folders",
            group: "Folders",
            help: "Lists more Mac folders that the VM may mount."
        ),
        ConfigKeyInfo(
            path: "force.run.guest",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.run.guest.user",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "agent",
            hint: "use agent, root or a user declared in image.users",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only agent, so nothing tells two values apart.",
            title: "Guest user",
            group: "Access",
            help: "Names the user the agent runs as in the VM. Only agent works in this version."
        ),
        ConfigKeyInfo(
            path: "force.run.image",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.run.image.version",
            keyClass: .run,
            levels: [.run],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Image",
            group: "Image",
            help: "Shows the image version the run booted."
        ),
        ConfigKeyInfo(
            path: "force.run.keepRunning",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: false,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .chains([[false, true]]),
            orderReason: "Off: a restart ends the run.",
            title: "Keep running",
            group: "Virtual machine",
            help: "Keeps a run up until you stop it, also across a restart of the Mac."
        ),
        ConfigKeyInfo(
            path: "force.run.maxMinutes",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "The run ends sooner. Without a value a session has no limit.",
            title: "Longest run",
            group: "Virtual machine",
            help: "Ends a run after this many minutes. Not set: 120 for a task, else no limit."
        ),
        ConfigKeyInfo(
            path: "force.run.maxModelCalls",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "The run ends sooner. Without a value a run has no limit.",
            title: "Most model calls",
            group: "Virtual machine",
            help: "Ends a run at more than this many calls to a model. Not set: no limit."
        ),
        ConfigKeyInfo(
            path: "force.run.network",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.run.network.allow",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "A rule opens a host in mode allowlist, but limits its host in mode open.",
            title: "Allowed hosts",
            group: "Network",
            help: "Lists the hosts the VM may reach in allow list mode."
        ),
        ConfigKeyInfo(
            path: "force.run.network.allowPrivate",
            keyClass: .run,
            levels: [.project],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .both,
            part: .run,
            order: .fewer,
            orderReason: "Private addresses are closed but for the listed ones.",
            title: "Private addresses",
            group: "Firewall",
            help: "Lists private network addresses the VM may reach. All others stay blocked."
        ),
        ConfigKeyInfo(
            path: "force.run.network.blockAddresses",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "A listed address is never reached.",
            title: "Blocked addresses",
            group: "Firewall",
            help: "Lists addresses and CIDR ranges the VM may never reach."
        ),
        ConfigKeyInfo(
            path: "force.run.network.blockCountries",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: ["KP"],
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "An address of a listed country is never reached.",
            title: "Blocked countries",
            group: "Firewall",
            help: "Lists countries by two-letter code. The VM may not reach hosts there."
        ),
        ConfigKeyInfo(
            path: "force.run.network.deny",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "A listed host is never reached, in every mode.",
            title: "Blocked domains",
            group: "Firewall",
            help: "Lists domains the VM may never reach, whatever else is allowed."
        ),
        ConfigKeyInfo(
            path: "force.run.network.disable",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It takes rules away; see run.network.allow.",
            title: "Disabled rules",
            group: "Network",
            help: "Switches off built-in allow rules by name. It never removes a rule of a policy."
        ),
        ConfigKeyInfo(
            path: "force.run.network.mode",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "open",
            hint: "deny-by-default is \"allowlist\"",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([["blocked", "allowlist", "open"], ["blocked", "agent-mcp"]]),
            orderReason: "Each reaches more than the last; only agent-mcp opens ports of the Mac.",
            title: "Mode",
            group: "Network",
            help: "Sets the network mode: an allow list, or open with a block list."
        ),
        ConfigKeyInfo(
            path: "force.run.network.quic",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: false,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only false, so nothing tells two values apart.",
            title: "Allow QUIC",
            group: "Network",
            help: "Not used in this version. QUIC stays off and true is refused."
        ),
        ConfigKeyInfo(
            path: "force.run.network.recordBodies",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "On keeps more proof, off less private text; each is strict for somebody.",
            title: "Record bodies",
            group: "Network",
            help: "Saves request and response bodies. Off keeps headers and the conversation."
        ),
        ConfigKeyInfo(
            path: "force.run.network.registry",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.run.network.registry.cooldownDays",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 7,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only 0, so nothing tells two values apart.",
            title: "Package cooldown",
            group: "Network",
            help: "Not used in this version. Only 0 is accepted."
        ),
        ConfigKeyInfo(
            path: "force.run.network.registry.installScripts",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: false,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only true, so nothing tells two values apart.",
            title: "Install scripts",
            group: "Network",
            help: "Not used in this version. Install scripts stay allowed; false is refused."
        ),
        ConfigKeyInfo(
            path: "force.run.network.tlsPassthrough",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .both,
            part: .run,
            order: .fewer,
            orderReason: "The traffic of a listed host is not read or checked.",
            title: "Bypass hosts",
            group: "Firewall",
            help: "Lists hosts whose encrypted traffic passes the proxy without inspection."
        ),
        ConfigKeyInfo(
            path: "force.run.ports",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .mac,
            part: .run,
            order: .fewer,
            orderReason: "Each entry opens one port of the machine to the Mac.",
            title: "Ports",
            group: "Ports",
            help: "Lists ports forwarded from the VM to the Mac."
        ),
        ConfigKeyInfo(
            path: "force.run.profile",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "open-network",
            hint: "use strict or open-network",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([["strict", "open-network", "direct", "full-access"]]),
            orderReason: "In each key it sets, a profile is at least as open as the last.",
            title: "Security profile",
            group: "Security",
            help: "Sets the security profile: strict, open-network or direct. Not full-access."
        ),
        ConfigKeyInfo(
            path: "force.run.restart",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: "after-restart",
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .chains([["never", "after-restart", "always"]]),
            orderReason: "The run comes back in fewer cases.",
            title: "Restart rule",
            group: "Virtual machine",
            help: "When a kept run comes back: after a restart, always or never."
        ),
        ConfigKeyInfo(
            path: "force.run.security",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.run.security.exclude",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "A listed file never enters the machine.",
            title: "Excluded files",
            group: "Security",
            help: "Lists file patterns Aviary keeps out of the VM."
        ),
        ConfigKeyInfo(
            path: "force.run.vm",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.run.vm.cpus",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "The run gets less of the computer.",
            title: "CPUs",
            group: "Virtual machine",
            help: "Sets how many CPUs the VM gets."
        ),
        ConfigKeyInfo(
            path: "force.run.vm.memory",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: "write a whole number and MB or GB, for example 16GB or 20 MB",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "The run gets less of the computer.",
            title: "Memory",
            group: "Virtual machine",
            help: "Sets how much memory the VM gets."
        ),
        ConfigKeyInfo(
            path: "force.run.vm.profile",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "standard",
            hint: "use a profile name from vm.profiles, such as small, standard or large",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "The sizes are names a person may define.",
            title: "Profile",
            group: "Virtual machine",
            help: "Picks the named VM size for the run."
        ),
        ConfigKeyInfo(
            path: "force.security",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.security.canaries",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only false, so nothing tells two values apart.",
            title: "Canary files",
            group: "Security",
            help: "Not used in this version. True is refused."
        ),
        ConfigKeyInfo(
            path: "force.security.pauseOnCanary",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only false, so nothing tells two values apart.",
            title: "Pause on canary",
            group: "Security",
            help: "Not used in this version. True is refused."
        ),
        ConfigKeyInfo(
            path: "force.security.terminalFilter",
            keyClass: nil,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([[true, false]]),
            orderReason: "On: control codes of the program do not reach the terminal.",
            title: "Terminal filter",
            group: "Security",
            help: "Removes control codes from agent output before it reaches your terminal."
        ),
        ConfigKeyInfo(
            path: "force.server",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.server.address",
            keyClass: nil,
            levels: [.global],
            defaultValue: nil,
            hint: "write the https address of a server of Aviary",
            policyClass: .preference,
            title: "Server address",
            group: "App",
            help: "The server you sign in to. An administrator may set it for this Mac."
        ),
        ConfigKeyInfo(
            path: "force.server.clientId",
            keyClass: nil,
            levels: [.global],
            defaultValue: nil,
            hint: "write the client id the server gave you: letters, digits, _ and -",
            policyClass: .preference,
            title: "Server client id",
            group: "App",
            help: "How this Mac names itself to the server you sign in to."
        ),
        ConfigKeyInfo(
            path: "force.storage",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.storage.bodyRetentionDays",
            keyClass: nil,
            levels: [.global],
            defaultValue: 30,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Keep bodies for",
            group: "Storage",
            help: "Not used in this version. Recorded bodies stay until you delete the run."
        ),
        ConfigKeyInfo(
            path: "force.storage.keepRunsDays",
            keyClass: nil,
            levels: [.global],
            defaultValue: 0,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Keep runs for",
            group: "Storage",
            help: "Not used in this version. Finished runs stay until you delete them."
        ),
        ConfigKeyInfo(
            path: "force.storage.root",
            keyClass: nil,
            levels: [.global],
            defaultValue: "~/Library/Application Support/Aviary",
            hint: "write an absolute path, or one that starts with ~/",
            policyClass: .preference,
            title: "Storage folder",
            group: "Storage",
            help: "Sets the folder where Aviary keeps runs, images and logs."
        ),
        ConfigKeyInfo(
            path: "force.storage.undoRetentionDays",
            keyClass: nil,
            levels: [.global],
            defaultValue: 30,
            hint: nil,
            policyClass: .preference,
            title: "Keep undo data",
            group: "Storage",
            help: "Not used in this version. No undo data is deleted because of its age."
        ),
        ConfigKeyInfo(
            path: "force.storage.workspaceRetentionDays",
            keyClass: nil,
            levels: [.global],
            defaultValue: 7,
            hint: nil,
            policyClass: .preference,
            title: "Keep workspaces for",
            group: "Storage",
            help: "Not used in this version. No workspace is deleted because of its age."
        ),
        ConfigKeyInfo(path: "force.vm", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "force.vm.freeSpacePauseGB",
            keyClass: nil,
            levels: [.global],
            defaultValue: 2,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .higher,
            orderReason: "Runs are paused while more space is free.",
            title: "Pause below free space",
            group: "Virtual machine",
            help: "Free GB to pause runs at; can only be raised. Applies after Aviary restarts."
        ),
        ConfigKeyInfo(
            path: "force.vm.freeSpaceStartGB",
            keyClass: nil,
            levels: [.global],
            defaultValue: 5,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .higher,
            orderReason: "A run needs more free space to start.",
            title: "Start needs free space",
            group: "Virtual machine",
            help: "Free GB to start a run; not below the pause mark. Applies after Aviary restarts."
        ),
        ConfigKeyInfo(
            path: "force.vm.memoryBudgetPercent",
            keyClass: nil,
            levels: [.global],
            defaultValue: 75,
            hint: "use a value from 25 to 90",
            policyClass: .preference,
            title: "Memory budget",
            group: "Virtual machine",
            help: "Sets the share of Mac memory all VMs may use. Runs wait when it is full."
        ),
        ConfigKeyInfo(
            path: "force.vm.profiles",
            keyClass: nil,
            levels: [.global],
            defaultValue: [
                "large": ["cpus": 8, "memory": "24GB"],
                "small": ["cpus": 2, "memory": "4GB"],
                "standard": ["cpus": 4, "memory": "12GB"],
            ],
            hint: nil,
            policyClass: .preference,
            title: "VM profiles",
            group: "Virtual machine",
            help: "Defines named VM sizes with their CPUs and memory. A run picks one by name."
        ),
        ConfigKeyInfo(
            path: "force.vm.profiles.*.cpus",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.vm.profiles.*.memory",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: "write a whole number and MB or GB, for example 16GB or 20 MB"
        ),
        ConfigKeyInfo(
            path: "force.vm.standbyIdleSeconds",
            keyClass: nil,
            levels: [.global],
            defaultValue: 60,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "A sleeping VM saves power; it changes nothing a run may do.",
            title: "Standby wait",
            group: "Virtual machine",
            help: "Sets the idle seconds before a run's VM sleeps. Applies after Aviary restarts."
        ),
        ConfigKeyInfo(
            path: "force.vm.warm",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "force.vm.warm.linux",
            keyClass: nil,
            levels: [.global],
            defaultValue: 1,
            hint: nil,
            policyClass: .preference,
            title: "Warm Linux VMs",
            group: "Virtual machine",
            help: "Not used in this version. Only 0 is accepted."
        ),
        ConfigKeyInfo(
            path: "force.vm.warm.macos",
            keyClass: nil,
            levels: [.global],
            defaultValue: 0,
            hint: nil,
            policyClass: .preference,
            title: "Warm macOS VMs",
            group: "Virtual machine",
            help: "Not used in this version. Only 0 is accepted."
        ),
        ConfigKeyInfo(
            path: "id",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: "use lower case letters, digits and -, 1 to 63 characters"
        ),
        ConfigKeyInfo(path: "kind", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(path: "schema", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "version",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: "use a whole number of 1 or more"
        ),
    ]

    /// The keys of the Project kind (config-project-v1.schema.json).
    public static let project: [ConfigKeyInfo] = [
        ConfigKeyInfo(path: "agents", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "agents.*.run",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.agent",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.agent.args",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .replace,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Free text for the agent; what an argument opens only the agent knows.",
            title: "Agent arguments",
            group: "Agent",
            help: "Sets the command line arguments passed to the agent."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.agent.effort",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It changes the cost of a turn, not what the agent may do.",
            title: "Effort",
            group: "Agent",
            help: "Sets how much effort the agent puts into each answer."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.agent.fold",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: "use off, rules or model",
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It changes what the model reads, not what the agent may do.",
            title: "Fold turns",
            group: "Agent",
            help: "Replaces finished turns with a summary to keep the context small."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.agent.hookSet",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "The sets are names in the definition of the agent.",
            title: "Hook set",
            group: "Agent",
            help: "Picks the set of hooks Aviary adds to the agent, or none."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.agent.importSettings",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: false,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only false, so nothing tells two values apart.",
            title: "Import settings",
            group: "Agent",
            help: "Not used in this version. True is refused."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.agent.mcp",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.agent.mcp.allow",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .both,
            part: .agent,
            order: .fewer,
            orderReason: "Only listed servers are loaded. No list at all loads every server.",
            title: "MCP servers",
            group: "Agent",
            help: "Lists the MCP servers of the project the agent may load."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.agent.model",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "The models are names; none is stricter.",
            title: "Model",
            group: "Agent",
            help: "Sets the model the agent uses."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.agent.modelGateway",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.agent.modelGateway.address",
            keyClass: .run,
            levels: [.global, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "No address is stricter than another.",
            title: "Model gateway",
            group: "Agent",
            help: "Sends the agent's calls to this address and not to the provider."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.agent.modelGateway.ceiling",
            keyClass: .run,
            levels: [.global, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: .lower,
            orderReason: "The run may cost less. Without a value the gateway's own ceilings hold.",
            title: "Ceiling of a run",
            group: "Agent",
            help: "The most that one run may cost at the model gateway, in the gateway's unit."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.agent.signIn",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "The ways are names in the definition of the agent.",
            title: "Sign-in",
            group: "Agent",
            help: "Picks the way the agent signs in."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.agent.skipPermissions",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: .chains([[false, true]]),
            orderReason: "Off: the agent starts by asking before it acts.",
            title: "Permissions",
            group: "Agent",
            help: "Lets the agent act without asking for each permission. The VM still limits it."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.agent.subagents",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It adds files the agent reads, and no right.",
            title: "Subagents",
            group: "Agent",
            help: "Gives a Claude Code run Aviary's subagents and its work method."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.changes",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.changes.apply",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "manual",
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only manual, so nothing tells two values apart.",
            title: "Apply changes",
            group: "Changes",
            help: "Sets how changes apply. Only manual works in this version; you apply them."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.changes.limits",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: [
                "maxBytes": "20 MB",
                "maxDeletionPercent": 20,
                "maxDeletions": 50,
                "maxFiles": 200,
            ],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.changes.limits.maxBytes",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: "20 MB",
            hint: "write a whole number and MB or GB, for example 16GB or 20 MB",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Most bytes changed",
            group: "Changes",
            help: "Not used in this version. A limit is refused."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.changes.limits.maxDeletionPercent",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 20,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Most deletion share",
            group: "Changes",
            help: "Not used in this version. A limit is refused."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.changes.limits.maxDeletions",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 50,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Most deletions",
            group: "Changes",
            help: "Not used in this version. A limit is refused."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.changes.limits.maxFiles",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 200,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Most files changed",
            group: "Changes",
            help: "Not used in this version. A limit is refused."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.changes.openReviewWindow",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil,
            policyClass: .preference,
            title: "Open review window",
            group: "Changes",
            help: "Not used in this version. Open the review window yourself from the app."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.changes.protected",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "A listed file is changed only with an approval of its own.",
            title: "Protected files",
            group: "Changes",
            help: "Lists file patterns the agent may not change without your approval."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.changes.protectedDefaults",
            keyClass: .run,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([[true, false]]),
            orderReason: "On: the built-in list of protected files holds too.",
            title: "Built-in protected files",
            group: "Changes",
            help: "Protects files such as .git and shell profiles. Off drops the built-in list."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.changes.review",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: "run-end",
            hint: "use run-end",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only run-end, so nothing tells two values apart.",
            title: "Review changes",
            group: "Changes",
            help: "Sets when you review changes. Only run-end works in this version."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.context",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.context.sift",
            keyClass: .run,
            levels: [.global, .project, .run],
            defaultValue: "off",
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It shortens what the agent reads; the log keeps the whole.",
            title: "Output sifting",
            group: "Context",
            help: "Shortens long command output before the agent reads it."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.env",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Free text; two values of one variable cannot be compared.",
            title: "Environment variables",
            group: "Advanced",
            help: "Sets environment variables in the VM. A forced entry of a policy wins."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.filesystem",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.filesystem.direct",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.filesystem.direct.snapshot",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .chains([[true, false]]),
            orderReason: "On: there is a copy to go back to.",
            title: "Snapshot direct runs",
            group: "Folders",
            help: "Takes a snapshot before a run that works on the folder itself, so you can undo."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.filesystem.mode",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "isolated",
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([["isolated", "direct"]]),
            orderReason: "isolated works on a copy, direct on the folder itself.",
            title: "Folder access",
            group: "Folders",
            help: "Sets how the agent reaches the project folder: a copy, or the folder itself."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.filesystem.syncFromMac",
            keyClass: .run,
            levels: [.global, .project, .run],
            defaultValue: true,
            hint: nil,
            policyClass: .preference,
            title: "Sync from the Mac",
            group: "Folders",
            help: "Copies files changed on the Mac into the workspace of an isolated run."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.filesystem.vmLocal",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: [
                "node_modules",
                ".venv",
                "venv",
                "target",
                ".gradle",
                "DerivedData",
                "__pycache__",
                ".pytest_cache",
            ],
            hint: nil,
            policyClass: .preference,
            title: "VM-only paths",
            group: "Folders",
            help: "Lists paths that stay inside the VM and never sync back to the Mac."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.filesystem.volumes",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .mac,
            part: .run,
            order: .fewer,
            orderReason: "Each entry is one more folder of the Mac in the machine.",
            title: "Further folders",
            group: "Folders",
            help: "Lists more Mac folders that the VM may mount."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.guest",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.guest.user",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "agent",
            hint: "use agent, root or a user declared in image.users",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only agent, so nothing tells two values apart.",
            title: "Guest user",
            group: "Access",
            help: "Names the user the agent runs as in the VM. Only agent works in this version."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.image",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.image.version",
            keyClass: .run,
            levels: [.run],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Image",
            group: "Image",
            help: "Shows the image version the run booted."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.keepRunning",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: false,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .chains([[false, true]]),
            orderReason: "Off: a restart ends the run.",
            title: "Keep running",
            group: "Virtual machine",
            help: "Keeps a run up until you stop it, also across a restart of the Mac."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.maxMinutes",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "The run ends sooner. Without a value a session has no limit.",
            title: "Longest run",
            group: "Virtual machine",
            help: "Ends a run after this many minutes. Not set: 120 for a task, else no limit."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.maxModelCalls",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "The run ends sooner. Without a value a run has no limit.",
            title: "Most model calls",
            group: "Virtual machine",
            help: "Ends a run at more than this many calls to a model. Not set: no limit."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.network",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.network.allow",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "A rule opens a host in mode allowlist, but limits its host in mode open.",
            title: "Allowed hosts",
            group: "Network",
            help: "Lists the hosts the VM may reach in allow list mode."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.network.allowPrivate",
            keyClass: .run,
            levels: [.project],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .both,
            part: .run,
            order: .fewer,
            orderReason: "Private addresses are closed but for the listed ones.",
            title: "Private addresses",
            group: "Firewall",
            help: "Lists private network addresses the VM may reach. All others stay blocked."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.network.blockAddresses",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "A listed address is never reached.",
            title: "Blocked addresses",
            group: "Firewall",
            help: "Lists addresses and CIDR ranges the VM may never reach."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.network.blockCountries",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: ["KP"],
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "An address of a listed country is never reached.",
            title: "Blocked countries",
            group: "Firewall",
            help: "Lists countries by two-letter code. The VM may not reach hosts there."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.network.deny",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "A listed host is never reached, in every mode.",
            title: "Blocked domains",
            group: "Firewall",
            help: "Lists domains the VM may never reach, whatever else is allowed."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.network.disable",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It takes rules away; see run.network.allow.",
            title: "Disabled rules",
            group: "Network",
            help: "Switches off built-in allow rules by name. It never removes a rule of a policy."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.network.mode",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "open",
            hint: "deny-by-default is \"allowlist\"",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([["blocked", "allowlist", "open"], ["blocked", "agent-mcp"]]),
            orderReason: "Each reaches more than the last; only agent-mcp opens ports of the Mac.",
            title: "Mode",
            group: "Network",
            help: "Sets the network mode: an allow list, or open with a block list."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.network.quic",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: false,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only false, so nothing tells two values apart.",
            title: "Allow QUIC",
            group: "Network",
            help: "Not used in this version. QUIC stays off and true is refused."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.network.recordBodies",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "On keeps more proof, off less private text; each is strict for somebody.",
            title: "Record bodies",
            group: "Network",
            help: "Saves request and response bodies. Off keeps headers and the conversation."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.network.registry",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.network.registry.cooldownDays",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 7,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only 0, so nothing tells two values apart.",
            title: "Package cooldown",
            group: "Network",
            help: "Not used in this version. Only 0 is accepted."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.network.registry.installScripts",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: false,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only true, so nothing tells two values apart.",
            title: "Install scripts",
            group: "Network",
            help: "Not used in this version. Install scripts stay allowed; false is refused."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.network.tlsPassthrough",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .both,
            part: .run,
            order: .fewer,
            orderReason: "The traffic of a listed host is not read or checked.",
            title: "Bypass hosts",
            group: "Firewall",
            help: "Lists hosts whose encrypted traffic passes the proxy without inspection."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.ports",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .mac,
            part: .run,
            order: .fewer,
            orderReason: "Each entry opens one port of the machine to the Mac.",
            title: "Ports",
            group: "Ports",
            help: "Lists ports forwarded from the VM to the Mac."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.profile",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "open-network",
            hint: "use strict or open-network",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([["strict", "open-network", "direct", "full-access"]]),
            orderReason: "In each key it sets, a profile is at least as open as the last.",
            title: "Security profile",
            group: "Security",
            help: "Sets the security profile: strict, open-network or direct. Not full-access."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.restart",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: "after-restart",
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .chains([["never", "after-restart", "always"]]),
            orderReason: "The run comes back in fewer cases.",
            title: "Restart rule",
            group: "Virtual machine",
            help: "When a kept run comes back: after a restart, always or never."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.security",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.security.exclude",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "A listed file never enters the machine.",
            title: "Excluded files",
            group: "Security",
            help: "Lists file patterns Aviary keeps out of the VM."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.vm",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "agents.*.run.vm.cpus",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "The run gets less of the computer.",
            title: "CPUs",
            group: "Virtual machine",
            help: "Sets how many CPUs the VM gets."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.vm.memory",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: "write a whole number and MB or GB, for example 16GB or 20 MB",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "The run gets less of the computer.",
            title: "Memory",
            group: "Virtual machine",
            help: "Sets how much memory the VM gets."
        ),
        ConfigKeyInfo(
            path: "agents.*.run.vm.profile",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "standard",
            hint: "use a profile name from vm.profiles, such as small, standard or large",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "The sizes are names a person may define.",
            title: "Profile",
            group: "Virtual machine",
            help: "Picks the named VM size for the run."
        ),
        ConfigKeyInfo(
            path: "failClosed",
            keyClass: nil,
            levels: [],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([[true, false]]),
            orderReason: "On: a run is paused until a person resumes it when its log fails.",
            title: "Fail closed",
            group: "Log",
            help: "Pauses a run when Aviary cannot write its log. Off lets the run go on."
        ),
        ConfigKeyInfo(path: "image", keyClass: .image, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "image.arch",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Architecture",
            group: "Image",
            help: "Sets the CPU architecture of the image."
        ),
        ConfigKeyInfo(
            path: "image.base",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only ubuntu-24.04.",
            title: "Base image",
            group: "Image",
            help: "Names the base image. Only ubuntu-24.04 works in this version."
        ),
        ConfigKeyInfo(
            path: "image.build",
            keyClass: .image,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "image.build.network",
            keyClass: .image,
            levels: [.project],
            defaultValue: ["mode": "allowlist"],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "image.build.network.allow",
            keyClass: .image,
            levels: [],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "A rule opens a host in mode allowlist, but limits its host in mode open.",
            title: "Build allowed hosts",
            group: "Image",
            help: "Lists the hosts the image build may reach."
        ),
        ConfigKeyInfo(
            path: "image.build.network.mode",
            keyClass: .image,
            levels: [],
            defaultValue: "allowlist",
            hint: "deny-by-default is \"allowlist\"",
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only allowlist for a build.",
            title: "Build network mode",
            group: "Image",
            help: "Sets the network mode of the image build."
        ),
        ConfigKeyInfo(
            path: "image.disk",
            keyClass: .image,
            levels: [.project],
            defaultValue: "100GB",
            hint: "write a whole number and MB or GB, for example 16GB or 20 MB",
            policyClass: .preference,
            title: "Disk size",
            group: "Image",
            help: "Sets the disk size of the image."
        ),
        ConfigKeyInfo(
            path: "image.distro",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Distribution",
            group: "Image",
            help: "Sets the Linux distribution of the image."
        ),
        ConfigKeyInfo(
            path: "image.env",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Image variables",
            group: "Image",
            help: "Not used in this version. Image variables are refused."
        ),
        ConfigKeyInfo(
            path: "image.files",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Image files",
            group: "Image",
            help: "Not used in this version. Image files are refused."
        ),
        ConfigKeyInfo(
            path: "image.os",
            keyClass: .image,
            levels: [.project],
            defaultValue: "linux",
            hint: nil,
            policyClass: .preference,
            title: "Guest system",
            group: "Image",
            help: "Sets the operating system of the image. macOS is not available in this version."
        ),
        ConfigKeyInfo(
            path: "image.packages",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Packages",
            group: "Image",
            help: "Lists the system packages to install in the image."
        ),
        ConfigKeyInfo(
            path: "image.packages.apt",
            keyClass: .image,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "image.packages.brew",
            keyClass: .image,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "image.rosetta",
            keyClass: .image,
            levels: [.project],
            defaultValue: false,
            hint: nil,
            policyClass: .preference,
            title: "Rosetta",
            group: "Image",
            help: "Lets runs start Intel programs and containers. Needs Rosetta."
        ),
        ConfigKeyInfo(
            path: "image.runtimes",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Runtimes",
            group: "Image",
            help: "Not used in this version. Runtimes are refused."
        ),
        ConfigKeyInfo(
            path: "image.steps",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Build steps",
            group: "Image",
            help: "Lists commands the build runs in the image."
        ),
        ConfigKeyInfo(
            path: "image.tools",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Tools",
            group: "Image",
            help: "Not used in this version. Extra tools are refused."
        ),
        ConfigKeyInfo(
            path: "image.users",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only an empty list.",
            title: "Image users",
            group: "Image",
            help: "Not used in this version. Extra image users are refused."
        ),
        ConfigKeyInfo(
            path: "image.verify",
            keyClass: .image,
            levels: [.project],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Verify steps",
            group: "Image",
            help: "Lists commands that check the image after the build."
        ),
        ConfigKeyInfo(path: "kind", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(path: "mcp", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "mcp.servers",
            keyClass: nil,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "mcp.servers.*.hosts",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Each host becomes a rule of the run; see run.network.allow.",
            title: "MCP server hosts",
            group: "Integrations",
            help: "Lists the hosts one MCP server may reach."
        ),
        ConfigKeyInfo(
            path: "mcp.servers.*.way",
            keyClass: nil,
            levels: [],
            defaultValue: "off",
            hint: "use off, copy or connect",
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: .chains([["off", "copy"], ["off", "connect"]]),
            orderReason: "copy puts its secrets in the machine, connect opens a port of the Mac.",
            title: "MCP server way",
            group: "Integrations",
            help: "Sets how one MCP server is used: off, copied to the VM, or via the gateway."
        ),
        ConfigKeyInfo(path: "project", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "project.id",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: "write the project id, such as payments-api-3f9a2c"
        ),
        ConfigKeyInfo(
            path: "project.name",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "project.path",
            keyClass: nil,
            levels: [],
            defaultValue: nil,
            hint: "write the project folder's absolute path"
        ),
        ConfigKeyInfo(path: "run", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(path: "run.agent", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "run.agent.args",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .replace,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Free text for the agent; what an argument opens only the agent knows.",
            title: "Agent arguments",
            group: "Agent",
            help: "Sets the command line arguments passed to the agent."
        ),
        ConfigKeyInfo(
            path: "run.agent.effort",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It changes the cost of a turn, not what the agent may do.",
            title: "Effort",
            group: "Agent",
            help: "Sets how much effort the agent puts into each answer."
        ),
        ConfigKeyInfo(
            path: "run.agent.fold",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: "use off, rules or model",
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It changes what the model reads, not what the agent may do.",
            title: "Fold turns",
            group: "Agent",
            help: "Replaces finished turns with a summary to keep the context small."
        ),
        ConfigKeyInfo(
            path: "run.agent.hookSet",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "The sets are names in the definition of the agent.",
            title: "Hook set",
            group: "Agent",
            help: "Picks the set of hooks Aviary adds to the agent, or none."
        ),
        ConfigKeyInfo(
            path: "run.agent.importSettings",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: false,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only false, so nothing tells two values apart.",
            title: "Import settings",
            group: "Agent",
            help: "Not used in this version. True is refused."
        ),
        ConfigKeyInfo(
            path: "run.agent.mcp",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.mcp.allow",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .both,
            part: .agent,
            order: .fewer,
            orderReason: "Only listed servers are loaded. No list at all loads every server.",
            title: "MCP servers",
            group: "Agent",
            help: "Lists the MCP servers of the project the agent may load."
        ),
        ConfigKeyInfo(
            path: "run.agent.model",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "The models are names; none is stricter.",
            title: "Model",
            group: "Agent",
            help: "Sets the model the agent uses."
        ),
        ConfigKeyInfo(
            path: "run.agent.modelGateway",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.agent.modelGateway.address",
            keyClass: .run,
            levels: [.global, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "No address is stricter than another.",
            title: "Model gateway",
            group: "Agent",
            help: "Sends the agent's calls to this address and not to the provider."
        ),
        ConfigKeyInfo(
            path: "run.agent.modelGateway.ceiling",
            keyClass: .run,
            levels: [.global, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: .lower,
            orderReason: "The run may cost less. Without a value the gateway's own ceilings hold.",
            title: "Ceiling of a run",
            group: "Agent",
            help: "The most that one run may cost at the model gateway, in the gateway's unit."
        ),
        ConfigKeyInfo(
            path: "run.agent.signIn",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "The ways are names in the definition of the agent.",
            title: "Sign-in",
            group: "Agent",
            help: "Picks the way the agent signs in."
        ),
        ConfigKeyInfo(
            path: "run.agent.skipPermissions",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: .chains([[false, true]]),
            orderReason: "Off: the agent starts by asking before it acts.",
            title: "Permissions",
            group: "Agent",
            help: "Lets the agent act without asking for each permission. The VM still limits it."
        ),
        ConfigKeyInfo(
            path: "run.agent.subagents",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It adds files the agent reads, and no right.",
            title: "Subagents",
            group: "Agent",
            help: "Gives a Claude Code run Aviary's subagents and its work method."
        ),
        ConfigKeyInfo(
            path: "run.changes",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.apply",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "manual",
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only manual, so nothing tells two values apart.",
            title: "Apply changes",
            group: "Changes",
            help: "Sets how changes apply. Only manual works in this version; you apply them."
        ),
        ConfigKeyInfo(
            path: "run.changes.limits",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: [
                "maxBytes": "20 MB",
                "maxDeletionPercent": 20,
                "maxDeletions": 50,
                "maxFiles": 200,
            ],
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.changes.limits.maxBytes",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: "20 MB",
            hint: "write a whole number and MB or GB, for example 16GB or 20 MB",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Most bytes changed",
            group: "Changes",
            help: "Not used in this version. A limit is refused."
        ),
        ConfigKeyInfo(
            path: "run.changes.limits.maxDeletionPercent",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 20,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Most deletion share",
            group: "Changes",
            help: "Not used in this version. A limit is refused."
        ),
        ConfigKeyInfo(
            path: "run.changes.limits.maxDeletions",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 50,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Most deletions",
            group: "Changes",
            help: "Not used in this version. A limit is refused."
        ),
        ConfigKeyInfo(
            path: "run.changes.limits.maxFiles",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 200,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Nothing in this version reads it.",
            title: "Most files changed",
            group: "Changes",
            help: "Not used in this version. A limit is refused."
        ),
        ConfigKeyInfo(
            path: "run.changes.openReviewWindow",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil,
            policyClass: .preference,
            title: "Open review window",
            group: "Changes",
            help: "Not used in this version. Open the review window yourself from the app."
        ),
        ConfigKeyInfo(
            path: "run.changes.protected",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "A listed file is changed only with an approval of its own.",
            title: "Protected files",
            group: "Changes",
            help: "Lists file patterns the agent may not change without your approval."
        ),
        ConfigKeyInfo(
            path: "run.changes.protectedDefaults",
            keyClass: .run,
            levels: [.global],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([[true, false]]),
            orderReason: "On: the built-in list of protected files holds too.",
            title: "Built-in protected files",
            group: "Changes",
            help: "Protects files such as .git and shell profiles. Off drops the built-in list."
        ),
        ConfigKeyInfo(
            path: "run.changes.review",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: "run-end",
            hint: "use run-end",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only run-end, so nothing tells two values apart.",
            title: "Review changes",
            group: "Changes",
            help: "Sets when you review changes. Only run-end works in this version."
        ),
        ConfigKeyInfo(
            path: "run.context",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.context.sift",
            keyClass: .run,
            levels: [.global, .project, .run],
            defaultValue: "off",
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .agent,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It shortens what the agent reads; the log keeps the whole.",
            title: "Output sifting",
            group: "Context",
            help: "Shortens long command output before the agent reads it."
        ),
        ConfigKeyInfo(
            path: "run.env",
            keyClass: .run,
            levels: [.agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "Free text; two values of one variable cannot be compared.",
            title: "Environment variables",
            group: "Advanced",
            help: "Sets environment variables in the VM. A forced entry of a policy wins."
        ),
        ConfigKeyInfo(
            path: "run.filesystem",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.filesystem.direct",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.filesystem.direct.snapshot",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .chains([[true, false]]),
            orderReason: "On: there is a copy to go back to.",
            title: "Snapshot direct runs",
            group: "Folders",
            help: "Takes a snapshot before a run that works on the folder itself, so you can undo."
        ),
        ConfigKeyInfo(
            path: "run.filesystem.mode",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "isolated",
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([["isolated", "direct"]]),
            orderReason: "isolated works on a copy, direct on the folder itself.",
            title: "Folder access",
            group: "Folders",
            help: "Sets how the agent reaches the project folder: a copy, or the folder itself."
        ),
        ConfigKeyInfo(
            path: "run.filesystem.syncFromMac",
            keyClass: .run,
            levels: [.global, .project, .run],
            defaultValue: true,
            hint: nil,
            policyClass: .preference,
            title: "Sync from the Mac",
            group: "Folders",
            help: "Copies files changed on the Mac into the workspace of an isolated run."
        ),
        ConfigKeyInfo(
            path: "run.filesystem.vmLocal",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: [
                "node_modules",
                ".venv",
                "venv",
                "target",
                ".gradle",
                "DerivedData",
                "__pycache__",
                ".pytest_cache",
            ],
            hint: nil,
            policyClass: .preference,
            title: "VM-only paths",
            group: "Folders",
            help: "Lists paths that stay inside the VM and never sync back to the Mac."
        ),
        ConfigKeyInfo(
            path: "run.filesystem.volumes",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .mac,
            part: .run,
            order: .fewer,
            orderReason: "Each entry is one more folder of the Mac in the machine.",
            title: "Further folders",
            group: "Folders",
            help: "Lists more Mac folders that the VM may mount."
        ),
        ConfigKeyInfo(path: "run.guest", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "run.guest.user",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "agent",
            hint: "use agent, root or a user declared in image.users",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only agent, so nothing tells two values apart.",
            title: "Guest user",
            group: "Access",
            help: "Names the user the agent runs as in the VM. Only agent works in this version."
        ),
        ConfigKeyInfo(path: "run.image", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "run.image.version",
            keyClass: .run,
            levels: [.run],
            defaultValue: nil,
            hint: nil,
            policyClass: .preference,
            title: "Image",
            group: "Image",
            help: "Shows the image version the run booted."
        ),
        ConfigKeyInfo(
            path: "run.keepRunning",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: false,
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .chains([[false, true]]),
            orderReason: "Off: a restart ends the run.",
            title: "Keep running",
            group: "Virtual machine",
            help: "Keeps a run up until you stop it, also across a restart of the Mac."
        ),
        ConfigKeyInfo(
            path: "run.maxMinutes",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "The run ends sooner. Without a value a session has no limit.",
            title: "Longest run",
            group: "Virtual machine",
            help: "Ends a run after this many minutes. Not set: 120 for a task, else no limit."
        ),
        ConfigKeyInfo(
            path: "run.maxModelCalls",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "The run ends sooner. Without a value a run has no limit.",
            title: "Most model calls",
            group: "Virtual machine",
            help: "Ends a run at more than this many calls to a model. Not set: no limit."
        ),
        ConfigKeyInfo(
            path: "run.network",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.allow",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "A rule opens a host in mode allowlist, but limits its host in mode open.",
            title: "Allowed hosts",
            group: "Network",
            help: "Lists the hosts the VM may reach in allow list mode."
        ),
        ConfigKeyInfo(
            path: "run.network.allowPrivate",
            keyClass: .run,
            levels: [.project],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .both,
            part: .run,
            order: .fewer,
            orderReason: "Private addresses are closed but for the listed ones.",
            title: "Private addresses",
            group: "Firewall",
            help: "Lists private network addresses the VM may reach. All others stay blocked."
        ),
        ConfigKeyInfo(
            path: "run.network.blockAddresses",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "A listed address is never reached.",
            title: "Blocked addresses",
            group: "Firewall",
            help: "Lists addresses and CIDR ranges the VM may never reach."
        ),
        ConfigKeyInfo(
            path: "run.network.blockCountries",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: ["KP"],
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "An address of a listed country is never reached.",
            title: "Blocked countries",
            group: "Firewall",
            help: "Lists countries by two-letter code. The VM may not reach hosts there."
        ),
        ConfigKeyInfo(
            path: "run.network.deny",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "A listed host is never reached, in every mode.",
            title: "Blocked domains",
            group: "Firewall",
            help: "Lists domains the VM may never reach, whatever else is allowed."
        ),
        ConfigKeyInfo(
            path: "run.network.disable",
            keyClass: .run,
            levels: [.agent, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "It takes rules away; see run.network.allow.",
            title: "Disabled rules",
            group: "Network",
            help: "Switches off built-in allow rules by name. It never removes a rule of a policy."
        ),
        ConfigKeyInfo(
            path: "run.network.mode",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "open",
            hint: "deny-by-default is \"allowlist\"",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([["blocked", "allowlist", "open"], ["blocked", "agent-mcp"]]),
            orderReason: "Each reaches more than the last; only agent-mcp opens ports of the Mac.",
            title: "Mode",
            group: "Network",
            help: "Sets the network mode: an allow list, or open with a block list."
        ),
        ConfigKeyInfo(
            path: "run.network.quic",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: false,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only false, so nothing tells two values apart.",
            title: "Allow QUIC",
            group: "Network",
            help: "Not used in this version. QUIC stays off and true is refused."
        ),
        ConfigKeyInfo(
            path: "run.network.recordBodies",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: true,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "On keeps more proof, off less private text; each is strict for somebody.",
            title: "Record bodies",
            group: "Network",
            help: "Saves request and response bodies. Off keeps headers and the conversation."
        ),
        ConfigKeyInfo(
            path: "run.network.registry",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.network.registry.cooldownDays",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: 7,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only 0, so nothing tells two values apart.",
            title: "Package cooldown",
            group: "Network",
            help: "Not used in this version. Only 0 is accepted."
        ),
        ConfigKeyInfo(
            path: "run.network.registry.installScripts",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: false,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "This version takes only true, so nothing tells two values apart.",
            title: "Install scripts",
            group: "Network",
            help: "Not used in this version. Install scripts stay allowed; false is refused."
        ),
        ConfigKeyInfo(
            path: "run.network.tlsPassthrough",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .both,
            part: .run,
            order: .fewer,
            orderReason: "The traffic of a listed host is not read or checked.",
            title: "Bypass hosts",
            group: "Firewall",
            help: "Lists hosts whose encrypted traffic passes the proxy without inspection."
        ),
        ConfigKeyInfo(
            path: "run.ports",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: [],
            hint: nil,
            policyClass: .policy,
            merge: .ceiling,
            applies: .mac,
            part: .run,
            order: .fewer,
            orderReason: "Each entry opens one port of the machine to the Mac.",
            title: "Ports",
            group: "Ports",
            help: "Lists ports forwarded from the VM to the Mac."
        ),
        ConfigKeyInfo(
            path: "run.profile",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "open-network",
            hint: "use strict or open-network",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .chains([["strict", "open-network", "direct", "full-access"]]),
            orderReason: "In each key it sets, a profile is at least as open as the last.",
            title: "Security profile",
            group: "Security",
            help: "Sets the security profile: strict, open-network or direct. Not full-access."
        ),
        ConfigKeyInfo(
            path: "run.restart",
            keyClass: .run,
            levels: [.project, .run],
            defaultValue: "after-restart",
            hint: nil,
            policyClass: .policy,
            applies: .mac,
            part: .run,
            order: .chains([["never", "after-restart", "always"]]),
            orderReason: "The run comes back in fewer cases.",
            title: "Restart rule",
            group: "Virtual machine",
            help: "When a kept run comes back: after a restart, always or never."
        ),
        ConfigKeyInfo(
            path: "run.security",
            keyClass: .run,
            levels: [],
            defaultValue: nil,
            hint: nil
        ),
        ConfigKeyInfo(
            path: "run.security.exclude",
            keyClass: .run,
            levels: [.global, .project],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            merge: .add,
            applies: .both,
            part: .run,
            order: .more,
            orderReason: "A listed file never enters the machine.",
            title: "Excluded files",
            group: "Security",
            help: "Lists file patterns Aviary keeps out of the VM."
        ),
        ConfigKeyInfo(path: "run.vm", keyClass: .run, levels: [], defaultValue: nil, hint: nil),
        ConfigKeyInfo(
            path: "run.vm.cpus",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: nil,
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "The run gets less of the computer.",
            title: "CPUs",
            group: "Virtual machine",
            help: "Sets how many CPUs the VM gets."
        ),
        ConfigKeyInfo(
            path: "run.vm.memory",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: nil,
            hint: "write a whole number and MB or GB, for example 16GB or 20 MB",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: .lower,
            orderReason: "The run gets less of the computer.",
            title: "Memory",
            group: "Virtual machine",
            help: "Sets how much memory the VM gets."
        ),
        ConfigKeyInfo(
            path: "run.vm.profile",
            keyClass: .run,
            levels: [.global, .agent, .project, .run],
            defaultValue: "standard",
            hint: "use a profile name from vm.profiles, such as small, standard or large",
            policyClass: .policy,
            applies: .both,
            part: .run,
            order: ConfigKeyInfo.Order.none,
            orderReason: "The sizes are names a person may define.",
            title: "Profile",
            group: "Virtual machine",
            help: "Picks the named VM size for the run."
        ),
        ConfigKeyInfo(path: "schema", keyClass: nil, levels: [], defaultValue: nil, hint: nil),
    ]
}
