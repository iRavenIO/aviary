# Resources

Files bundled into the Mac app: images and the definitions the daemon reads. The folder is a source
of the app target ([`project.yml`](../../../project.yml)).

## What is here

| Path | Content |
|---|---|
| `Assets.xcassets/` | App icon and menu bar icon, made by `scripts/make-app-icon.sh` |
| [`Brand/`](Brand/README.md) | The old raven picture, for the disk image only |
| [`agents/`](agents/README.md) | One definition per agent: Claude Code and Codex |
| [`built-in-rules/`](built-in-rules/README.md) | Network rule groups |
| [`rules/`](rules/README.md) | Request schemas of the model APIs |
| [`hook-sets/`](hook-sets/README.md) | Hook settings for an agent in a run |

`geocity.bin`, the city table of the network map, is not in git. `make geo-data` builds it here
(about 89 MB, DB-IP City Lite, CC BY 4.0). Without it the map shows countries.

## Rules here

The content of these files is part of what a run does. Change one together with its README and the
tests of the code that reads it.
