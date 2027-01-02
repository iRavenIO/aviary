# Keys

Give a run a key of your own, such as a GitHub token, without the agent seeing it. Settings, tab Keys, adds, lists,
replaces and removes them. The command line does the same:

```sh
aviary credential set github --variable GITHUB_TOKEN --host github.com --host api.github.com
```

It asks for the key with a prompt that shows nothing. For Git over SSH, see [the SSH key](#the-ssh-key).

## What a run gets

The variable holds a placeholder. The gateway on the Mac puts the key into the request, over HTTPS, and only to the
hosts of the key. A placeholder on its way to another host is refused, and an answer that repeats the key is masked.

| Where | What works |
|---|---|
| A tool that reads the variable | `Authorization` with the value alone, after `Bearer` or `token`, or as the user or the password of a basic sign-in |
| Git over HTTPS | Clone, pull and push inside the run, also of a private repository. Aviary sets Git's credential helper for the hosts of the key. |
| A service with a header of its own | Name the header, such as `x-api-key`. Git does not use such a key. |

## Aviary asks first

The first request with a key waits until you answer. The window names the key, the server, and the method and path of
the request.

| Answer | What it gives |
|---|---|
| Allow for this session | Every request to this server with this key, until the run ends |
| Allow once | Only the requests that wait now |
| Always for this project | Every run of the project. Replacing or removing the key ends it. |
| Deny | The request fails, and the run does not ask again for this key and server |

- No answer in time is a no. A run with nobody at the terminal uses only the keys that are always allowed for its
  project.
- The run's record holds each question, each answer, and the first use of a key for each server. It names the key,
  never its value. The requests themselves are in the Network tab.
- A policy without `key` in `access.kinds` forbids these keys. One with only `once` in `access.answers` asks each time.
- The agent's own sign-in is not asked about, and neither is a credential without a variable that a rule of
  `run.network.allow` names.

## Rules

- The run may reach the hosts of its keys. A rule of `run.network.allow` for the same host keeps its methods and
  paths. A host that the policy does not allow gets no key, and the run says so.
- Only the projects you choose get the key. A project's own file can neither add a key nor a host for one.
- Two keys of one project share neither a variable nor a host.
- A variable that the run needs itself is refused: `PATH`, the variables of Git, SSH and the loader, and those of an
  agent's own sign-in.
- A key is never shown again. It is not in a log, an error or a record.
- A change holds from the next start. A run that holds a removed key keeps it until it ends.

## Limits

- The agent can do with the key what the hosts allow the key to do. Give it a token with few rights.
- It does not work for the password of a database, or for a service that signs each request, such as AWS.
- A host in `run.network.tlsPassthrough` gets no key, since its traffic passes unread.
- A run on a cluster gets no keys yet, but the SSH key: see below.

## The SSH key

Settings, tab Keys, first card: choose the private key that runs may use, once. It works after a restart of the Mac,
without `ssh-add`.

- The key stays in its file. A run asks for a signature, Aviary asks you, and macOS's own `ssh-agent` signs on the Mac.
- A passphrase is asked for once and kept in the Keychain.
- If the file is gone, holds another key or can be read by other users of the Mac, it signs nothing and the card says
  why.
- Without a chosen key, a run uses the keys that are loaded in the Mac's agent. A key on a hardware token works only
  this way.
- New Run tells you when the project has a remote over SSH and no key can be used.

### For a run on a cluster

Preview, with the command line. The key stays in the SSH agent of your Mac, and the cluster never has it.

```sh
aviary-run create --place place.json --sign-with ~/.ssh/id_ed25519.pub --line run.line --set 'run.network.allow=["github.com:22"]' -- ./work.sh
aviary-run line --place place.json run.line
```

- The second command answers for the run while it is open. Without it Git waits, and goes on when it is there again.
- Your Mac checks each request by itself: that it is for the key you chose, and for a commit, a tag or a connection whose server
  proved its key. Everything else gets no signature, whatever the cluster says.
- The name of a server is what the cluster says, unless it is in your `known_hosts` with this key. The question tells you which.
  A server that is there with another key gets no signature. When your list has the key under another name, the question warns you:
  the cluster could mean that other server.
- Which commit is signed cannot be seen: Git sends only its sum.
- `run.line` has the key of this connection. Remove it when the run is over.

## The sign-in of Claude Code or Codex on your Mac

On your Mac a run can use the sign-in that Claude Code or Codex has there: choose it in New Run. A run on a cluster can use it too
(preview, with the command line), and it stays on your Mac:

```sh
aviary-run create --place place.json --agent claude-code --prompt-file task.txt --line run.line --secret name=model,slot=anthropic,choice=claude-code-mac
aviary-run line --place place.json run.line
```

For Codex the last part is `slot=openai-chatgpt,choice=chatgpt-mac`.

- The run has a placeholder. Your Mac makes each call to the model itself, adds the sign-in, and streams the answer back.
- Your Mac sends only calls that the app knows for this agent: one host, its methods and its paths. It takes them from
  `/Applications/Aviary.app`; `--app` names another folder.
- The sign-in is read again for each call, so a renewed one is used. When it has run out, `aviary-run line` says so and the call waits
  up to five minutes: open the agent on your Mac once.
- While the second command does not run, calls wait. A call that was cut is made again by the agent, and both are paid and recorded.
- macOS can ask whether `security` may read the item of Claude Code in the Keychain.
