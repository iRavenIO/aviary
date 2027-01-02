# Aviary command reference

This file is made by `make cli-reference` from the help of the `aviary` command (`aviary reference`). Do not edit it by hand. `aviary <command> --help` prints the same text for one command.

## aviary

```text
OVERVIEW: The Aviary command. Start a run with `aviary <agent> run`, for example `aviary
claude-code run` or `aviary codex run`; `aviary run` uses the default agent.

Start a run: aviary <agent> run [options] -- [agent arguments]
For example: aviary claude-code run, or aviary codex run
Codex signs in with an API key or with the ChatGPT sign-in on this Mac.
The older form, aviary run [--agent <agent>], does the same with the default agent.
Add --plain to any command for plain output: no colour, no motion and no form with arrow keys.
NO_COLOR, AVIARY_PLAIN=1, TERM=dumb and a pipe do the same.
Aviary is licensed under the Apache License 2.0 (Apache-2.0).

USAGE: aviary <subcommand>

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.

SUBCOMMANDS:
  config                  Show, validate, edit and locate the configuration files.
  image                   Show, build and list the project's images, read their build logs and make
                          golden images.
  shims                   Install, check or remove the command shims and the shell startup block.
  run                     Start a run in the background; with -i, attach the terminal.
  ps                      List the active runs.
  stop                    Stop a run.
  keep-running            Keep a live run up until you stop it, or end that.
  attach                  Attach this terminal to a running run.
  credential              Store, list and remove the credentials the gateway adds to requests.
  review                  Open the Review window of a run, or list the runs with changes.
  settings                List a run's settings, and save or remove a setting for its project.
  context                 Show how full a run's context is, its parts and its MCP servers.
  sign-in                 List the ways to sign in to an agent, and store the secret of one.
  reference               Print the reference of every command, or of one, as Markdown.
  activity                List the events of all runs, newest first.
  network                 List the hosts the runs of all agents reached.
  mcp                     List the MCP servers of this Mac and the project, and set how a run uses
                          them.
  memory                  Show agent memory, link projects to a shared notebook, and review
                          proposals.
  access                  List the open access requests of runs and answer them.
  completion              Print or install the shell completion script for zsh, bash or fish.
  containers              List the containers of a run, or print a container's log.
  ssh-proxy               Connect standard input and output to the SSH gate of a run.
  ssh-config              Print the SSH configuration block for a run.
  desktop                 Let Claude Desktop reach your Aviary Desktop run over SSH.
  log                     Work with the local log.
  verify                  Check the local log of a run, or of every run, or an export file.

  See 'aviary help <subcommand>' for detailed help.
```

## aviary config

```text
OVERVIEW: Show, validate, edit and locate the configuration files.

USAGE: aviary config <subcommand>

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.

SUBCOMMANDS:
  show                    Print the project's file, or the effective configuration for the current
                          folder.
  validate                Validate a file, or every file under ~/.aviary, and print diagnostics. A
                          Policy file is checked as a policy.
  edit                    Open the project's (or the named) file in $EDITOR, validating on exit.
  path                    Print the project's configuration file path.
  policy                  Show the policy in force: its source, path, id, version and SHA-384.
  server                  Show the server in force and where its address comes from.
  keys                    List every key of class policy or preference: default, allowed values,
                          list rule and where its value comes from.

  See 'aviary help config <subcommand>' for detailed help.
```

## aviary config show

```text
OVERVIEW: Print the project's file, or the effective configuration for the current folder.

USAGE: aviary config show [--agent <id>] [--effective] [--origins]

OPTIONS:
  -a, --agent <id>        The agent whose configuration is shown: claude-code or codex. Default:
                          claude-code.
  --effective             Print the effective configuration for the current folder, all levels
                          merged. Default: off, the project's file is printed.
  --origins               Print the level each key comes from. Implies --effective. Default: off.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary config validate

```text
OVERVIEW: Validate a file, or every file under ~/.aviary, and print diagnostics. A Policy file is
checked as a policy.

USAGE: aviary config validate [<file>]

ARGUMENTS:
  <file>                  The file to validate. Default: every configuration file under ~/.aviary.

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary config edit

```text
OVERVIEW: Open the project's (or the named) file in $EDITOR, validating on exit.

USAGE: aviary config edit [--global] [--agent <id>]

OPTIONS:
  --global                Edit the Global file instead of the project's. Default: off.
  --agent <id>            Edit the file of this agent. Not available in this version. Default: none.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary config path

```text
OVERVIEW: Print the project's configuration file path.

USAGE: aviary config path

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary config policy

```text
OVERVIEW: Show the policy in force: its source, path, id, version and SHA-384.

USAGE: aviary config policy

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary config server

```text
OVERVIEW: Show the server in force and where its address comes from.

USAGE: aviary config server

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary config keys

```text
OVERVIEW: List every key of class policy or preference: default, allowed values, list rule and
where its value comes from.

USAGE: aviary config keys [--json] [--built-in]

OPTIONS:
  --json                  Print the keys as JSON. Default: off, a table by group is printed.
  --built-in              Print the built-in lists (protected patterns, excluded files, VM-local
                          folders, blocked countries) instead of the keys. Default: off.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary image

```text
OVERVIEW: Show, build and list the project's images, read their build logs and make golden images.

USAGE: aviary image <subcommand>

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.

SUBCOMMANDS:
  status                  Print the project's image status, current version and digest.
  build                   Start a build of the project's image and follow its log.
  logs                    Print or follow a build log.
  list                    List base images and the project's image versions.
  resume                  Resume a build that is paused because the log could not be written.
  golden                  Make, list, tag and delete golden images: images you prepare by hand.

  See 'aviary help image <subcommand>' for detailed help.
```

## aviary image status

```text
OVERVIEW: Print the project's image status, current version and digest.

USAGE: aviary image status [--agent <id>]

OPTIONS:
  -a, --agent <id>        The agent whose image is shown: claude-code or codex. Default:
                          claude-code. (default: claude-code)
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary image build

