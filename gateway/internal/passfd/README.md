# passfd

Hands a stream to the process at the other end of a Unix socket, with its descriptor. `av-proxy` gives its requests to
`av-injector` this way, and a keeper the connections of a Mac to `av-line`.

`New` and `Channel.Open` are for the sender, `Receive` for the receiver. The sender keeps its copy until the receiver has answered,
since macOS loses a socket that is closed on its way. After a message that breaks the form, the channel is not used any more.

```sh
cd gateway && GOWORK=off go test ./internal/passfd ./internal/proxy
```
