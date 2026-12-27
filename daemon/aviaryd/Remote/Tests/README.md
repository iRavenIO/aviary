# Remote tests

The tests of [`AviaryRemote`](../README.md). `RemoteConnectionTests.swift` plays the helper over a socket pair and says
what a hostile or broken one could say. One test starts the real `av-remote` under its sandbox profile; it runs when
`AV_REMOTE` names a build of the helper.

```sh
AV_REMOTE=$PWD/.build/go/av-remote swift test --filter AviaryRemoteTests
```
