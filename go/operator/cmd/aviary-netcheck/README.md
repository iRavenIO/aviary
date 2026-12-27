# aviary-netcheck

Runs the [check of the network](../../netcheck/README.md).

```sh
aviary-netcheck listen          # the pod that is asked
aviary-netcheck check <host>    # the pod that asks
```

`check` ends with 0 when the rules hold, and otherwise with 1 and the reason.
