# relay

The one way from outside to a keeper or to the core. It passes bytes, holds no key and has no right in the cluster.
Used by [`aviary-relay`](../cmd/aviary-relay/README.md).

```
GET /runs/<status.namespace of the Run>     to keeper.<namespace>.svc:8443
GET /core                                   to core.aviary-system.svc:8443
Connection: Upgrade
Upgrade: aviary-session/1
```

After the answer `101` both directions are the client's own TLS 1.3 session with the other end. A person comes
through the proxy of the Kubernetes API:
`/api/v1/namespaces/aviary-system/services/relay:session/proxy/runs/<namespace>`.

## Rules here

- The relay cannot know who calls. The keeper and the core close to whoever has no key.
- Only names in the form of a run's namespace are taken, so it leads to no other service.
- It says the same for a run that never was and for one that does not answer.
- Only the API server comes here (`--client-range`); others get 403.
- There is a limit for all connections, one for each run and one for each client address. The address is the last one in
  `X-Forwarded-For`, which the API server adds. What stands before it is the word of the client.
- Both ends have 15 seconds to send their first bytes. A connection without any traffic for five minutes is cut off. A quiet
  session lives on by its ping each minute. A side that takes no bytes for two minutes is cut off too.

## Tests

```sh
cd go/operator && GOWORK=off go test -race ./relay
```

One test goes through the code with which the API server passes an upgrade on.

## Not finished

A session over the end of its token is tested in [`go/together`](../../together/README.md), for eleven minutes. It is not tested
whether one lives for hours through the proxy of a real cluster.