```text
OVERVIEW: Start a build of the project's image and follow its log.

USAGE: aviary image build [--agent <id>]

OPTIONS:
  -a, --agent <id>        The agent whose image is built: claude-code or codex. Default:
                          claude-code. (default: claude-code)
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary image logs

```text
OVERVIEW: Print or follow a build log.

USAGE: aviary image logs [<build>] [--follow]

ARGUMENTS:
  <build>                 The id of the build. Default: the latest build of the project's image.

OPTIONS:
  -f, --follow            Follow the log until the build ends. Default: off, the log so far is
                          printed.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary image list

```text
OVERVIEW: List base images and the project's image versions.

USAGE: aviary image list

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary image resume

```text
OVERVIEW: Resume a build that is paused because the log could not be written.

USAGE: aviary image resume

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary image golden

```text
OVERVIEW: Make, list, tag and delete golden images: images you prepare by hand.

new and edit open a root shell in a VM with a copy of the project. Install what the agent needs,
then leave the shell. Aviary then asks whether to create the golden image; --yes creates it without
asking. The project copy is never part of the image.

USAGE: aviary image golden <subcommand>

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.

SUBCOMMANDS:
  new                     Open a session from the base image and create a new golden image.
  edit                    Open a session from a golden image and create its next version.
  list                    List the golden images of the project.
  tag                     Rename the tag of a golden image's series, or remove it.
  delete                  Delete one golden image version.

  See 'aviary help image golden <subcommand>' for detailed help.
```

## aviary image golden new

```text
OVERVIEW: Open a session from the base image and create a new golden image.

USAGE: aviary image golden new [--agent <id>] [--tag <tag>] [--yes]

OPTIONS:
  -a, --agent <id>        The agent the golden image is for. (default: claude-code)
  --tag <tag>             The tag of the new series: a to z, 0 to 9, '.', '_' or '-', at most 32.
  -y, --yes               Create the image without asking.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary image golden edit

```text
OVERVIEW: Open a session from a golden image and create its next version.

USAGE: aviary image golden edit <tag-or-id> [--agent <id>] [--yes]

ARGUMENTS:
  <tag-or-id>             The golden image to start from: its id, or a tag for the newest version
                          with that tag.

OPTIONS:
  -a, --agent <id>        The agent the golden image is for. (default: claude-code)
  -y, --yes               Create the image without asking.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary image golden list

```text
OVERVIEW: List the golden images of the project.

USAGE: aviary image golden list [--agent <id>] [--all]

OPTIONS:
  -a, --agent <id>        Only the golden images of this agent. Default: every agent.
  --all                   List the golden images of every project.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary image golden tag

```text
OVERVIEW: Rename the tag of a golden image's series, or remove it.

USAGE: aviary image golden tag <id> [<new-tag>] [--remove]

ARGUMENTS:
  <id>                    The id of a golden image of the series.
  <new-tag>               The new tag of the series.

OPTIONS:
  --remove                Remove the tag of the series.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary image golden delete

```text
OVERVIEW: Delete one golden image version.

USAGE: aviary image golden delete <id> [--yes]

ARGUMENTS:
  <id>                    The id of the golden image.

OPTIONS:
  -y, --yes               Delete without asking.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary shims

```text
OVERVIEW: Install, check or remove the command shims and the shell startup block.

USAGE: aviary shims <subcommand>

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.

SUBCOMMANDS:
  install                 Show the exact changes; with --yes, write them.
  check                   Ask a login shell what it finds for each agent command, such as claude.
  remove                  Remove the block from the startup files and delete the shims.

  See 'aviary help shims <subcommand>' for detailed help.
```

## aviary shims install

```text
OVERVIEW: Show the exact changes; with --yes, write them.

USAGE: aviary shims install [--shell <shell>] [--command <path>] [--yes]

OPTIONS:
  --shell <shell>         The shell: zsh, bash or fish. Default: the one $SHELL names.
  --command <path>        The path of the aviary command the shims run. Default: this command.
  --yes                   Write the changes. Default: off, only the plan is shown.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary shims check

```text
OVERVIEW: Ask a login shell what it finds for each agent command, such as claude.

USAGE: aviary shims check [--shell-path <path>]

OPTIONS:
  --shell-path <path>     The path of the shell program to ask. Default: $SHELL.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary shims remove

```text
OVERVIEW: Remove the block from the startup files and delete the shims.

USAGE: aviary shims remove [--shell <shell>] [--yes]

OPTIONS:
  --shell <shell>         Only this shell's file: zsh, bash or fish. Default: all three.
  --yes                   Do the removal. Default: off, only say what would happen.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary run

