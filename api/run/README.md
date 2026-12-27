# api/run

The run API, one directory for each major version of its form.

| Path | Content |
|---|---|
| [`v1/`](v1/README.md) | The first form, marked `v1alpha1`: calls, streams, examples and the check |

A change that keeps old clients working stays in `v1/`. While it is marked `v1alpha1`, other changes stay
there as well, and a client must expect them. After that mark is gone, a change that breaks a client needs a
new directory beside this one.

To check the files: `python3 api/run/v1/check.py`.

The programs in [`go/`](../../go/README.md) use it; it is a preview.
