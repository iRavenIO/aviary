# images

The container images of a cluster: those of a run and those of the chart's
services. They are built for arm64.

## What is here

| File | What it does |
|---|---|
| [`CONTRACT.md`](CONTRACT.md) | What an image must and must not hold, version 1 |
| `check.py` | Reads an image as an OCI layout folder and lists what breaks the contract |
| `test_check.py` | Tests of the check, with small and hostile layouts made by the test |
| `prepare.py` | Writes the generated half of a build context from the pins and definitions of the repository |
| `base.Dockerfile` | The base image of a run |
| `services.Dockerfile` | Two images for the chart: `system` (operator, relay, core, check of the network) and `keeper` (keeper and the three helpers of the gateway) |
| `install-base.sh` | What the base image build runs as root |
| `agents.Dockerfile` | The agents layer over a base that is named by digest |
| `install-agents.sh` | What the agents layer build runs as root |
| `test_build.py` | Tests of `prepare.py`, the build files and their shell code |

## How to use it

```sh
python3 -I images/check.py path/to/oci-layout
python3 -I images/prepare.py --out .build/images/prep
python3 -I images/check.py --dockerfile images/services.Dockerfile
```

## The images of the services

The build context is the repository root. `--target system` or `--target keeper`, with
the Go and Ubuntu images pinned in the Dockerfiles (`--opt build-arg:GO_IMAGE=...@sha256:...` gives another), and `--opt build-arg:VERSION=<the tag without v>`. Only the step
that downloads the Go modules reaches the network; every later step has `--network=none`. The end images start from
nothing: no shell, a user that is not root, the licence in `/usr/share/licenses/aviary/`. Each program answers
`--version` with the version it was built with. `check.py --dockerfile` holds the file to these rules without a build.
Both ways of `check.py` (`--modules` for `base.Dockerfile`) refuse a Dockerfile that does not copy a module which a
`go.mod` replaces by a folder.

## The images were not built

No image was built, pulled or pushed with these files. On a machine with BuildKit, with both
images named by digest (`crane digest <name>` prints one):

```sh
python3 -I images/prepare.py --arch arm64 --out .build/images/prep \
  --image "$BASE_IMAGE" --image "$GO_IMAGE"
buildctl build --frontend dockerfile.v0 --local context=. --local dockerfile=images \
  --local prep=.build/images/prep --opt context:prep=local:prep \
  --opt filename=base.Dockerfile --opt platform=linux/arm64 \
  --opt build-arg:BASE_IMAGE="$BASE_IMAGE" --opt build-arg:GO_IMAGE="$GO_IMAGE" \
  --opt build-arg:VERSION=0.0.0 --opt build-arg:IMAGE_ID=try \
  --output type=oci,dest=.build/images/base,tar=false
python3 -I images/check.py .build/images/base
```

For a try, `--opt target=system` leaves the guest program out; check it with `--without-guest`
and add the program as a layer with `crane append`.

## Build from a tag

A build from a tag is not part of this repository. What such a build relies on in this folder: `prepare.py`,
`check.py --digest-out` (the digest of what was checked), `check.digest_of`, the three Dockerfiles and, for the chart,
[`scripts/chart-release.sh`](../scripts/README.md).

## Where the values come from

| Value | Read from |
|---|---|
| Node.js version, address and sum | `imagebuilder/templates/pins.json` |
| Package list, sudo front, download function, SSH settings | `imagebuilder/templates/base-user-data.tmpl`; the VM-only packages are left out |
| Ubuntu release | `imagebuilder/internal/fetch/source.go` |

The agents layer is one image with every agent that has a definition with a Linux guest, over the
base. `prepare.py --layer agents` reads `apps/Aviary/Resources/agents/*.json` and takes each
program's download from the pins; the version must be the one the definition asks. Build it with
`agents.Dockerfile`, `--opt build-arg:BASE_REF=<base>@sha256:...` and
`--opt label:com.iraven.aviary.image.agents=$(cat .build/images/prep/agents.label)`.

The definitions say nothing yet about settings files for a cluster: the image holds no agent
settings. The install script repeats the checks of the VM's install scripts; one install script is planned.

## amd64 is not built

Only arm64 is built. A missing amd64 pin stops no arm64 build.

The repository pins downloads for arm64 only. `prepare.py --arch amd64` stops and names the
missing file, `imagebuilder/templates/pins-amd64.json` (same shape as `pins.json`). If the pins
are put elsewhere, change `PINS` in
`prepare.py`.

## What is not reproducible

- Ubuntu packages are not pinned one by one; `apt` takes what the archive has that day. The
  image holds the list it got, in `/usr/share/aviary/packages.txt`.
- Two builds on different days can therefore differ. The guest program, Node.js and the two
  starting images are fixed.

## Tests

```sh
make test-build-files
```

## Depends on / used by

- Reads `imagebuilder/` and `guest/linux`; changes neither.
- `check.py` and `prepare.py` use Python's standard library only.