```text
OVERVIEW: Start a run in the background; with -i, attach the terminal.

By default the run goes on in the background: the command prints the run id and `aviary attach
<id>`, then exits 0. Use -i to attach the terminal as the run starts.
When the base image is missing or out of date, for example after an update of Aviary, the run first
waits for a new one. That takes 10 to 40 minutes, or longer on a slow network.
--prompt must be the last flag. It takes all the words after it, joins them with spaces and gives
them to the agent as its last argument. It cannot be used with agent arguments after `--`.
--task runs one task with nobody there: the command waits for its end and prints the result. Every
access request of such a run is denied at once. To a file or a pipe, text and patch are written as
the program made them, control characters included.

The exit status of --task is the program's own, or:
  1    the program called its result an error, or its result is not known
  64   the command is not valid
  69   there is no room for the run, or its image cannot be built
  70   the run failed or was interrupted, no sign-in, or the output is not whole
  75   the Aviary daemon stopped, started again or does not answer; try again
  78   the configuration does not allow the run
  122  a ceiling of cost of the model gateway ended the run
  123  the run reached its limit of model calls (run.maxModelCalls)
  124  the run reached its time limit (run.maxMinutes)
  130  the run was stopped, or Control-C here; 143 for SIGTERM

`aviary run export <run> -o <file>` writes a run's local log to a file.

USAGE: aviary run [<options>] -- [<agent-arguments> ...] <subcommand>

ARGUMENTS:
  <agent-arguments>       The agent's own arguments, after `--`. Default: none.

OPTIONS:
  -a, --agent <id>        The agent to run, by its id. `aviary <agent> run` names it first.
                          (default: claude-code)
  -P, --profile <name>    The security profile: strict, open-network, direct or full-access.
                          Default: from the configuration files.
  --fs <mode>             The file system mode: isolated (default) works on a copy you review;
                          direct shares the project folder itself. Default: from the configuration
                          files.
  --user <user>           The user the agent runs as in the VM. Not in this version.
  -n, --net <mode>        The network mode: allowlist, open or blocked. Default: from the
                          configuration files.
  -A, --allow <host>      A host the run may reach, as host or host:port. Repeat it for more hosts.
                          Default: the hosts of the configuration files.
  -D, --deny <host-pattern>
                          A blocked domain, as a host pattern such as example.com or *.example.com.
                          Repeat it for more. It is added to the blocked domains of the
                          configuration files. A domain rule does not stop a request to the address
                          itself; use --block for that. Default: the blocked domains of the
                          configuration files.
  -b, --block <address>   A blocked IPv4 or IPv6 address or CIDR range, such as 203.0.113.7 or
                          2001:db8::/32. Repeat it for more, at most 256. It is added to the
                          blocked addresses of the configuration files. It only blocks; it never
                          opens a private address. Default: the blocked addresses of the
                          configuration files.
  -C, --block-country <code>
                          A blocked country, as an ISO 3166 two-letter code such as KP. Repeat it
                          for more. Given once or more, it replaces the configured list for this
                          run. none alone blocks no country for this run. The country is that of
                          the server that answered, from a table updated monthly. Default: the
                          configured list, else KP.
  -B, --bypass <host-pattern>
                          A host whose TLS the proxy does not open, as a host pattern. Port 443
                          only. Only metadata is recorded (name, address, bytes, time) and nothing
                          is injected. --deny and the firewall win over it. Repeat it for more. It
                          is added to the bypass hosts of the configuration files. Default: the
                          bypass hosts of the configuration files.
  --apply <mode>          How changes reach the Mac: manual or automatic. Only manual in this
                          version. Default: manual.
  -V, --vm <name>         The VM profile, by name, such as small, standard or large. Default: from
                          the configuration files.
  -c, --cpus <count>      The number of CPUs of the VM, a whole number from 1 to 256. It overrides
                          the VM profile. Default: the VM profile's number.
  -m, --memory <size>     The memory of the VM, a whole number and MB or GB, such as 8GB or "512
                          MB". It overrides the VM profile. Default: the VM profile's memory.
  -v, --volume <path>     A further Mac folder to show in the VM at the same path, read-only. A
                          relative path starts at the current folder; ~ is your home folder. Repeat
                          it for more folders, at most 8. Given once or more, it replaces the
                          project's list for this run. Default: the folders of the configuration
                          files.
  -p, --port <[macPort:]guestPort>
                          Forward a TCP port of the VM to localhost of the Mac (127.0.0.1 and ::1
                          only), as guestPort or macPort:guestPort, such as 3000 or 8080:3000. A
                          bare guestPort uses the same Mac port. The Mac port must be 1024 or
                          above. Repeat it for more, at most 16. Given once or more, it replaces
                          the project's list for this run. Nothing of a forwarded connection is
                          recorded or inspected, and every process on the Mac can reach the port.
                          Default: the ports of the configuration files.
  -M, --model <name>      The agent's model, for this run only: no file is changed. Letters, digits
                          and . - _ [ ], at most 64 characters. Default: from the configuration
                          files, else the agent's own.
  -e, --effort <level>    The agent's effort level, for this run only: no file is changed. One of
                          the agent's levels, such as low, medium or high. Default: from the
                          configuration files, else the agent's own.
  --mcp-allow <name>      An MCP server of the project's .mcp.json that the agent may load, for
                          this run only. Repeat it for more, at most 32. A name is 1 to 64 letters,
                          digits, - and _. Given once or more, it replaces the configured list for
                          this run, and the agent loads no other MCP server. none alone loads no
                          MCP server. Default: the configured run.agent.mcp.allow, else the agent
                          loads what it has.
  --sign-in <way>         The way to sign in for this run. See `aviary sign-in`.
  --image <version>       The image version to use. Not in this version.
  --image-tag <tag>       Start from the newest golden image with this tag for the project and
                          agent. The run fails when none has it. See `aviary image golden`.
                          Default: the golden image chosen for the project, else the newest, else
                          the project image.
  --wait-image            Wait while the image is built, instead of failing. Default: off, so a
                          missing image fails the start.
  --no-banner             Do not print the banner. Default: the banner is printed.
  --no-saved-state        Do not restore the agent's saved state, and do not save it when the run
                          ends. Default: the state is restored and saved.
  --browser-scope <scope> Where the browser's sign-ins stay: run, project or all. Default: project.
  -i, --interactive       Attach this terminal as the run starts. Default: at a terminal the run
                          goes on in the background; from a script or a pipe it is attached.
  --keep-running          Keep the run up until you stop it or quit Aviary: it comes back when
                          Aviary starts again. Not with agent arguments after --. Default: from the
                          configuration files.
  --restart <rule>        When a kept run comes back: after-restart, always or never. Needs
                          --keep-running or run.keepRunning. Default: from the configuration files.
  --task <text>           Do one task with nobody there, wait for its end and print the result. `-`
                          reads the text from standard input. Not with --prompt, -i, --keep-running
                          or --restart. Default: none.
  --output <form>         What --task prints: text (the last message), patch (the changed files as
                          a unified diff) or json. Default: text.
  --no-paste-files        Send pasted file paths as text: do not copy the files into the run.
        A paste that is only paths of readable files on the Mac (not hidden, not under ~/Library,
        not a link) copies those files into the run's inbox and sends their paths in the VM. This
        option, or AVIARY_NO_PASTE_FILES=1, turns that off. Default: pasted files are copied.
  --prompt <words>        The first prompt. Must be the last option; takes all the words after it.
                          It has no short name. Default: none.
  --version               Show the version.
  -h, --help              Show help information.

SUBCOMMANDS:
  export                  Write a run's local log to a new file.

  See 'aviary help run <subcommand>' for detailed help.
```

