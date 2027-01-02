// Code generated from schemas/agent-definition-v1.schema.json by aviary-schemagen; DO NOT EDIT.
// Change the schema, then run `make schemas-write`.

package agentdef

// Definition: An agent definition: one JSON file for each agent in
// apps/Aviary/Resources/agents. What a pattern cannot say, such as {session} exactly once,
// the daemon checks when it reads the file.
type Definition struct {
	// Color: No longer drawn; kept so that a definition of an older version loads.
	Color string `json:"color,omitzero"`

	// Command: The command the agent runs as.
	Command string `json:"command"`

	ConfigFiles []DefinitionConfigFilesItem `json:"configFiles,omitzero"`

	// Context: What Aviary knows of the agent's context window and its files.
	Context *DefinitionContext `json:"context,omitzero"`

	// Controls: What a person can change in a live run on a cluster, and what Aviary types into
	// the agent's terminal for it. Without a member the agent does not have that control.
	Controls *DefinitionControls `json:"controls,omitzero"`

	// Credentials: The agent's credentials. They are alternatives: a run signs in with one.
	Credentials []DefinitionCredentialsItem `json:"credentials,omitzero"`

	// Decoder: The decoder the gateway uses for the agent's model traffic.
	Decoder string `json:"decoder,omitzero"`

	// Files: Where Aviary's files for a run go. A part that is missing is a file the agent has no
	// place for.
	Files *DefinitionFiles `json:"files,omitzero"`

	// Guests: The guests the agent runs in.
	Guests []DefinitionGuestsItem `json:"guests,omitzero"`

	// GuidePath: Where the agent guide is written: an absolute path, or ~/ and a path.
	GuidePath string `json:"guidePath,omitzero"`

	// Home: Files in the agent's home that are filled in or joined in the VM. Any other file is
	// written whole.
	Home []DefinitionHomeItem `json:"home,omitzero"`

	// Hooks: How the agent takes hooks.
	Hooks *DefinitionHooks `json:"hooks,omitzero"`

	// ID: The agent id, equal to the file name without .json.
	ID string `json:"id"`

	// ImportFromHost: What a person may bring from the Mac.
	ImportFromHost []string `json:"importFromHost,omitzero"`

	// Install: How the agent enters its base image.
	Install DefinitionInstall `json:"install"`

	// Launch: How the agent starts.
	Launch *DefinitionLaunch `json:"launch,omitzero"`

	// Mcp: The agent's MCP servers on the Mac. How they reach the agent is context.mcpArgs or
	// files.servers.
	Mcp *DefinitionMcp `json:"mcp,omitzero"`

	// Models: What is known of the agent's models. A model that is not listed has no price.
	Models *DefinitionModels `json:"models,omitzero"`

	// Name: The name shown to the person. At most 64 characters and 105 bytes.
	Name string `json:"name"`

	// Persist: Files and folders below the guest's home that are kept between runs.
	Persist []string `json:"persist,omitzero"`

	// Rules: The ids of the built-in network rules every run of the agent gets.
	Rules []string `json:"rules,omitzero"`

	ServerTools []string `json:"serverTools,omitzero"`

	// Sessions: Where the agent keeps its sessions, and how the id is read from a path. Without
	// it Aviary cannot tell which session a run used.
	Sessions *DefinitionSessions `json:"sessions,omitzero"`

	// TurnEnd: What ends a turn.
	TurnEnd []string `json:"turnEnd,omitzero"`
}

// DefinitionConfigFilesItem: A file of the base image.
type DefinitionConfigFilesItem struct {
	Mode string `json:"mode,omitzero"`

	Owner string `json:"owner,omitzero"`

	Path string `json:"path"`

	Template string `json:"template,omitzero"`
}

// DefinitionContext: What Aviary knows of the agent's context window and its files.
type DefinitionContext struct {
	Files []DefinitionContextFilesItem `json:"files,omitzero"`

	// HookSets: The hook sets the agent takes.
	HookSets []string `json:"hookSets,omitzero"`

	// ManagedSettings: The settings file Aviary writes for a run, below /etc/<id>/.
	ManagedSettings string `json:"managedSettings,omitzero"`

	// McpArgs: Arguments that name the run's MCP server file. {file} is a whole entry or the
	// value of --name={file}.
	McpArgs []string `json:"mcpArgs,omitzero"`

	// Sift: How Sift is attached: after the command, or around it.
	Sift DefinitionContextSift `json:"sift,omitzero"`

	// Usage: The reader of token use.
	Usage string `json:"usage,omitzero"`

	Windows []DefinitionContextWindowsItem `json:"windows,omitzero"`
}

// DefinitionContextFilesItem: A file or folder of the guest that Aviary may list and read.
type DefinitionContextFilesItem struct {
	// Base: What path is relative to.
	Base DefinitionContextFilesItemBase `json:"base"`

	// Folder: True for a folder, whose files are listed.
	Folder bool `json:"folder,omitzero"`

	// ID: The id the app asks for the file by.
	ID string `json:"id"`

	// Path: A clean relative path.
	Path string `json:"path"`

	// Title: The name shown to the person.
	Title string `json:"title"`
}

// DefinitionContextFilesItemBase: What path is relative to.
type DefinitionContextFilesItemBase string

// DefinitionContextFilesItemBaseHome is `home`.
const DefinitionContextFilesItemBaseHome DefinitionContextFilesItemBase = "home"

// DefinitionContextFilesItemBaseWorkspace is `workspace`.
const DefinitionContextFilesItemBaseWorkspace DefinitionContextFilesItemBase = "workspace"

// DefinitionContextSift: How Sift is attached: after the command, or around it.
type DefinitionContextSift string

// DefinitionContextSiftPost is `post`.
const DefinitionContextSiftPost DefinitionContextSift = "post"

// DefinitionContextSiftWrap is `wrap`.
const DefinitionContextSiftWrap DefinitionContextSift = "wrap"

