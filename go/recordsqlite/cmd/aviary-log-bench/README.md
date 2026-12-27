# aviary-log-bench

Measures how fast a disk takes an Aviary log: how many records a second, and what a heartbeat costs with and
without a seal. Use it on a volume before a log is put there.

```sh
cd go/recordsqlite
GOWORK=off go run ./cmd/aviary-log-bench -folder /var/lib/aviary -time 3s
```

It writes a log into a new folder inside the one you name, with keys that it makes and forgets, checks the log
and takes the folder away. It needs some hundred MB there while it runs.

One run on an Apple laptop, on its own disk:

| Measured | Result |
|---|---|
| 1 record in a transaction | 157 records a second, 6.4 ms a transaction |
| 100 records in a transaction | 8,266 records a second, 12 ms a transaction |
| A heartbeat with no seal | 8.6 ms |
| A heartbeat with a seal over 0; 300; 3,000; 30,000 records | 17; 38; 93; 617 ms |

A seal costs more the more records it has behind it, because all of them are read back and checked first.
Meanwhile no other record is written.

It ends with 0, with 1 when something failed, and with 2 for a wrong command line. `main_test.go` runs it for a
moment and looks that nothing stays behind.