## aviary run export

```text
OVERVIEW: Write a run's local log to a new file.

Checks the run first and refuses a run with a fault; --force writes it anyway and puts the faults
in the file's header. The file holds the header, the records as stored, the public keys, the run's
seals and its installation log entries; `aviary verify --file` checks it with no daemon. --format
otel or ocsf writes one projection row per record instead, as JSON lines. An existing file is never
replaced. The command prints the key ids the file names; compare them with `aviary log keys`. Each
export is noted in the installation log.

USAGE: aviary run export <run> --output <path> [--format <format>] [--force]

ARGUMENTS:
  <run>                   The id of the run.

OPTIONS:
  -o, --output <path>     The new file to write.
  --format <format>       canonical (default, verifiable), otel or ocsf. (values: canonical, otel,
                          ocsf; default: canonical)
  --force                 Write a run that has a fault; the header names the faults.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary ps

```text
OVERVIEW: List the active runs.

USAGE: aviary ps [--json]

OPTIONS:
  --json                  Print JSON in place of the table.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary stop

```text
OVERVIEW: Stop a run.

USAGE: aviary stop <run>

ARGUMENTS:
  <run>                   The id of the run, as `aviary ps` shows it.

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary keep-running

```text
OVERVIEW: Keep a live run up until you stop it, or end that.

A kept run stays up while Aviary is open, also with its windows closed. After you quit Aviary or
restart the Mac it comes back when Aviary starts again, and goes on with the conversation. It does
not go to standby, so it keeps using memory. "aviary stop <run>" ends it for good, also while it
waits to come back.
It waits while less than 5 GB of disk is free. A start that fails is tried 5 times. After 5 runs in
a row that each lived less than 10 minutes it stays ended. It does not come back if it was started
with arguments for the agent or with several folders, if the project folder was replaced, or if the
settings were opened in a way Aviary cannot hold back. Access given for the session is asked again.

USAGE: aviary keep-running <run> [<on|off>] [--restart <rule>]

ARGUMENTS:
  <run>                   The id of the run, as `aviary ps` shows it.
  <on|off>                on or off. Default: on. (values: on, off; default: on)

OPTIONS:
  --restart <rule>        When the run comes back: after-restart, always (also when the agent ends
                          or the VM crashes) or never. Default: the run's own rule.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary attach

```text
OVERVIEW: Attach this terminal to a running run.

USAGE: aviary attach <run> [--no-paste-files]

ARGUMENTS:
  <run>                   The id of the run, as `aviary ps` shows it.

OPTIONS:
  --no-paste-files        Send pasted file paths as text: do not copy the files into the run.
        A paste that is only paths of readable files on the Mac (not hidden, not under ~/Library,
        not a link) copies those files into the run's inbox and sends their paths in the VM. This
        option, or AVIARY_NO_PASTE_FILES=1, turns that off. Default: pasted files are copied.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary credential

```text
OVERVIEW: Store, list and remove the credentials the gateway adds to requests.

A credential is a secret kept in the Keychain. The agent never sees it: it sees a placeholder, and
the gateway swaps in the secret for the hosts you name.

"set" reads the secret from a prompt that does not echo, or from standard input when it is not a
terminal. It never takes the secret from an argument, a file path or the environment.

USAGE: aviary credential <subcommand>

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.

SUBCOMMANDS:
  set                     Store or replace the secret of a credential slot.
  list                    List the credential slots. A secret is never shown.
  remove                  Remove a credential slot and its secret.

  See 'aviary help credential <subcommand>' for detailed help.
```

## aviary credential set

```text
OVERVIEW: Store or replace the secret of a credential slot.

The secret is read from a prompt with no echo, or from one line of standard input when it is not a
terminal. Examples:

  printf '%s\n' "$KEY" | aviary credential set anthropic \
    --header x-api-key --host api.anthropic.com

  printf '%s\n' "$KEY" | aviary credential set openai \
    --header Authorization --format 'Bearer {secret}' --host api.openai.com

A key of your own, which a run gets as a placeholder in a variable:

  printf '%s\n' "$TOKEN" | aviary credential set github \
    --variable GITHUB_TOKEN --host github.com --host api.github.com

USAGE: aviary credential set <slot> [--label <text>] [--kind <kind>] [--header <name>] [--format <text>] [--host <host> ...] [--placeholder-prefix <text>] [--variable <name>] [--project <id> ...]

ARGUMENTS:
  <slot>                  The slot name: lowercase letters, digits and hyphens.

OPTIONS:
  --label <text>          A name to show for the slot. Default: the slot name.
  --kind <kind>           How the secret reaches a request: header or basic. Default: header.
                          (values: header, basic; default: header)
  --header <name>         The header that carries the secret, such as x-api-key. Needed for kind
                          header. Default: none.
  --format <text>         The header value, with {secret} where the secret goes. Kind header only.
                          Default: the secret alone.
  --host <host>           A host the secret may be sent to. Repeat the option for more hosts.
                          Default: none.
  --placeholder-prefix <text>
                          The text the placeholder starts with. Default: avx_ph_.
  --variable <name>       For a key of your own: the variable of a run that holds the placeholder,
                          such as GITHUB_TOKEN. Without --header the key goes where an API token
                          and Git over HTTPS expect it. Default: none.
  --project <id>          A project that may use the key, by its id. Repeat the option for more.
                          Default: every project.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary credential list

```text
OVERVIEW: List the credential slots. A secret is never shown.

USAGE: aviary credential list [--json]

OPTIONS:
  --json                  Print the slots as JSON. Default: a table.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary credential remove

```text
OVERVIEW: Remove a credential slot and its secret.