// DefinitionContextWindowsItem: The window of the models with a matching name.
type DefinitionContextWindowsItem struct {
	// AutoCompact: The tokens at which the agent compacts by itself.
	AutoCompact int `json:"autoCompact,omitzero"`

	// Model: A model name; * stands for any characters.
	Model string `json:"model"`

	// Tokens: The model's context window.
	Tokens int `json:"tokens"`
}

// DefinitionControls: What a person can change in a live run on a cluster, and what Aviary
// types into the agent's terminal for it. Without a member the agent does not have that
// control.
type DefinitionControls struct {
	// Effort: The effort level.
	Effort *DefinitionControlsEffort `json:"effort,omitzero"`

	// Mode: The permission mode.
	Mode *DefinitionControlsMode `json:"mode,omitzero"`

	// Model: The model.
	Model *DefinitionControlsModel `json:"model,omitzero"`
}

// DefinitionControlsEffort: The effort level.
type DefinitionControlsEffort struct {
	// Line: The line that a person would type; {value} is the new value.
	Line string `json:"line"`
}

// DefinitionControlsMode: The permission mode.
type DefinitionControlsMode struct {
	// Key: The key that goes to the next mode.
	Key DefinitionControlsModeKey `json:"key"`

	// Values: The modes in the order of the key, in the words of the agent's hook.
	Values []string `json:"values"`

	// WithSkip: The modes that are there only when the agent started with
	// launch.skipPermissionsArgs.
	WithSkip []string `json:"withSkip,omitzero"`
}

// DefinitionControlsModeKey: The key that goes to the next mode.
type DefinitionControlsModeKey string

// DefinitionControlsModeKeyShiftTab is `shift+tab`.
const DefinitionControlsModeKeyShiftTab DefinitionControlsModeKey = "shift+tab"

// DefinitionControlsModel: The model.
type DefinitionControlsModel struct {
	// Line: The line that a person would type; {value} is the new value.
	Line string `json:"line"`
}

// DefinitionCredentialsItem: One credential of the agent.
type DefinitionCredentialsItem struct {
	// Choices: The ways to fill the slot.
	Choices []DefinitionCredentialsItemChoicesItem `json:"choices"`

	// Hosts: The hosts the secret may be sent to.
	Hosts []string `json:"hosts"`

	// Schema: The schema of the requests that carry the slot's secret. A slot of a sign-in Aviary
	// knows names the schema the code fixes.
	Schema string `json:"schema,omitzero"`

	// Slot: The credential's name, as the rules name it.
	Slot string `json:"slot"`
}

// DefinitionCredentialsItemChoicesItem: One way to sign in.
type DefinitionCredentialsItemChoicesItem struct {
	// Env: The variable the agent reads.
	Env string `json:"env"`

	// Format: What the header holds: a prefix and {secret}.
	Format string `json:"format"`

	// Header: The header the secret is sent in.
	Header string `json:"header"`

	// Hint: One plain sentence for the person.
	Hint string `json:"hint,omitzero"`

	// ID: The way's id. Its slot is <slot>-<id>.
	ID string `json:"id"`

	// LaunchArgs: Arguments added after launch.argv when a run signs in this way.
	LaunchArgs []string `json:"launchArgs,omitzero"`

	// ModelGateway: This way signs in at the model gateway of run.agent.modelGateway.address and
	// not at the provider. {gateway} in launchArgs is its address. Only with setup.paste.
	ModelGateway *DefinitionCredentialsItemChoicesItemModelGateway `json:"modelGateway,omitzero"`

	// Setup: How the secret reaches Aviary: exactly one of paste, hostCommand, hostKeychain and
	// hostFile.
	Setup DefinitionCredentialsItemChoicesItemSetup `json:"setup"`

	// SignInFile: A sign-in file the VM gets, with a placeholder and no secret. Only with
	// setup.hostFile.
	SignInFile *DefinitionCredentialsItemChoicesItemSignInFile `json:"signInFile,omitzero"`

	// Title: The name shown to the person.
	Title string `json:"title"`
}

// DefinitionCredentialsItemChoicesItemModelGateway: This way signs in at the model gateway of
// run.agent.modelGateway.address and not at the provider. {gateway} in launchArgs is its
// address. Only with setup.paste.
type DefinitionCredentialsItemChoicesItemModelGateway struct {
	// Variable: The variable that takes the address of the gateway.
	Variable string `json:"variable,omitzero"`
}

// DefinitionCredentialsItemChoicesItemSetup: How the secret reaches Aviary: exactly one of
// paste, hostCommand, hostKeychain and hostFile.
type DefinitionCredentialsItemChoicesItemSetup struct {
	// AccountPath: The keys of the account id, with dots.
	AccountPath string `json:"accountPath,omitzero"`

	// ExpiresAtPath: The keys of the time the token ends, with dots.
	ExpiresAtPath string `json:"expiresAtPath,omitzero"`

	// HostCommand: The app runs this command on the Mac and reads a token from its output. Only a
	// command of the fixed list of Aviary is accepted.
	HostCommand []string `json:"hostCommand,omitzero"`

	// HostFile: The sign-in file of another program, read at each run start. Only a file Aviary
	// lists is accepted.
	HostFile string `json:"hostFile,omitzero"`

	// HostKeychain: The Keychain item of another program, read at each run start. Only an item
	// Aviary lists is accepted.
	HostKeychain string `json:"hostKeychain,omitzero"`

	// Paste: The person pastes the secret.
	Paste bool `json:"paste,omitzero"`

	// TokenPath: The keys of the token in the item or file, with dots.
	TokenPath string `json:"tokenPath,omitzero"`

	// TokenPrefix: How the token starts.
	TokenPrefix string `json:"tokenPrefix,omitzero"`
}

