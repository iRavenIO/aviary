# Adding an agent

This is what a new agent needs, and what is still written for one agent or provider. The
command line takes the agent's name from its definition file, so `aviary <agent> run` works
for any definition the app ships.

## What a new agent needs

1. **A definition file**, `apps/Aviary/Resources/agents/<id>.json`. The id is lower case letters,
   digits and hyphens, and is the file name. The keys and their forms are in
   `schemas/agent-definition-v1.schema.json`; an unknown key is refused. The rules between keys are
   in `daemon/aviaryd/Images/AgentDefinition.swift`. Use `claude-code.json` as the model. The
   command line finds the agent by this file alone (`cli/aviary/AgentForm.swift`).
2. **How to start it** (the adapter arguments), in the definition's `launch` block:
   `argv` is the command, `skipPermissionsArgs` are added when `run.agent.skipPermissions` is
   true, `rootEnv` is set for the agent. `RunCoordinator.configureRun` joins
   them (`daemon/aviaryd/Runs/RunCoordinator.swift`). `headless` says how the agent takes a task
   with nobody there (`aviary <agent> run --task`): `argv` is the program and its
   arguments without the task, `result` names the form of its output (`claude-code-json` or
   `codex-events`, read by `daemon/aviaryd/Runs/HeadlessResult.swift`), and the optional
   `skipPermissionsArgs` take the place of the ones above. `refusesWithoutAnswer` is true only when
   the program refuses a tool call that nobody can allow; check it in a VM. Without it a task that
   asks for permission starts with a warning, and not at all when the policy bars Allow all.
   The task goes in through `promptArgs`.
   Without `headless` the agent runs only with a terminal. A new output form needs code.
3. **Its install steps**: the `install` block (`script`, `version`, `verify`). The script lives
   in the image build (`imagebuilder/templates`).
4. **Its sign-in ways**: the `credentials` block names each slot with its `hosts`, and under
   it one choice per way to sign in: `id`, `title`, the environment variable that carries
   the placeholder, the header, the format, the `setup` (`paste`, or `hostCommand` with an
   argv and a `tokenPrefix`; only a command of `SignInAllowed.allowedHostCommands` is taken) and
   a `hint`. A way that links to a sign-in of the Mac has the fixed hosts,
   header and format of `SignInAllowed`; a way with `hostFile` may give the VM a placeholder
   file (`signInFile`). The daemon reads the block
   (`daemon/aviaryd/Images/AgentDefinitionSignIn.swift`), stores each way in the slot
   `<slot>-<way id>`, picks the run's way (`daemon/aviaryd/Runs/RunSignIn.swift`) and builds
   the placeholder in `RunGateways.prepare` (`LiveRunParts.swift`). The app and
   `aviary sign-in` list the ways from the daemon, so a new way needs no change there. A way
   whose secret would have to live in the VM cannot be added.
5. **Its network rules**: the `rules` block lists rule ids. A rule id needs a rule behind it
   in `apps/Aviary/Resources/built-in-rules/rules.json` and, when the rule checks a
   request schema, a schema file in `apps/Aviary/Resources/rules/`.
6. **The decoder of its model provider**, in `gateway/internal/`. The gateway picks it by the schema of
   the request (`gateway/internal/proxy/decoders.go`); the definition's `decoder` key names it. The
   decoder turns the provider's requests and answers into `event` records of the wire
   (`gateway/internal/wire/event.go`).
7. **The trace contract**: the events the decoder writes must follow `docs/trace-contract.md`,
   sections 5 and 6 (the keys of each kind, captured requests and answers).
8. **Where its sessions are**: the `sessions` block. `root` is the folder below the agent's home, and
   `pattern` is the path of one session's file below it, with `{session}` where the session's id
   stands. The other placeholders are `{folder}`, `{digits:<n>}` and `{stamp}`
   (`shared/AviaryKit/Sources/AviaryKit/Models/AgentSessionPattern.swift`). `codex.json` shows a pattern with dates.
   Without the block Aviary cannot tell which session a run used, so it cannot resume one.