At a terminal the command asks first, and No is the default. Without a terminal it removes nothing
unless --yes is given.

USAGE: aviary credential remove <slot> [--yes]

ARGUMENTS:
  <slot>                  The slot name to remove.

OPTIONS:
  --yes                   Remove without asking. Needed when this is not a terminal.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary review

```text
OVERVIEW: Open the Review window of a run, or list the runs with changes.

USAGE: aviary review [<run>] [--list] [--take-mac <path>]

ARGUMENTS:
  <run>                   The id of the run, as `aviary ps` shows it.

OPTIONS:
  --list                  List the finished runs that have changes, newest first.
  --take-mac <path>       Take the Mac's version of one file that changed on both sides.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary settings

```text
OVERVIEW: List a run's settings, and save or remove a setting for its project.

Each row shows the key, the value the run started with, the level it came from (Default, Global,
Agent, Project or This run) and whether it can be saved for the project. A saved setting is written
to the project's file and holds from the next start or Resume, not for the running run.
A key can be written with or without "run.", such as vm.cpus or run.vm.cpus.

USAGE: aviary settings <subcommand>

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.

SUBCOMMANDS:
  list (default)          List a run's settings: key, value, level and whether it can be saved.
  set                     Save a setting in the run's project file. It holds from the next start.
  unset                   Remove a setting from the run's project file. It holds from the next
                          start.

  See 'aviary help settings <subcommand>' for detailed help.
```

## aviary settings list

```text
OVERVIEW: List a run's settings: key, value, level and whether it can be saved.

USAGE: aviary settings list <run> [--json]

ARGUMENTS:
  <run>                   The id of the run.

OPTIONS:
  --json                  Print the rows as JSON, with the project file's values too. Default: a
                          table.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary settings set

```text
OVERVIEW: Save a setting in the run's project file. It holds from the next start.

A list key takes one or more values; any other key takes one value. A relative folder of
run.filesystem.volumes starts at the current folder. The keys and what they accept: run.agent.model
(a model name), run.agent.effort (an effort level), run.vm.profile (a profile name), run.vm.cpus (a
number), run.vm.memory (a size), run.network.mode (Allow list, or Open, with a block list),
run.network.deny (blocked domains), run.network.blockAddresses (blocked addresses and CIDR ranges,
at most 256), run.network.blockCountries (ISO 3166 two-letter codes, at most 250),
run.network.tlsPassthrough (bypass hosts), run.filesystem.volumes (folders, at most 8),
run.filesystem.syncFromMac (true or false), run.ports (guestPort or macPort:guestPort, Mac port
1024 or above, at most 16), run.agent.mcp.allow (MCP server names of the project's .mcp.json, at
most 32), run.agent.signIn (a sign-in way of the agent, see `aviary sign-in`), run.agent.hookSet
(none, or a hook set of the agent's definition), run.agent.subagents (true or false),
run.agent.fold (off, rules or model), run.context.sift (off, cap or smart), run.keepRunning (true
or false), run.restart (after-restart, always, never). For run.network.blockCountries the value
none alone saves an empty list, so no country is blocked for the project and the default KP is
lifted; for run.agent.mcp.allow it saves an empty list, so the agent loads no MCP server. unset
removes the key, so the default applies again. `aviary settings list` shows what each key accepts.
The daemon checks the key and the values before it changes the file, and its refusal is shown as it
is.

USAGE: aviary settings set <run> <key> [<value> ...]

ARGUMENTS:
  <run>                   The id of the run.
  <key>                   The key, such as vm.cpus, agent.model or filesystem.volumes. `aviary
                          settings list` shows which keys can be saved.
  <value>                 The value. A list key takes one or more values. Left out at a terminal, a
                          key with a fixed list of values asks which.

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary settings unset

```text
OVERVIEW: Remove a setting from the run's project file. It holds from the next start.

USAGE: aviary settings unset <run> <key>

ARGUMENTS:
  <run>                   The id of the run.
  <key>                   The key, such as vm.cpus. The level below the project applies again.

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary context

```text
OVERVIEW: Show how full a run's context is, its parts and its MCP servers.

The tokens are those of the newest main request the agent sent through the gateway. The full mark
is the model's window (for an older run, its recorded compaction size). The parts are measured in
bytes, so their tokens are estimates. Nothing is changed by this command.

"aviary context <run> files" lists the files the agent's definition names as its context: for each
entry its id, title and state (ok, not there, refused or failed), and for an entry that is ok one
line per file with its number, name and size. "aviary context <run> show <entry> [<number>]" prints
the start of one of these files (number 0 when left out), at most 256 KiB. When the file is longer,
standard error says how much is shown. Control characters other than newline and tab are shown as
U+FFFD. The run must be running. With --json the answer is an object.

"aviary context <run> export" prints the same figures as JSON to standard output, or with -o to a
new file. An existing file is never replaced.

USAGE: aviary context <run> [<action>] [<entry [number]> ...] [--output <path>] [--json]

ARGUMENTS:
  <run>                   The id of the run.
  <action>                export: print the run's use figures as JSON. Default: none, the context
                          of the run is shown. (values: export, files, show)
  <entry [number]>        With show: the id of the entry, then the number of the file in the entry
                          (default 0), both as aviary context <run> files lists them.

OPTIONS:
  -o, --output <path>     With export: write the figures to this new file instead of standard
                          output. An existing file is not replaced.
  --json                  Print the result as JSON with stable keys. Default: plain text.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary sign-in

```text
OVERVIEW: List the ways to sign in to an agent, and store the secret of one.

Without --way at a terminal, the command lists the ways and asks which one to set up. When the way
has a command that gets a token and you are at a terminal, the command runs in this terminal and
Aviary reads the token it prints and stores it. If no token is read, you paste it at a prompt that
does not echo, or pipe it in on standard input; a pasted token may start with an empty line or be
cut over lines. When the way links to a sign-in kept on this Mac, nothing is pasted: the daemon
reads that sign-in at each run start and keeps no copy, and macOS may ask once to let Aviary read
it. A run takes the way set with `aviary run --sign-in <way>`, else the one in the settings, else
the one that holds a secret.