// DefinitionCredentialsItemChoicesItemSignInFile: A sign-in file the VM gets, with a
// placeholder and no secret. Only with setup.hostFile.
type DefinitionCredentialsItemChoicesItemSignInFile struct {
	// Form: The form of the file.
	Form DefinitionCredentialsItemChoicesItemSignInFileForm `json:"form"`

	// Path: The file's path below the agent's home.
	Path string `json:"path"`
}

// DefinitionCredentialsItemChoicesItemSignInFileForm: The form of the file.
type DefinitionCredentialsItemChoicesItemSignInFileForm string

// DefinitionCredentialsItemChoicesItemSignInFileFormOpenaiChatgptAuth is `openai-chatgpt-auth`.
const DefinitionCredentialsItemChoicesItemSignInFileFormOpenaiChatgptAuth DefinitionCredentialsItemChoicesItemSignInFileForm = "openai-chatgpt-auth"

// DefinitionFiles: Where Aviary's files for a run go. A part that is missing is a file the
// agent has no place for.
type DefinitionFiles struct {
	// Notebook: The read-only copy of the shared memory. At the guide's own path it follows the
	// guide.
	Notebook *DefinitionFilesNotebook `json:"notebook,omitzero"`

	// OwnSubagents: The folder of a person's own subagents, below the home and below a project.
	OwnSubagents string `json:"ownSubagents,omitzero"`

	// Servers: The agent's own file of MCP servers, for an agent that takes none as an argument.
	Servers *DefinitionFilesServers `json:"servers,omitzero"`

	// Skill: The file of a skill; {name} is its name.
	Skill string `json:"skill,omitzero"`

	// Subagents: The file of a subagent; {name} is its name.
	Subagents string `json:"subagents,omitzero"`
}

// DefinitionFilesNotebook: The read-only copy of the shared memory. At the guide's own path
// it follows the guide.
type DefinitionFilesNotebook struct {
	// ImportIn: The memory file that names an absolute path.
	ImportIn string `json:"importIn,omitzero"`

	// ImportLine: The line that names it; {path} is the path.
	ImportLine string `json:"importLine,omitzero"`

	// Path: A file only root can change (an absolute path), or one in the home folder (~/ and a
	// path).
	Path string `json:"path"`
}

// DefinitionFilesServers: The agent's own file of MCP servers, for an agent that takes none
// as an argument.
type DefinitionFilesServers struct {
	Format DefinitionFilesServersFormat `json:"format"`

	// Path: ~/ and a path.
	Path string `json:"path"`

	// Table: The key or the table that holds the servers by name.
	Table string `json:"table"`
}

type DefinitionFilesServersFormat string

// DefinitionFilesServersFormatJson is `json`.
const DefinitionFilesServersFormatJson DefinitionFilesServersFormat = "json"

// DefinitionFilesServersFormatToml is `toml`.
const DefinitionFilesServersFormatToml DefinitionFilesServersFormat = "toml"

type DefinitionGuestsItem string

// DefinitionGuestsItemLinux is `linux`.
const DefinitionGuestsItemLinux DefinitionGuestsItem = "linux"

// DefinitionGuestsItemMacos is `macos`.
const DefinitionGuestsItemMacos DefinitionGuestsItem = "macos"

type DefinitionHomeItem struct {
	// Block: The name in the marks of a block.
	Block string `json:"block,omitzero"`

	// IfArgument: The seed is written when the agent starts with this argument.
	IfArgument string `json:"ifArgument,omitzero"`

	// IfVariables: The seed is written when one of these variables is set.
	IfVariables []string `json:"ifVariables,omitzero"`

	// Join: How a new version joins the file that is there: json sets keys, jsonAdds only adds
	// the ones that are missing, block replaces a marked part of a text.
	Join DefinitionHomeItemJoin `json:"join"`

	// Keys: The keys of a json file that are joined below the top level.
	Keys []DefinitionHomeItemKeysItem `json:"keys,omitzero"`

	// Path: Below the home folder.
	Path string `json:"path"`

	// Seed: A JSON object, written as text, for the start of a run, so that the agent does not
	// ask its first questions. {folder} is the folder the agent starts in, and {tail:NAME} the
	// end of the variable NAME, which holds a placeholder.
	Seed string `json:"seed,omitzero"`
}

// DefinitionHomeItemJoin: How a new version joins the file that is there: json sets keys,
// jsonAdds only adds the ones that are missing, block replaces a marked part of a text.
type DefinitionHomeItemJoin string

// DefinitionHomeItemJoinJson is `json`.
const DefinitionHomeItemJoinJson DefinitionHomeItemJoin = "json"

// DefinitionHomeItemJoinJsonAdds is `jsonAdds`.
const DefinitionHomeItemJoinJsonAdds DefinitionHomeItemJoin = "jsonAdds"

// DefinitionHomeItemJoinBlock is `block`.
const DefinitionHomeItemJoinBlock DefinitionHomeItemJoin = "block"

type DefinitionHomeItemKeysItem struct {
	// Keep: Keys whose value in the file wins: the person decided it.
	Keep []string `json:"keep,omitzero"`

	Levels int `json:"levels"`

	Name string `json:"name"`

	// Strict: A value that is not an object is an error, and the file stays as it is.
	Strict bool `json:"strict,omitzero"`
}

