# provider

The [stand-in of the models](../README.md) as a program, for a test in which a client outside the gateway makes the calls of a run
with the sign-in of its own machine. No image and no release has it.

## How to use it

```sh
cd gateway && GOWORK=off go build -o /tmp/provider ./internal/standin/provider
echo made-up-sign-in > /tmp/accept.txt
/tmp/provider -listen 127.0.0.1:18443 -accept /tmp/accept.txt -certificate /tmp/provider.pem
```

It answers as a proxy for `CONNECT` does. A client finds it with `HTTPS_PROXY=http://127.0.0.1:18443` and, on Linux, trusts it with
`SSL_CERT_FILE=/tmp/provider.pem`.

## Rules here

- Each line of the file is one sign-in that is accepted: the token, or the token, a space and the account. The file is read at each
  call, so a test can renew a sign-in. A request with any key beside it is refused.
- The log has the host, the path and the kind of the answer, and never a header.

## Depends on / used by

- Uses [`internal/standin`](../README.md).
- Used by [`tests/cluster/mac-model.sh`](../../../../tests/cluster/README.md), which is also its test.
