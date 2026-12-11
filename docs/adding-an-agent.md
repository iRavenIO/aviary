# Adding an agent

This is what a new agent needs today, and what is still written for Claude Code only. The
command line takes the agent's name from its definition file, so `aviary <agent> run` works
for any definition the app ships. Everything below is checked against the files named.

## What a new agent needs

1. **A definition file**, `apps/Aviary/Resources/agents/<id>.json`. The id is lower case letters,
   digits and hyphens, and is the file name. The keys are the ones `AgentDefinition.knownKeys`
   lists (`daemon/aviaryd/Images/AgentDefinition.swift`); an unknown key is refused. Use
   `claude-code.json` as the model. The command line finds the agent by this file alone
   (`cli/aviary/AgentForm.swift`).
2. **How to start it** (the adapter arguments), in the definition's `launch` block:
   `argv` is the command, `skipPermissionsArgs` are added when `run.agent.skipPermissions` is
   true (amendment C18), `rootEnv` is set for the agent. `RunCoordinator.configureRun` joins
   them (`daemon/aviaryd/Runs/RunCoordinator.swift`).
3. **Its install steps**: the `install` block (`script`, `version`, `verify`). The script lives
   in the guest image build (`docs/installer-notes.md`).
4. **Its sign-in ways**: the `credentials` block names each slot with its `hosts`, and under
   it one choice per way to sign in: `id`, `title`, the environment variable that carries
   the placeholder, the header, the format, the `setup` (`paste`, or `hostCommand` with an
   argv and a `tokenPrefix`) and a `hint` (amendment C48). The daemon reads the block
   (`daemon/aviaryd/Images/AgentDefinitionSignIn.swift`), stores each way in the slot
   `<slot>-<way id>`, picks the run's way (`daemon/aviaryd/Runs/RunSignIn.swift`) and builds
   the placeholder in `RunGateways.prepare` (`LiveRunParts.swift`). The app and
   `aviary sign-in` list the ways from the daemon, so a new way needs no change there. A way
   whose secret would have to live in the VM cannot be added (rule MC-4).
5. **Its network rules**: the `rules` block lists rule ids. A rule id needs a rule behind it
   (`AgentRules.builtIn` in `daemon/aviaryd/Runs/RunParts.swift`) and, when the rule checks a
   request schema, a schema file in `apps/Aviary/Resources/rules/`.
6. **The decoder of its model provider**, in `gateway/internal/` (today `gateway/internal/anthropic`,
   started from `gateway/internal/proxy/tap.go`). The definition's `decoder` key names it. The
   decoder turns the provider's requests and answers into `event` records of the wire
   (`gateway/internal/wire/event.go`).
7. **The trace contract**: the events the decoder writes must follow `docs/trace-contract.md`,
   sections 5 and 6 (the keys of each kind, captured requests and answers).
8. **Hooks and turn end**, if the agent has them: the `hooks` and `turnEnd` keys of the
   definition.
9. **Its context block** (`context`, `daemon/aviaryd/Images/AgentDefinitionContext.swift`).
   Each key is optional; the app shows only what the agent offers.
   - `windows`, `sizeArgs`, `sizeRange`, `compactCommand`, `clearCommand`, `mcpArgs`:
     amendments C45 to C47.
   - `managedSettings`: the root-owned file the daemon writes for each run. It must start
     with `/etc/` and end with `.json` (amendment C49). The daemon renders it in
     `daemon/aviaryd/Runs/ManagedRunSettings.swift`; that file knows the key names of
     Claude Code's managed settings, so an agent with another format needs a second renderer.
   - `hookSets`: the names of the hook sets the agent has. Each needs a file
     `apps/Aviary/Resources/hook-sets/<agent id>/<set>.json` with the agent's own hook
     settings. `run.agent.hookSet` switches one on.
   - `files`: the files of the agent a person may read in a running VM. Each entry has an
     `id`, a `title`, a `base` (`home` or `workspace`), a `path` under that base and
     `folder: true` for a folder. No client ever sends a path.
10. **Its guide**: the optional key `guidePath` says where Aviary writes the guide, a short note
   on where the agent runs, filled in per run (`daemon/aviaryd/Runs/AgentGuide.swift`). An
   absolute path (`/etc/claude-code/CLAUDE.md`) is a root-owned file; a path that starts with
   `~/` (`~/.codex/AGENTS.md`) is a read-only file in the agent's home. The path is at most 255
   bytes and has no `..` part. Use the file the agent reads as its global instructions. An agent
   without `guidePath` gets no guide. The guide only goes to Aviary's own image.
11. **Tests**: a definition that decodes (`daemon/aviaryd/Images/Tests`), a decoder test in Go,
   and a command line test with a second definition in a temporary folder
   (`cli/aviary/Tests/AviaryCLITests/AgentFormTests.swift` shows how).

## Not yet modular

These parts still name Claude Code or Anthropic in code. A new agent needs a change in each.
They are not behind an interface yet.

- `AgentRules.builtIn(_:)`, `daemon/aviaryd/Runs/RunParts.swift`: knows only the rule id `anthropic-messages`.
- The decoder is chosen by the host `api.anthropic.com`, not by the definition's `decoder` key:
  `gateway/internal/proxy/tap.go`, `gateway/internal/anthropic/`.
- `BuiltInDefaults.builtInAgentIDs`, `daemon/aviaryd/Config/Defaults/BuiltInDefaults.swift`:
  a fixed list (`claude-code`, `codex`, `droid`) for the `agents` section of the defaults.
- The first version gate in the command line: `AgentOption.firstVersionAgent`
  (`cli/aviary/ConfigCommand.swift`) and the `--agent` option of `config` and `image`
  (`cli/aviary/ImageCommand.swift`, `ImageBuildCommand.swift`) accept only `claude-code`.
- The shell shims, `cli/aviary/Shims/ShimInstaller.swift`: only a `claude` shim, which runs
  `aviary run --agent claude-code`.
- The default agent of `aviary run`: `AgentCatalog.defaultAgent` (`cli/aviary/AgentForm.swift`).
- The commands after an agent name: `AgentForm.commands` holds `run` only.
- `AgentCatalog.fallbackIDs`: used when the command line cannot find the definitions folder.
- The install script of the guest image, `aviary-install-claude-code`, and the managed settings
  template named in `configFiles`.
- `apps/Aviary` shows the agent's name and colour from the definition, but the session
  settings panel and the permission setting (`run.agent.skipPermissions`) assume the
  `ask` and `skip` values of Claude Code; `acceptEdits` has no adapter.

Phase F of the premium plan removes the items above that name Claude Code or Anthropic. See
`docs/plans/premium-f-plan.md`, section 1.10. This list stays until that code is built.
