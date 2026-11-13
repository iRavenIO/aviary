# ADR 0001: the product is named Aviary

Date: 13 November 2026. Status: accepted. Decided by: Kousha Ghodsizad.

## Context

The build specification names the product AgentBox (decision D1). Its mockups say AgentMicro, and the research proposal says Negahban. The owner rejected AgentBox and Negahban: the name has to fit the iRaven brand and sit beside the other products of the family (Muninn for memory, Huginn for the tenant model, SUSU for the assistant).

The specification says the name is one build setting, `PRODUCT_NAME`. In practice the old name is written into the daemon, the command, the configuration folder, the service identifier and the helper prefix, so it has to be settled before any code exists.

## Decision

The product is named **Aviary**. This replaces decision D1 of the specification.

Every identifier in the specification maps as follows:

| Specification | Aviary |
|---|---|
| AgentBox (product), `AgentBox.app` | Aviary, `Aviary.app` |
| `agentboxd` | `aviaryd` |
| `agentbox` (command and shim) | `aviary` |
| `~/.agentbox/` | `~/.aviary/` |
| `~/Library/Application Support/AgentBox` | `~/Library/Application Support/Aviary` |
| `com.agentbox.daemon`, log subsystem `com.agentbox` | `com.iraven.aviary.daemon`, `com.iraven.aviary` |
| Keychain service `com.agentbox.credential.<slot>` | `com.iraven.aviary.credential.<slot>` |
| `ab-netstack`, `ab-proxy`, `ab-injector`, `ab-egress`, `ab-registry`, `ab-diff` | `av-netstack`, `av-proxy`, `av-injector`, `av-egress`, `av-registry`, `av-diff` |
| `abx-imagebuilder` | `avx-imagebuilder` |
| `agentbox-guest`, `agentbox-session`, `agentbox-hook` | `aviary-guest`, `aviary-session`, `aviary-hook` |
| `AgentBoxKit`, `AgentBoxError`, `AgentBoxGuest.pkg` | `AviaryKit`, `AviaryError`, `AviaryGuest.pkg` |
| `/var/lib/agentbox/` (in the guest) | `/var/lib/aviary/` |

Any other occurrence of `agentbox` or `AgentBox` in the specification follows the same pattern.

## Consequences

- The specification PDF keeps the old name. Readers use this table; the PDF is not edited.
- The name has not yet been checked against existing tools, command names or trademarks. That check happens before anything is published. If `aviary` clashes as a command name, only the command and shim names change, by a new decision record.