9. **Its files, hooks and turn end**, each only when the agent has them. `files` says where the copy of
   the shared memory, a subagent, a skill and the MCP servers go; a part that is missing is a file
   the run does not get. `hooks` names the agent's moments and tools in its own words, and its hooks
   file when it has one (`daemon/aviaryd/Images/AgentDefinitionFiles.swift`). `turnEnd` says what
   ends a turn. `controls` says what a person can change in a live run on a cluster and what is typed for it;
   it needs `hooks.payload.mode` for the mode. `launch.environment` sets variables in every run; the person's own win.
10. **Its context block** (`context`, `daemon/aviaryd/Images/AgentDefinitionContext.swift`).
   Each key is optional; the app shows only what the agent offers.
   - `windows`, `sizeArgs`, `sizeRange`, `compactCommand`, `clearCommand`, `mcpArgs`:
     the daemon writes them.
   - `managedSettings`: the root-owned file the daemon writes for each run. It must start
     with `/etc/` and end with `.json`. The daemon renders it in
     `daemon/aviaryd/Runs/ManagedRunSettings.swift`; that file knows the key names of
     Claude Code's managed settings, so an agent with another format needs a second renderer.
   - `hookSets`: the names of the hook sets the agent has. Each needs a file
     `apps/Aviary/Resources/hook-sets/<agent id>/<set>.json` with the agent's own hook
     settings. `run.agent.hookSet` switches one on.
   - `files`: the files of the agent a person may read in a running VM. Each entry has an
     `id`, a `title`, a `base` (`home` or `workspace`), a `path` under that base and
     `folder: true` for a folder. No client ever sends a path.
11. **Its guide**: the optional key `guidePath` says where Aviary writes the guide, a short note
   on where the agent runs, filled in per run (`daemon/aviaryd/Runs/AgentGuide.swift`). An
   absolute path (`/etc/claude-code/CLAUDE.md`) is a root-owned file; a path that starts with
   `~/` (`~/.codex/AGENTS.md`) is a read-only file in the agent's home. The path is at most 255
   bytes and has no `..` part. Use the file the agent reads as its global instructions. An agent
   without `guidePath` gets no guide. The guide only goes to Aviary's own image.
12. **Tests**: a definition that decodes (`daemon/aviaryd/Images/Tests`), a decoder test in Go,
   and a command line test with a second definition in a temporary folder
   (`cli/aviary/Tests/AviaryCLITests/AgentFormTests.swift` shows how).

## A model gateway

An agent can use a model gateway (`run.agent.modelGateway.address`) when its definition has a way to sign in for one: a choice with
`setup.paste` and `modelGateway`. The address reaches the agent in one of two ways:

- `"modelGateway": {"variable": "<NAME>"}` puts it into that variable.
- `{gateway}` in the `launchArgs` of the choice becomes the address.

The agent must then speak the API of its provider to that address. Without such a choice a run with an address is refused.

## Not yet modular

These parts still name an agent or a model provider in code. A new agent can need a change in each.

- **A decoder for each model provider**: `gateway/internal/` has one for the Anthropic and one for the OpenAI
  request form, listed in `gateway/internal/proxy/decoders.go`. An agent that speaks another form needs its own.
- **Managed settings**: `daemon/aviaryd/Runs/ManagedRunSettings.swift` writes the form of Claude Code only.
- **The result of a task**: `daemon/aviaryd/Runs/HeadlessResult.swift` reads two forms of output.
- **The commands after an agent's name**: `AgentForm.commands` holds `run` only.
- **The permission setting** `run.agent.skipPermissions`: the app offers `ask` and `skip`. No agent has an adapter
  for `acceptEdits`.
- **The default agent** when none is named: `AgentCatalog.defaultAgent` (`cli/aviary/AgentForm.swift`).
- **The lists used without the definitions folder**: `AgentCatalog.fallbackIDs`.
