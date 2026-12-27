# aviary-relay

Serves the [relay](../../relay/README.md).

| Option | Usual |
|---|---|
| `--listen` | `:8080` |
| `--system-namespace` | `aviary-system` |
| `--connections` | 1000 at once |
| `--connections-each` | 64 at once for one run |
| `--connections-client` | 16 at once for one address of a client. People behind one address share it |
| `--client-range` | From where the proxy of the API server comes. Repeat it. Required |
