# tools

Programs that developers run to make files which are then part of the source or of the app.
None of them ships in the app.

## What is here

| Path | Makes |
|---|---|
| [`geo/`](geo/README.md) | The offline map data of the Network tab, including the city file |
| [`schemagen/`](schemagen/README.md) | Swift types and checks from [`schemas/`](../schemas/README.md) |
| [`tokengen/`](tokengen/README.md) | The colour catalogue of the design system |

## How to use it

Run from the repository root:

```sh
make schemas                              # schemagen, check only
swift run aviary-tokengen --check         # tokengen, check only
make geo-data                             # downloads about 85 MB and builds the city file
```

## Depends on / used by

- `schemagen` and `tokengen` are executable targets of [`Package.swift`](../Package.swift).
- `geo` is Python and shell; `make geo-data` calls it.

## Rules here

- A generated file is changed by changing its source and running the tool, never by hand.
- Downloaded data is untrusted: `geo/fetch.sh` checks its hash before it opens it.

## Tests

```sh
make schemas
python3 -I tools/geo/test_build.py
```