// DefinitionHooks: How the agent takes hooks.
type DefinitionHooks struct {
	// CommandRules: Files and folders where the agent may have rules of its own for commands. A
	// hook changes no command when one is there, or when this is left out.
	CommandRules *DefinitionHooksCommandRules `json:"commandRules,omitzero"`

	// CoversSubagents: Whether hooks run for the tool calls of a subagent. Left out: not known.
	CoversSubagents bool `json:"coversSubagents,omitzero"`

	// File: The agent's own file of hooks: an absolute path. Without it hooks go into
	// context.managedSettings.
	File string `json:"file,omitzero"`

	// Moments: The agent's name for each moment a hook of Aviary runs at. A moment that is
	// missing has no hook.
	Moments DefinitionHooksMoments `json:"moments"`

	// NeverAsks: The permission mode in which the agent asks nothing. Only then does a hook
	// change a command.
	NeverAsks string `json:"neverAsks,omitzero"`

	// Payload: Where a hook finds each value in its input: keys with a dot between them. A value
	// that is missing is one the agent does not send.
	Payload *DefinitionHooksPayload `json:"payload,omitzero"`

	// Tools: The agent's names of the tools that a hook asks for by name.
	Tools *DefinitionHooksTools `json:"tools,omitzero"`
}

// DefinitionHooksCommandRules: Files and folders where the agent may have rules of its own
// for commands. A hook changes no command when one is there, or when this is left out.
type DefinitionHooksCommandRules struct {
	// Env: A variable that names another home of the agent.
	Env string `json:"env,omitzero"`

	// EnvPaths: Paths below that home.
	EnvPaths []string `json:"envPaths,omitzero"`

	// Home: Paths below the home folder.
	Home []string `json:"home,omitzero"`

	// Project: Paths below the working folder and each folder above it.
	Project []string `json:"project,omitzero"`

	// System: Absolute paths.
	System []string `json:"system,omitzero"`
}

// DefinitionHooksMoments: The agent's name for each moment a hook of Aviary runs at. A moment
// that is missing has no hook.
type DefinitionHooksMoments struct {
	AfterTool string `json:"afterTool,omitzero"`

	BeforeTool string `json:"beforeTool,omitzero"`

	// Prompt: The person sends a prompt.
	Prompt string `json:"prompt,omitzero"`

	TurnEnd string `json:"turnEnd,omitzero"`
}

// DefinitionHooksPayload: Where a hook finds each value in its input: keys with a dot between
// them. A value that is missing is one the agent does not send.
type DefinitionHooksPayload struct {
	Cwd string `json:"cwd,omitzero"`

	Event string `json:"event,omitzero"`

	Input string `json:"input,omitzero"`

	Mode string `json:"mode,omitzero"`

	Output string `json:"output,omitzero"`

	Session string `json:"session,omitzero"`

	SubagentId string `json:"subagentId,omitzero"`

	SubagentType string `json:"subagentType,omitzero"`

	Tool string `json:"tool,omitzero"`
}

// DefinitionHooksTools: The agent's names of the tools that a hook asks for by name.
type DefinitionHooksTools struct {
	Read string `json:"read,omitzero"`

	// Servers: What the name of every tool of an MCP server starts with.
	Servers string `json:"servers,omitzero"`

	Shell string `json:"shell,omitzero"`

	Subagent string `json:"subagent,omitzero"`
}

// DefinitionInstall: How the agent enters its base image.
type DefinitionInstall struct {
	// Script: The script run when the base image is built. ${version} stands for the version.
	Script string `json:"script"`

	// Verify: The command that checks the installed agent.
	Verify string `json:"verify"`

	// Version: The pinned version.
	Version string `json:"version"`
}

// DefinitionLaunch: How the agent starts.
type DefinitionLaunch struct {
	// Argv: The program and its arguments.
	Argv []string `json:"argv"`

	// ContinueArgs: Arguments that continue the latest session.
	ContinueArgs []string `json:"continueArgs,omitzero"`

	// EffortArgs: Arguments that choose the effort level. {effort} is one whole element, or the
	// value of one <key>={effort} element.
	EffortArgs []string `json:"effortArgs,omitzero"`

	// EffortLevels: The effort levels the agent accepts.
	EffortLevels []string `json:"effortLevels,omitzero"`

	// Environment: Variables of every run. The person's own variables win.
	Environment map[string]string `json:"environment,omitzero"`

	// Headless: How the agent takes a task with nobody there. Without it no such run starts.
	Headless *DefinitionLaunchHeadless `json:"headless,omitzero"`

	// ModelArgs: Arguments that choose the model. {model} is one whole element.
	ModelArgs []string `json:"modelArgs,omitzero"`

	// ModelList: Where the app reads the agent's own model list.
	ModelList string `json:"modelList,omitzero"`

	// Models: Model names the app suggests.
	Models []string `json:"models,omitzero"`

	// PromptArgs: Arguments that pass the task text. They end with -- and {prompt}.
	PromptArgs []string `json:"promptArgs,omitzero"`

	// ResumeArgs: Arguments that resume one session. They hold {session} exactly once.
	ResumeArgs []string `json:"resumeArgs,omitzero"`

	// RootEnv: Variables set when the agent runs as root.
	RootEnv map[string]string `json:"rootEnv,omitzero"`

	// SkipPermissionsArgs: Arguments that skip the agent's own permission prompts.
	SkipPermissionsArgs []string `json:"skipPermissionsArgs,omitzero"`
}

// DefinitionLaunchHeadless: How the agent takes a task with nobody there. Without it no such
// run starts.
type DefinitionLaunchHeadless struct {
	// Argv: The program and its arguments for a task, without the task.
	Argv []string `json:"argv"`

	// RefusesWithoutAnswer: Whether the program refuses a tool call that needs an answer when
	// permissions are asked. Without it asking protects nothing in a task.
	RefusesWithoutAnswer bool `json:"refusesWithoutAnswer,omitzero"`

	// Result: The reader of the program's standard output.
	Result string `json:"result"`

	// SkipPermissionsArgs: Used in place of launch.skipPermissionsArgs for a task.
	SkipPermissionsArgs []string `json:"skipPermissionsArgs,omitzero"`
}

// DefinitionMcp: The agent's MCP servers on the Mac. How they reach the agent is
// context.mcpArgs or files.servers.
type DefinitionMcp struct {
	// OnMac: Where a person's own MCP servers are listed. Only the files of McpSourceAllowed are
	// accepted.
	OnMac *DefinitionMcpOnMac `json:"onMac,omitzero"`
}