USAGE: aviary sign-in [--agent <id>] [--way <id>] [--json]

OPTIONS:
  --agent <id>            The agent to sign in to, such as claude-code or codex. Default: at a
                          terminal, ask when there is more than one; else claude-code.
  --way <id>              The way to set up. Default: list the ways, and at a terminal ask which.
  --json                  Print the ways as JSON and do not ask anything. Default: a table.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary reference

```text
OVERVIEW: Print the reference of every command, or of one, as Markdown.

The reference holds each command's usage, its help and every option, the same text as --help. `make
cli-reference` writes it to docs/cli-reference.md.

USAGE: aviary reference [<command> ...]

ARGUMENTS:
  <command>               The command, such as run or config show. It prints that command and the
                          commands below it. Default: every command.

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary activity

```text
OVERVIEW: List the events of all runs, newest first.

USAGE: aviary activity [--agent <id>] [--project <id>] [--since <duration>] [--json] [--limit <n>] [--run <run>] [--follow]

OPTIONS:
  --agent <id>            Only the runs of this agent.
  --project <id>          Only the runs of this project.
  --since <duration>      Only events of this recent time: a number and m, h or d, as 1h, 24h or 7d.
  --json                  Print JSON in place of the table.
  --limit <n>             The most events to list, 1 to 500 (default 50).
  --run <run>             Only the events of this run, oldest first. With --follow --json: one JSON
                          line per event.
  --follow                With --run and --json: keep printing new events until the run has ended.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary network

```text
OVERVIEW: List the hosts the runs of all agents reached.

"network block" and "network unblock" change the project's block list (run.network.deny): hosts the
run may never reach, in either network mode. A change is saved for the project and holds from the
next start or Resume.

USAGE: aviary network [--agent <id>] [--project <id>] [--since <duration>] [--json] [--blocked] [--limit <n>] [--run <run>] [--follow] <subcommand>

OPTIONS:
  --agent <id>            Only the runs of this agent.
  --project <id>          Only the runs of this project.
  --since <duration>      Only events of this recent time: a number and m, h or d, as 1h, 24h or 7d.
  --json                  Print JSON in place of the table.
  --blocked               Only the hosts with at least one blocked request.
  --limit <n>             The most network events to read, 1 to 2000 (default 2000).
  --run <run>             With --follow, only the network events of this run.
  --follow                With --json and --run, print each network event as one JSON line, oldest
                          first, until the run has ended.
  --version               Show the version.
  -h, --help              Show help information.

SUBCOMMANDS:
  block                   Add a host to the project's block list. It holds from the next start.
  unblock                 Remove a host from the project's block list. It holds from the next start.

  See 'aviary help network <subcommand>' for detailed help.
```

## aviary network block

```text
OVERVIEW: Add a host to the project's block list. It holds from the next start.

USAGE: aviary network block <run> <host>

ARGUMENTS:
  <run>                   The id of the run.
  <host>                  The host to block, such as tracker.example or *.tracker.example.

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary network unblock

```text
OVERVIEW: Remove a host from the project's block list. It holds from the next start.

USAGE: aviary network unblock <run> <host>

ARGUMENTS:
  <run>                   The id of the run.
  <host>                  The host to take off the block list.

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary mcp

```text
OVERVIEW: List the MCP servers of this Mac and the project, and set how a run uses them.

Each server has a way into a run:
  off      the server stays on this Mac. The default.
  copy     the server's entry goes into the VM and the server runs there.
  connect  the agent in the VM reaches the server through Aviary's gateway. A server on this Mac's
loopback needs network mode agent-mcp.

USAGE: aviary mcp <subcommand>

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.

SUBCOMMANDS:
  list                    List the MCP servers and their ways. A secret is never shown.
  set                     Set the way of one MCP server: off, copy or connect.

  See 'aviary help mcp <subcommand>' for detailed help.
```

## aviary mcp list

```text
OVERVIEW: List the MCP servers and their ways. A secret is never shown.

By default the list is for the project of the current folder: its .mcp.json and its overrides
count. When no project is recorded for the folder, the list falls back to the servers of this Mac
and the Global ways.

USAGE: aviary mcp list [--global] [--json]

OPTIONS:
  --global                Only the servers of this Mac and the Global ways, without the project.
  --json                  Print the servers and notes as JSON. Default: a table.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary mcp set

```text
OVERVIEW: Set the way of one MCP server: off, copy or connect.

The way is written at the Global level, for every project, unless --project is given; then it is
written for the project of the current folder only. It holds from the next run. Examples:

  aviary mcp set github --way connect
  aviary mcp set docs --way off --project

USAGE: aviary mcp set <name> --way <way> [--project]

ARGUMENTS:
  <name>                  The server's name, as aviary mcp list shows it.

OPTIONS:
  --way <way>             off, copy or connect. (values: off, copy, connect)
  --project               Write the way for the project of the current folder only. Default: Global.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary memory

```text
OVERVIEW: Show agent memory, link projects to a shared notebook, and review proposals.

A link gives its projects and agents one shared notebook: each of their runs gets a read-only copy
at start. Nothing enters the notebook until you accept a proposal with aviary memory accept.

USAGE: aviary memory <subcommand>

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.

SUBCOMMANDS:
  list                    List the memory files of each agent, and the links.
  show                    Print one memory file of an agent, or one file of a shared notebook.
  link                    Make a link between agents and projects, or change its members.
  unlink                  Remove a link and its shared notebook. Each project keeps its own memory.
  proposals               List the changes runs offer to a shared notebook, with their exact text.
  accept                  Accept a proposal: its text is written to the shared notebook.
  refuse                  Refuse a proposal: the shared notebook stays as it is.
  undo                    Take back an accept or a refusal: the proposal is open again.

  See 'aviary help memory <subcommand>' for detailed help.
```

## aviary memory list

