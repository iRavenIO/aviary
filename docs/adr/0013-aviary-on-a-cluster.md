# ADR 0013: Aviary on a Kubernetes cluster

Status: accepted. Built as a preview: it ran on one test cluster, and its container images are not published.

## Context

On a Mac the person who starts a run also owns the machine, so a policy and a log can only be
protected against mistakes, not against that person. A company needs a policy the person cannot
change and a log the person cannot rewrite. A Kubernetes cluster has the identities, the rights and
the network rules for that.

## Decision

- **Parts.** An operator, a core (policy, log, keys, API) and, for each run, one gateway pod and
  one agent pod. Operator and core live in `aviary-system`. The pods of runs live in run
  namespaces the operator owns.
- **Trust.** The gateway and the log are never in the agent's pod and never in a team's
  namespace. A team has no rights in the run namespaces. It reaches a run through the core, which
  asks the cluster whether the person may.
- **Kinds.** Group `aviary.iraven.io`, version `v1alpha1`: `Run` and `RunAccess` in a namespace,
  `ClusterPolicy` for the cluster. No other policy can loosen what a `ClusterPolicy` sets. Gateways, network rules and pods are not kinds.
- **Isolation.** Three named levels: `vm` (Kata Containers), `sandbox` (gVisor) and `container`
  (the cluster's default runtime). The default is `vm`. A level that is not available or not
  allowed refuses the run. Nothing lowers a level by itself. The level is in the run's log.
- **Network.** The agent pod can reach its own gateway pod and nothing else. A cluster whose
  network plugin does not enforce NetworkPolicy is refused at install.
- **Language.** Operator, core and gateway side are written in Go. Swift and Go check the same vectors.
- **Pods of its own.** A `Run` does not use the Agent Sandbox project.

## Consequences

- The Mac product does not change. Both share the gateway, the guest program, the record format
  and the policy document.
- A program in the agent pod that ignores the proxy is stopped by the cluster's rule, and Aviary
  does not see that attempt. On the Mac every attempt is recorded. The product must say so.
- An administrator of the cluster can still change everything. The log then shows it only where a
  seal, a receipt or an exported copy that somebody else holds disagrees.