// DefinitionMcpOnMac: Where a person's own MCP servers are listed. Only the files of
// McpSourceAllowed are accepted.
type DefinitionMcpOnMac struct {
	// Key: The key or the table that holds the servers by name.
	Key string `json:"key"`

	// Path: A file of the home folder of this Mac, ~/ and a path.
	Path string `json:"path"`
}

// DefinitionModels: What is known of the agent's models. A model that is not listed has no
// price.
type DefinitionModels struct {
	// IdPrefix: How the agent's full model ids begin.
	IdPrefix string `json:"idPrefix,omitzero"`

	Prices []DefinitionModelsPricesItem `json:"prices,omitzero"`

	// PricesReadOn: The day the prices were read.
	PricesReadOn string `json:"pricesReadOn,omitzero"`
}

// DefinitionModelsPricesItem: The price of one group of models.
type DefinitionModelsPricesItem struct {
	// Alias: The short name the agent's command takes.
	Alias string `json:"alias,omitzero"`

	// CacheRead: Dollars for a million tokens.
	CacheRead float64 `json:"cacheRead"`

	// CacheWrite: Dollars for a million tokens.
	CacheWrite float64 `json:"cacheWrite"`

	// Ids: The model ids with this price, the alias's first.
	Ids []string `json:"ids"`

	// Input: Dollars for a million tokens.
	Input float64 `json:"input"`

	// LongCacheRead: Dollars for a million tokens of a long request.
	LongCacheRead float64 `json:"longCacheRead,omitzero"`

	// LongCacheWrite: Dollars for a million tokens of a long request.
	LongCacheWrite float64 `json:"longCacheWrite,omitzero"`

	// LongFrom: A prompt longer than this has the long prices.
	LongFrom int `json:"longFrom,omitzero"`

	// LongInput: Dollars for a million tokens of a long request.
	LongInput float64 `json:"longInput,omitzero"`

	// LongOutput: Dollars for a million tokens of a long request.
	LongOutput float64 `json:"longOutput,omitzero"`

	// Output: Dollars for a million tokens.
	Output float64 `json:"output"`
}

// DefinitionSessions: Where the agent keeps its sessions, and how the id is read from a path.
// Without it Aviary cannot tell which session a run used.
type DefinitionSessions struct {
	// Pattern: The path of a session file below root. {session} is the id, {folder} a whole part
	// with any name, {digits:N} N digits, {stamp} a time.
	Pattern string `json:"pattern"`

	// Root: The folder of the session files.
	Root string `json:"root"`
}