```text
OVERVIEW: List the memory files of each agent, and the links.

By default the list is for the project of the current folder. When no project is recorded for the
folder, it falls back to every project.

USAGE: aviary memory list [--all] [--json]

OPTIONS:
  --all                   Every project, not only the project of the current folder.
  --json                  Print the rows, links and notes as JSON. Default: tables.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary memory show

```text
OVERVIEW: Print one memory file of an agent, or one file of a shared notebook.

The text is printed as plain text, cut at 64 KiB. Examples:

  aviary memory show .claude/projects/-work/memory/MEMORY.md --agent claude-code
  aviary memory show notes.md --link mlink_01J...

USAGE: aviary memory show <path> [--agent <id>] [--link <id>]

ARGUMENTS:
  <path>                  The file's path, as aviary memory list shows it.

OPTIONS:
  --agent <id>            The agent, for a file of the current project.
  --link <id>             The link, for a file of its shared notebook.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary memory link

```text
OVERVIEW: Make a link between agents and projects, or change its members.

A member is <agent>@<folder> for one agent of a project, or <folder> for every agent of the
project, also agents that have not run there yet. A link needs at least two members. A link between
projects shares memory between them: name every project it joins once more with --confirm-project.
Examples:

  aviary memory link --member claude-code@. --member codex@.
  aviary memory link --member ~/web --member ~/api \
    --confirm-project ~/web --confirm-project ~/api

USAGE: aviary memory link [--member <member> ...] [--link <id>] [--confirm-project <folder> ...]

OPTIONS:
  --member <member>       <agent>@<folder> or <folder>. Give it once per member.
  --link <id>             Change the members of this link.
  --confirm-project <folder>
                          A project folder the link may share memory with. Needed for every project
                          of a link between projects.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary memory unlink

```text
OVERVIEW: Remove a link and its shared notebook. Each project keeps its own memory.

USAGE: aviary memory unlink <id>

ARGUMENTS:
  <id>                    The link, as aviary memory list shows it.

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary memory proposals

```text
OVERVIEW: List the changes runs offer to a shared notebook, with their exact text.

Each proposal shows its check code. Accept it with aviary memory accept <id> --check <code>: when
the proposal or the notebook changed since you saw it, the accept is refused.

USAGE: aviary memory proposals [--link <id>] [--all]

OPTIONS:
  --link <id>             Only the proposals of this link.
  --all                   Accepted and refused proposals too. Default: open ones only.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary memory accept

```text
OVERVIEW: Accept a proposal: its text is written to the shared notebook.

USAGE: aviary memory accept <id> --check <code> [--confirm-token-like]

ARGUMENTS:
  <id>                    The proposal, as aviary memory proposals shows it.

OPTIONS:
  --check <code>          The check code aviary memory proposals showed.
  --confirm-token-like    Accept a text that looks like it holds a token or key.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary memory refuse

```text
OVERVIEW: Refuse a proposal: the shared notebook stays as it is.

USAGE: aviary memory refuse <id>

ARGUMENTS:
  <id>                    The proposal, as aviary memory proposals shows it.

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary memory undo

```text
OVERVIEW: Take back an accept or a refusal: the proposal is open again.

USAGE: aviary memory undo <id>

ARGUMENTS:
  <id>                    The proposal, as aviary memory proposals --all shows it.

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary access

```text
OVERVIEW: List the open access requests of runs and answer them.

USAGE: aviary access <subcommand>

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.

SUBCOMMANDS:
  list                    List the open access requests.
  answer                  Answer one open access request.

  See 'aviary help access <subcommand>' for detailed help.
```

## aviary access list

```text
OVERVIEW: List the open access requests.

The text after the target is what the agent said it wants the access for. It is the agent's own
words: it never changes what is allowed. For an ssh request the target is your SSH key and the last
column is the server it signs in to.

USAGE: aviary access list [--run <run>]

OPTIONS:
  --run <run>             Only the requests of this run.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary access answer

```text
OVERVIEW: Answer one open access request.

deny: refuse it. once: allow it for this request only. session: allow it until the run stops.
project: allow it for this project from now on. An answer only ever adds a rule for exactly the
host, port or folder of the request. A root request asks to run one command as root in the run's
VM: once runs that command, session gives root until the run ends, and project is refused. An ssh
request asks to use your SSH key: once signs this one sign-in, session also signs later sign-ins to
the same server with this key until the run ends, and project is refused.

USAGE: aviary access answer <id> <answer> [--run <run>]

ARGUMENTS:
  <id>                    The request, as aviary access list shows it.
  <answer>                deny, once, session or project.

OPTIONS:
  --run <run>             The run of the request. Default: found from the open requests.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary completion

```text
OVERVIEW: Print or install the shell completion script for zsh, bash or fish.

aviary completion zsh prints the script. aviary completion install writes it to the completion
folder of Aviary's own folder and prints the one line to add to your shell's startup file. It never
changes a startup file.

USAGE: aviary completion <subcommand>

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.

SUBCOMMANDS:
  show (default)          Print the completion script of a shell.
  install                 Write the completion script and print the line for the startup file.

  See 'aviary help completion <subcommand>' for detailed help.
```

## aviary completion show

```text
OVERVIEW: Print the completion script of a shell.

USAGE: aviary completion show <shell>

ARGUMENTS:
  <shell>                 The shell: zsh, bash or fish. (values: zsh, bash, fish)

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary completion install

```text
OVERVIEW: Write the completion script and print the line for the startup file.

USAGE: aviary completion install [--shell <shell>]

OPTIONS:
  --shell <shell>         The shell: zsh, bash or fish. Default: the one $SHELL names.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary containers

```text
OVERVIEW: List the containers of a run, or print a container's log.

The run's VM has docker and docker compose (Podman, no root needed). The list is the last one the
VM sent. A run whose image is older than containers support has none.

USAGE: aviary containers <subcommand>

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.

SUBCOMMANDS:
  list (default)          List the containers of a run: name, id, image, state, ports and project.
  logs                    Print the log of a container of a run.

  See 'aviary help containers <subcommand>' for detailed help.
```

