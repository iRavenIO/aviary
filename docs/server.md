# The server

Aviary can take a policy from a server you sign in to
([ADR 0015](adr/0015-policy-from-the-server.md)). This page says which server is used and how an
administrator sets it for a Mac.

## Which server is in force

Aviary reads the first of these that names one:

| Order | Where | Who writes it | Keys |
|---|---|---|---|
| 1 | `/Library/Application Support/Aviary/managed.yaml` | An administrator | `server.address`, `server.clientId`, `server.signInRequired` |
| 2 | `~/.aviary-preview/config.yaml` | You | `server.address`, `server.clientId` |
| 3 | Built into Aviary | | `https://aviary.iraven.io` with the client id of the app |

The server is an Odin server, the sign-in server of iRaven, that knows the app. aviary.iraven.io knows it
from version 0.14.2 on. Aviary works fully without an account.

The address and the client id always come from the same place. A managed address never goes with
your client id. No project file, run flag, environment variable or policy changes the server.

`aviary config server` shows the server in force and where it comes from.

## The administrator's file

```yaml
schema: 1
kind: Managed
server:
  address: https://aviary.example.com
  clientId: aviary-mac
  signInRequired: true
```

`address` is required. `clientId` (1 to 128 of `A-Z a-z 0-9 _ -`) and `signInRequired` are not.
No other key is allowed.

To place it, run these as an administrator in the folder that holds your `managed.yaml`:

```sh
sudo mkdir -p "/Library/Application Support/Aviary"
sudo install -o root -g wheel -m 644 managed.yaml "/Library/Application Support/Aviary/managed.yaml"
sudo chown root:wheel "/Library/Application Support/Aviary"
sudo chmod 755 "/Library/Application Support/Aviary"
```

| The file | What Aviary does |
|---|---|
| Not there | Uses your setting, or the default |
| Not root's, writable by group or others, a link | Ignores it and gives a notice, in `aviary config server` and to the app |
| Root's, but not valid or not readable | Starts nothing new and says why |
| There, or its folder, but it cannot be examined | Starts nothing new and says why |

The same holds for the system `policy.yaml`. Keep the folder at mode 755 and the files at 644.

## How you sign in

The app shows two ways, each only when the server offers it: an address with a password, and Apple. It shows nothing
else that a server may offer, a company's own sign-in too.

"Create account" is there only when anybody may register at the server. With an invitation, open its
link in a browser, then sign in to the app.

## A required sign-in

With `signInRequired: true`, a new run, a resumed run and an image build are refused until you are
signed in to exactly that server. A run that is already going goes on.

After you sign in, the answer of the server decides:

| The server's answer | What holds |
|---|---|
| A document | That document |
| It has none (204, or 404 with the code `document_unknown`) | No rules of the server; you count as signed in |
| It has no documents (any other 404; a server older than Odin 0.6.0) | You are signed in. A document from before holds. Without one, nothing new starts, and the message says that the server needs Odin 0.6.0. Signing out helps, unless your administrator requires the account |
| Refused, a fault, no network, too large | You are signed in. A document from before holds. Without one, nothing new starts and the message names the reason |

One case differs. If the server last said it has none, "no network" and a fault change nothing, or a
Mac without a network could not work. "Refused", "too large" and "no documents" show that there is a
policy, that it is withheld, or that the server cannot say: nothing new starts until a document, or a
new "none", arrives.

A policy is at most 1 MiB.

## When the app asks

While you are signed in, the app asks the server for its policy at sign-in, at each start, every 15
minutes and after the Mac wakes. Settings, Account shows when it last asked, and "Check now" asks at
once. A document that did not change is not sent again. After a failed question it asks again after one
minute, then after twice as long, up to one hour. While a refused document is all there is, it asks
again in the same way, up to 15 minutes.

## If runs stop because the mark cannot be read

The daemon keeps the highest version of each policy it took in the Keychain. If that item cannot be
read, nothing new starts, and signing in again does not help. Remove it by hand:

```sh
security delete-generic-password -s com.iraven.aviary.server-policy -a mark
```

The command is for the folder `~/.aviary`. Every other Aviary folder, that of the installed app
(`~/.aviary-preview`) too, has its own item with a longer name; the refusal message gives the exact
command. This also forgets which versions were taken, so an older policy would be accepted again.

## What this does not stop

A required sign-in and a server's policy guard against mistakes, not against the person who owns
the Mac account:

- Any program signed by the same team as Aviary may call the daemon.
- The mark is in the login keychain. The person can delete it, put back an old copy, or write one
  that says the managed server is signed in and has no policy. Whether macOS lets the daemon read
  an item made by another program without asking was not tried.
- An older Aviary, or one the person builds, does not know `managed.yaml`.
- A policy has no greatest age. Whoever blocks the server keeps the old one in force.

Put the rules that must hold into the system
[`policy.yaml`](policy.md), which only an administrator can change.

## A change of the server

When the server in force changes, also between two starts of the daemon, Aviary forgets the old
server's policy at once and tells the app to sign you out. It still remembers the highest version of each
policy, so an older one is not taken later.