// definitionSchema is what check.go compares a definition with.
const definitionSchema = "{\"properties\":{\"color\":{\"pattern\":\"^#[0-9A-Fa-f]{6}$\",\"type\":\"string\"},\"command\":{\"pattern\":\"\\\\S\",\"type\":\"string\"},\"configFiles\":{\"items\":{\"properties\":{\"mode\":{\"pattern\":\"^0[0-7]{3}$\",\"type\":\"string\"},\"owner\":{\"type\":\"string\"},\"path\":{\"type\":\"string\"},\"template\":{\"type\":\"string\"}},\"required\":[\"path\"],\"type\":\"object\"},\"type\":\"array\"},\"context\":{\"properties\":{\"files\":{\"items\":{\"properties\":{\"base\":{\"enum\":[\"home\",\"workspace\"],\"type\":\"string\"},\"folder\":{\"type\":\"boolean\"},\"id\":{\"pattern\":\"^[a-z0-9-]{1,32}$\",\"type\":\"string\"},\"path\":{\"pattern\":\"^(?!/)(?!.*(^|/)\\\\.{0,2}(/|$))[^\\\\x00-\\\\x1f]{1,512}$\",\"type\":\"string\"},\"title\":{\"pattern\":\"^.{1,64}$\",\"type\":\"string\"}},\"required\":[\"base\",\"id\",\"path\",\"title\"],\"type\":\"object\"},\"type\":\"array\"},\"hookSets\":{\"items\":{\"pattern\":\"^[A-Za-z0-9._\\\\[\\\\]][A-Za-z0-9._\\\\[\\\\]-]{0,63}$\",\"type\":\"string\"},\"type\":\"array\"},\"managedSettings\":{\"pattern\":\"^/.*\\\\.json$\",\"type\":\"string\"},\"mcpArgs\":{\"items\":{\"pattern\":\".\",\"type\":\"string\"},\"type\":\"array\"},\"sift\":{\"enum\":[\"post\",\"wrap\"],\"type\":\"string\"},\"usage\":{\"pattern\":\"^[A-Za-z0-9._\\\\[\\\\]][A-Za-z0-9._\\\\[\\\\]-]{0,63}$\",\"type\":\"string\"},\"windows\":{\"items\":{\"properties\":{\"autoCompact\":{\"maximum\":100000000,\"minimum\":1,\"type\":\"integer\"},\"model\":{\"pattern\":\"^[A-Za-z0-9._\\\\[\\\\]*][A-Za-z0-9._\\\\[\\\\]*-]{0,63}$\",\"type\":\"string\"},\"tokens\":{\"maximum\":100000000,\"minimum\":1,\"type\":\"integer\"}},\"required\":[\"model\",\"tokens\"],\"type\":\"object\"},\"type\":\"array\"}},\"required\":[],\"type\":\"object\"},\"controls\":{\"properties\":{\"effort\":{\"properties\":{\"line\":{\"pattern\":\"^[ -~]{1,200}$\",\"type\":\"string\"}},\"required\":[\"line\"],\"type\":\"object\"},\"mode\":{\"properties\":{\"key\":{\"enum\":[\"shift+tab\"],\"type\":\"string\"},\"values\":{\"items\":{\"pattern\":\"^[A-Za-z0-9._\\\\[\\\\]][A-Za-z0-9._\\\\[\\\\]-]{0,63}$\",\"type\":\"string\"},\"type\":\"array\"},\"withSkip\":{\"items\":{\"pattern\":\"^[A-Za-z0-9._\\\\[\\\\]][A-Za-z0-9._\\\\[\\\\]-]{0,63}$\",\"type\":\"string\"},\"type\":\"array\"}},\"required\":[\"key\",\"values\"],\"type\":\"object\"},\"model\":{\"properties\":{\"line\":{\"pattern\":\"^[ -~]{1,200}$\",\"type\":\"string\"}},\"required\":[\"line\"],\"type\":\"object\"}},\"required\":[],\"type\":\"object\"},\"credentials\":{\"items\":{\"properties\":{\"choices\":{\"items\":{\"properties\":{\"env\":{\"pattern\":\"^[A-Z_][A-Z0-9_]{0,63}$\",\"type\":\"string\"},\"format\":{\"pattern\":\"^(?!.*\\\\{secret\\\\}.*\\\\{secret\\\\})[ -~]{0,32}\\\\{secret\\\\}$\",\"type\":\"string\"},\"header\":{\"pattern\":\"^[!#$%&'*+.^_`|~0-9A-Za-z-]{1,256}$\",\"type\":\"string\"},\"hint\":{\"pattern\":\"^[^\\\\p{Cc}\\\\p{Cf}\\\\p{Zl}\\\\p{Zp}]{1,200}$\",\"type\":\"string\"},\"id\":{\"pattern\":\"^[a-z0-9-]{1,32}$\",\"type\":\"string\"},\"launchArgs\":{\"items\":{\"pattern\":\"^[^\\\\p{Cc}\\\\p{Cf}\\\\p{Zl}\\\\p{Zp}]+$\",\"type\":\"string\"},\"type\":\"array\"},\"modelGateway\":{\"properties\":{\"variable\":{\"pattern\":\"^[A-Z_][A-Z0-9_]{0,63}$\",\"type\":\"string\"}},\"required\":[],\"type\":\"object\"},\"setup\":{\"properties\":{\"accountPath\":{\"type\":\"string\"},\"expiresAtPath\":{\"type\":\"string\"},\"hostCommand\":{\"items\":{\"pattern\":\"^[^\\\\p{Cc}\\\\p{Cf}\\\\p{Zl}\\\\p{Zp}]+$\",\"type\":\"string\"},\"type\":\"array\"},\"hostFile\":{\"type\":\"string\"},\"hostKeychain\":{\"type\":\"string\"},\"paste\":{\"type\":\"boolean\"},\"tokenPath\":{\"type\":\"string\"},\"tokenPrefix\":{\"pattern\":\"^[ -~]{3,32}$\",\"type\":\"string\"}},\"required\":[],\"type\":\"object\"},\"signInFile\":{\"properties\":{\"form\":{\"enum\":[\"openai-chatgpt-auth\"],\"type\":\"string\"},\"path\":{\"pattern\":\"^[^\\\\p{Cc}\\\\p{Cf}\\\\p{Zl}\\\\p{Zp}]{1,512}$\",\"type\":\"string\"}},\"required\":[\"form\",\"path\"],\"type\":\"object\"},\"title\":{\"pattern\":\"^(?=.*\\\\S)[^\\\\p{Cc}\\\\p{Cf}\\\\p{Zl}\\\\p{Zp}]{1,64}$\",\"type\":\"string\"}},\"required\":[\"env\",\"format\",\"header\",\"id\",\"setup\",\"title\"],\"type\":\"object\"},\"type\":\"array\"},\"hosts\":{\"items\":{\"pattern\":\"^[A-Za-z0-9-]+(\\\\.[A-Za-z0-9-]+)*$\",\"type\":\"string\"},\"type\":\"array\"},\"schema\":{\"pattern\":\"^[a-z0-9-]{1,64}$\",\"type\":\"string\"},\"slot\":{\"pattern\":\"^[a-z0-9][a-z0-9-]{0,63}$\",\"type\":\"string\"}},\"required\":[\"choices\",\"hosts\",\"slot\"],\"type\":\"object\"},\"type\":\"array\"},\"decoder\":{\"pattern\":\"^[a-z][a-z0-9-]{0,63}$\",\"type\":\"string\"},\"files\":{\"properties\":{\"notebook\":{\"properties\":{\"importIn\":{\"type\":\"string\"},\"importLine\":{\"pattern\":\"^.{1,200}$\",\"type\":\"string\"},\"path\":{\"type\":\"string\"}},\"required\":[\"path\"],\"type\":\"object\"},\"ownSubagents\":{\"pattern\":\"^(?!/)(?!.*(^|/)\\\\.{0,2}(/|$))[^\\\\x00-\\\\x1f]{1,255}$\",\"type\":\"string\"},\"servers\":{\"properties\":{\"format\":{\"enum\":[\"json\",\"toml\"],\"type\":\"string\"},\"path\":{\"type\":\"string\"},\"table\":{\"pattern\":\"^[A-Za-z0-9._-]{1,64}$\",\"type\":\"string\"}},\"required\":[\"format\",\"path\",\"table\"],\"type\":\"object\"},\"skill\":{\"type\":\"string\"},\"subagents\":{\"type\":\"string\"}},\"required\":[],\"type\":\"object\"},\"guests\":{\"items\":{\"enum\":[\"linux\",\"macos\"],\"type\":\"string\"},\"type\":\"array\"},\"guidePath\":{\"type\":\"string\"},\"home\":{\"items\":{\"properties\":{\"block\":{\"pattern\":\"^[A-Za-z0-9._-]{1,64}$\",\"type\":\"string\"},\"ifArgument\":{\"pattern\":\".\",\"type\":\"string\"},\"ifVariables\":{\"items\":{\"pattern\":\"^[A-Za-z0-9._-]{1,64}$\",\"type\":\"string\"},\"type\":\"array\"},\"join\":{\"enum\":[\"json\",\"jsonAdds\",\"block\"],\"type\":\"string\"},\"keys\":{\"items\":{\"properties\":{\"keep\":{\"items\":{\"pattern\":\"^[A-Za-z0-9._-]{1,64}$\",\"type\":\"string\"},\"type\":\"array\"},\"levels\":{\"maximum\":4,\"minimum\":1,\"type\":\"integer\"},\"name\":{\"pattern\":\"^[A-Za-z0-9._-]{1,64}$\",\"type\":\"string\"},\"strict\":{\"type\":\"boolean\"}},\"required\":[\"levels\",\"name\"],\"type\":\"object\"},\"maxItems\":8,\"type\":\"array\"},\"path\":{\"pattern\":\"^(?!/)(?!.*(^|/)\\\\.{0,2}(/|$))[^\\\\x00-\\\\x1f]{1,255}$\",\"type\":\"string\"},\"seed\":{\"pattern\":\"^\\\\{\",\"type\":\"string\"}},\"required\":[\"join\",\"path\"],\"type\":\"object\"},\"maxItems\":8,\"type\":\"array\"},\"hooks\":{\"properties\":{\"commandRules\":{\"properties\":{\"env\":{\"pattern\":\"^[A-Za-z0-9._-]{1,64}$\",\"type\":\"string\"},\"envPaths\":{\"items\":{\"pattern\":\"^(?!/)(?!.*(^|/)\\\\.{0,2}(/|$))[^\\\\x00-\\\\x1f]{1,255}$\",\"type\":\"string\"},\"type\":\"array\"},\"home\":{\"items\":{\"pattern\":\"^(?!/)(?!.*(^|/)\\\\.{0,2}(/|$))[^\\\\x00-\\\\x1f]{1,255}$\",\"type\":\"string\"},\"type\":\"array\"},\"project\":{\"items\":{\"pattern\":\"^(?!/)(?!.*(^|/)\\\\.{0,2}(/|$))[^\\\\x00-\\\\x1f]{1,255}$\",\"type\":\"string\"},\"type\":\"array\"},\"system\":{\"items\":{\"pattern\":\"^/(?!.*(^|/)\\\\.{0,2}(/|$))[^\\\\x00-\\\\x1f]{1,254}$\",\"type\":\"string\"},\"type\":\"array\"}},\"required\":[],\"type\":\"object\"},\"coversSubagents\":{\"type\":\"boolean\"},\"file\":{\"pattern\":\"^/.*\\\\.json$\",\"type\":\"string\"},\"moments\":{\"properties\":{\"afterTool\":{\"pattern\":\"^[A-Za-z0-9._-]{1,64}$\",\"type\":\"string\"},\"beforeTool\":{\"pattern\":\"^[A-Za-z0-9._-]{1,64}$\",\"type\":\"string\"},\"prompt\":{\"pattern\":\"^[A-Za-z0-9._-]{1,64}$\",\"type\":\"string\"},\"turnEnd\":{\"pattern\":\"^[A-Za-z0-9._-]{1,64}$\",\"type\":\"string\"}},\"required\":[],\"type\":\"object\"},\"neverAsks\":{\"pattern\":\"^[A-Za-z0-9._-]{1,64}$\",\"type\":\"string\"},\"payload\":{\"properties\":{\"cwd\":{\"pattern\":\"^[A-Za-z0-9_-]{1,64}(\\\\.[A-Za-z0-9_-]{1,64}){0,7}$\",\"type\":\"string\"},\"event\":{\"pattern\":\"^[A-Za-z0-9_-]{1,64}(\\\\.[A-Za-z0-9_-]{1,64}){0,7}$\",\"type\":\"string\"},\"input\":{\"pattern\":\"^[A-Za-z0-9_-]{1,64}(\\\\.[A-Za-z0-9_-]{1,64}){0,7}$\",\"type\":\"string\"},\"mode\":{\"pattern\":\"^[A-Za-z0-9_-]{1,64}(\\\\.[A-Za-z0-9_-]{1,64}){0,7}$\",\"type\":\"string\"},\"output\":{\"pattern\":\"^[A-Za-z0-9_-]{1,64}(\\\\.[A-Za-z0-9_-]{1,64}){0,7}$\",\"type\":\"string\"},\"session\":{\"pattern\":\"^[A-Za-z0-9_-]{1,64}(\\\\.[A-Za-z0-9_-]{1,64}){0,7}$\",\"type\":\"string\"},\"subagentId\":{\"pattern\":\"^[A-Za-z0-9_-]{1,64}(\\\\.[A-Za-z0-9_-]{1,64}){0,7}$\",\"type\":\"string\"},\"subagentType\":{\"pattern\":\"^[A-Za-z0-9_-]{1,64}(\\\\.[A-Za-z0-9_-]{1,64}){0,7}$\",\"type\":\"string\"},\"tool\":{\"pattern\":\"^[A-Za-z0-9_-]{1,64}(\\\\.[A-Za-z0-9_-]{1,64}){0,7}$\",\"type\":\"string\"}},\"required\":[],\"type\":\"object\"},\"tools\":{\"properties\":{\"read\":{\"pattern\":\"^[A-Za-z0-9._-]{1,64}$\",\"type\":\"string\"},\"servers\":{\"pattern\":\"^[A-Za-z0-9._-]{1,64}$\",\"type\":\"string\"},\"shell\":{\"pattern\":\"^[A-Za-z0-9._-]{1,64}$\",\"type\":\"string\"},\"subagent\":{\"pattern\":\"^[A-Za-z0-9._-]{1,64}$\",\"type\":\"string\"}},\"required\":[],\"type\":\"object\"}},\"required\":[\"moments\"],\"type\":\"object\"},\"id\":{\"pattern\":\"^[a-z][a-z0-9-]{0,63}$\",\"type\":\"string\"},\"importFromHost\":{\"items\":{\"pattern\":\"^~/(?!/)(?!.*(^|/)\\\\.{1,2}(/|$))[^\\\\x00-\\\\x1f]+$\",\"type\":\"string\"},\"type\":\"array\"},\"install\":{\"properties\":{\"script\":{\"pattern\":\"\\\\S\",\"type\":\"string\"},\"verify\":{\"pattern\":\"\\\\S\",\"type\":\"string\"},\"version\":{\"pattern\":\"\\\\S\",\"type\":\"string\"}},\"required\":[\"script\",\"verify\",\"version\"],\"type\":\"object\"},\"launch\":{\"properties\":{\"argv\":{\"items\":{\"pattern\":\".\",\"type\":\"string\"},\"type\":\"array\"},\"continueArgs\":{\"items\":{\"pattern\":\".\",\"type\":\"string\"},\"type\":\"array\"},\"effortArgs\":{\"items\":{\"pattern\":\".\",\"type\":\"string\"},\"type\":\"array\"},\"effortLevels\":{\"items\":{\"pattern\":\"^[A-Za-z0-9._\\\\[\\\\]][A-Za-z0-9._\\\\[\\\\]-]{0,63}$\",\"type\":\"string\"},\"type\":\"array\"},\"environment\":{\"type\":\"object\",\"values\":{\"type\":\"string\"}},\"headless\":{\"properties\":{\"argv\":{\"items\":{\"pattern\":\".\",\"type\":\"string\"},\"type\":\"array\"},\"refusesWithoutAnswer\":{\"type\":\"boolean\"},\"result\":{\"pattern\":\"^[a-z][a-z0-9-]{0,63}$\",\"type\":\"string\"},\"skipPermissionsArgs\":{\"items\":{\"pattern\":\".\",\"type\":\"string\"},\"type\":\"array\"}},\"required\":[\"argv\",\"result\"],\"type\":\"object\"},\"modelArgs\":{\"items\":{\"pattern\":\".\",\"type\":\"string\"},\"type\":\"array\"},\"modelList\":{\"pattern\":\"^[a-z][a-z0-9-]{0,63}$\",\"type\":\"string\"},\"models\":{\"items\":{\"pattern\":\"^[A-Za-z0-9._\\\\[\\\\]][A-Za-z0-9._\\\\[\\\\]-]{0,63}$\",\"type\":\"string\"},\"type\":\"array\"},\"promptArgs\":{\"items\":{\"pattern\":\".\",\"type\":\"string\"},\"type\":\"array\"},\"resumeArgs\":{\"items\":{\"type\":\"string\"},\"type\":\"array\"},\"rootEnv\":{\"type\":\"object\",\"values\":{\"type\":\"string\"}},\"skipPermissionsArgs\":{\"items\":{\"type\":\"string\"},\"type\":\"array\"}},\"required\":[\"argv\"],\"type\":\"object\"},\"mcp\":{\"properties\":{\"onMac\":{\"properties\":{\"key\":{\"pattern\":\"^[A-Za-z0-9._-]{1,64}$\",\"type\":\"string\"},\"path\":{\"pattern\":\"^.{1,255}$\",\"type\":\"string\"}},\"required\":[\"key\",\"path\"],\"type\":\"object\"}},\"required\":[],\"type\":\"object\"},\"models\":{\"properties\":{\"idPrefix\":{\"pattern\":\"^[a-z]{1,16}-$\",\"type\":\"string\"},\"prices\":{\"items\":{\"properties\":{\"alias\":{\"pattern\":\"^[a-z]{1,24}$\",\"type\":\"string\"},\"cacheRead\":{\"minimum\":0,\"type\":\"number\"},\"cacheWrite\":{\"minimum\":0,\"type\":\"number\"},\"ids\":{\"items\":{\"pattern\":\"^[a-z0-9][a-z0-9.-]{0,63}$\",\"type\":\"string\"},\"type\":\"array\"},\"input\":{\"minimum\":0,\"type\":\"number\"},\"longCacheRead\":{\"minimum\":0,\"type\":\"number\"},\"longCacheWrite\":{\"minimum\":0,\"type\":\"number\"},\"longFrom\":{\"minimum\":1,\"type\":\"integer\"},\"longInput\":{\"minimum\":0,\"type\":\"number\"},\"longOutput\":{\"minimum\":0,\"type\":\"number\"},\"output\":{\"minimum\":0,\"type\":\"number\"}},\"required\":[\"cacheRead\",\"cacheWrite\",\"ids\",\"input\",\"output\"],\"type\":\"object\"},\"type\":\"array\"},\"pricesReadOn\":{\"pattern\":\"^.{1,32}$\",\"type\":\"string\"}},\"required\":[],\"type\":\"object\"},\"name\":{\"pattern\":\"^\\\\S.{0,63}$\",\"type\":\"string\"},\"persist\":{\"items\":{\"type\":\"string\"},\"type\":\"array\"},\"rules\":{\"items\":{\"pattern\":\"^[a-z0-9][a-z0-9-]*$\",\"type\":\"string\"},\"type\":\"array\"},\"serverTools\":{\"items\":{\"type\":\"string\"},\"type\":\"array\"},\"sessions\":{\"properties\":{\"pattern\":{\"pattern\":\"\\\\{session\\\\}\",\"type\":\"string\"},\"root\":{\"pattern\":\"^~/(?!/)(?!.*(^|/)\\\\.{1,2}(/|$))[^\\\\x00-\\\\x1f]+$\",\"type\":\"string\"}},\"required\":[\"pattern\",\"root\"],\"type\":\"object\"},\"turnEnd\":{\"items\":{\"type\":\"string\"},\"type\":\"array\"}},\"required\":[\"command\",\"id\",\"install\",\"name\"],\"type\":\"object\"}"