## aviary containers list

```text
OVERVIEW: List the containers of a run: name, id, image, state, ports and project.

USAGE: aviary containers list <run> [--json]

ARGUMENTS:
  <run>                   The id of the run.

OPTIONS:
  --json                  Print JSON in place of the table.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary containers logs

```text
OVERVIEW: Print the log of a container of a run.

The daemon keeps the newest 256 KiB of a container's log. With --follow the log goes on printing
until the container is gone or you press Control-C.

USAGE: aviary containers logs <run> <name> [--follow]

ARGUMENTS:
  <run>                   The id of the run.
  <name>                  The container's name, or its id or the start of its id.

OPTIONS:
  --follow                Keep printing new log lines until the container is gone.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary ssh-proxy

```text
OVERVIEW: Connect standard input and output to the SSH gate of a run.

This is the ProxyCommand that `aviary ssh-config` prints. It copies bytes in both ways and prints
nothing else on standard output. The run must be started with SSH. The word `desktop` in place of a
run id connects to your Desktop run, which Aviary starts when none is running.
Exit status: 0 when the connection ended cleanly, 69 when the daemon or the gate is not available,
64 when the run id is not valid.

USAGE: aviary ssh-proxy <run>

ARGUMENTS:
  <run>                   The id of the run, as `aviary ps` shows it, or `desktop` for your Desktop
                          run.

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary ssh-config

```text
OVERVIEW: Print the SSH configuration block for a run.

Add the block to ~/.ssh/config, then use `ssh aviary-<run>`. The block names the person's Aviary
key and the ProxyCommand `aviary ssh-proxy <run>`. Host keys are not checked, on purpose: the
connection runs over a private channel to Aviary's own virtual machine, and each run makes a new
host key. The run must be started with SSH. `aviary ssh-config desktop` prints the block `Host
aviary` for Claude Desktop, which connects to your Desktop run.

USAGE: aviary ssh-config <run>

ARGUMENTS:
  <run>                   The id of the run, as `aviary ps` shows it, or `desktop` for your Desktop
                          run.

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary desktop

```text
OVERVIEW: Let Claude Desktop reach your Aviary Desktop run over SSH.

`enable` writes ~/.aviary/ssh/config and adds three marked lines at the top of ~/.ssh/config that
include it. `disable` removes those lines and that file, and nothing else. Nothing changes until
you run `enable`.

USAGE: aviary desktop <subcommand>

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.

SUBCOMMANDS:
  enable                  Add the host "aviary" to your SSH configuration.
  disable                 Remove the host "aviary" from your SSH configuration.
  status                  Say whether the host "aviary" is set up.

  See 'aviary help desktop <subcommand>' for detailed help.
```

## aviary desktop enable

```text
OVERVIEW: Add the host "aviary" to your SSH configuration.

USAGE: aviary desktop enable [--yes]

OPTIONS:
  --yes                   Do not ask. Needed when there is no terminal.
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary desktop disable

```text
OVERVIEW: Remove the host "aviary" from your SSH configuration.

USAGE: aviary desktop disable

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary desktop status

```text
OVERVIEW: Say whether the host "aviary" is set up.

USAGE: aviary desktop status

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary log

```text
OVERVIEW: Work with the local log.

USAGE: aviary log <subcommand>

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.

SUBCOMMANDS:
  reseal                  Seal every run and the installation log again with the present keys.
  keys                    Print the key ids of this Mac's present seal keys.

  See 'aviary help log <subcommand>' for detailed help.
```

## aviary log reseal

```text
OVERVIEW: Seal every run and the installation log again with the present keys.

Adds a new seal over the last record of every run and of the installation log. Earlier records and
seals are never changed.

USAGE: aviary log reseal

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary log keys

```text
OVERVIEW: Print the key ids of this Mac's present seal keys.

Prints the algorithm and key id of each seal key in this Mac's Keychain. Compare them with the key
ids an exported log names.

USAGE: aviary log keys

OPTIONS:
  --version               Show the version.
  -h, --help              Show help information.
```

## aviary verify

```text
OVERVIEW: Check the local log of a run, or of every run, or an export file.

Checks each record's hash, the links between records, the seals and the installation log. With a
run id it checks that run; with none, every run; with --file, an export file made by `aviary run
export`, with no daemon. A seal must carry both signatures (policy hybrid); --policy pq asks for
the ML-DSA-87 signature alone.

The check reaches up to the last seal still there. Someone who can write to this Mac's disk could
take seals away and write new records after the last one he leaves. Only an export that somebody
else holds shows that. A deleted run is named "deleted", never "ok" alone: nothing is known of what
was in it. "deleted, not proven" means that no seal reaches the entry that says so. That is normal
right after a deletion and for runs that the preview 0.5.4 deleted.

For a run with an unsealed-tail or a seal that could not be made, `aviary log reseal` makes a new
seal. It signs the records as they are, so look at those after the last seal first.

The verdict is the last line. Names from the log or the file stand in quotes: whoever wrote it
chose them.

The exit status is 0 when every run passes and 70 when a fault is found or the keys of a file are
the wrong ones. "deleted, not proven" ends with 65 for a file, because whoever has such a log can
forge it. It ends with 0 for this Mac's own log, where it is a warning: a deletion made a moment
ago looks the same until the next seal.

The keys that check a run come from this Mac's Keychain. A file names its own keys; the command
prints their ids, and you compare them with `aviary log keys`.

USAGE: aviary verify [<run>] [--policy <policy>] [--key <id> ...] [--file <path>]

ARGUMENTS:
  <run>                   The id of the run. Default: every run.

OPTIONS:
  --policy <policy>       The seal policy: hybrid (default) or pq. (default: hybrid)
  --key <id>              With --file: the key id you expect; repeat for each. The file must name
                          exactly these keys.
  --file <path>           Check this export file instead of the daemon's log. Needs no daemon.
  --version               Show the version.
  -h, --help              Show help information.
```
