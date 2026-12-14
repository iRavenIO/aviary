# Spike SK-2: the pull-through registry cache on the Mac

Date: 14 December 2026. Result: the design works. A second pull of `python:3.12` made no
upstream blob or manifest fetch, only one tag check.

## Helper choice

A small Go helper, `av-registry`, in the gateway module. It uses the standard library only; no
new Go module is needed.

- Command: `gateway/cmd/av-registry/main.go`.
- Package: `gateway/internal/regcache` (`names.go`, `upstream.go`, `cache.go`, `handler.go`,
  `regcache_test.go`). K2 renames it to `gw:registry` and adds the fuzz target.
- Listens on plain HTTP on a literal loopback IP only (`-listen 127.0.0.1:0` by default). Any
  other address, including `localhost` and `0.0.0.0`, exits with status 2.
- Serves `GET /v2/`, `GET` and `HEAD` of `/v2/<name>/manifests/<tag|digest>` and
  `/v2/<name>/blobs/<digest>`. Every other method answers 405.
- `GET /_aviary/stats` (loopback peers only) returns the upstream counters.
- One JSON log line per request: method, path, status, result (`hit`, `miss`, `stale`,
  `refused`), upstream requests made for it, time.

## Folder layout (under `<data root>/registry-cache/` in K3)

```
blobs/sha256/<hex>              blob bytes
manifests/sha256/<hex>          manifest bytes
manifests/sha256/<hex>.type     its media type
tags/<repo>/_tags/<tag>         "sha256:<hex>" the tag pointed to when last seen
tmp/                            partial downloads (emptied at start)
```

The last-used time is the file mtime, touched on every hit. K3 evicts by oldest mtime.

Deviation from the brief: tags live in `tags/<repo>/_tags/<tag>`, not
`manifests/<repo>/tags/<tag>`. With the brief's layout, repository `a` with tag `x` and
repository `a/tags/x` collide, and so do a repository `sha256/<hex>` and a manifest file.
`_tags` cannot collide because a name component must start with `[a-z0-9]`.

## Input checks

Before any path is built or any upstream request is made:

- Name: the OCI grammar, at most 255 characters. A one-word name gets `library/`. The grammar
  makes `.`, `..` and empty components impossible.
- Tag: `[A-Za-z0-9_][A-Za-z0-9._-]{0,127}`. Digest: `sha256:` and 64 lowercase hex digits.
- A request path with escaped characters (`%2F`, `%2E`) is refused with 400.

## How a digest is verified

A blob or manifest is written to a temporary file in `tmp/` while it is hashed. Only when the
length matches the announced `Content-Length` and the SHA-256 equals the requested digest is
the file renamed into place. Otherwise the temporary file is deleted and the client gets 502.
A manifest fetched by tag is stored under the digest of its bytes; a `Docker-Content-Digest`
header that disagrees is refused. Manifests are capped at 4 MiB and must have one of the four
OCI or Docker v2 manifest media types. Blobs are capped by `-max-blob-bytes` (default 10 GiB;
K2 sets 8 GiB).

Concurrent requests for one missing blob share one download. The download is detached from
the first client, so its hang-up does not fail the others.

## Auth flow

1. Send the request to `https://registry-1.docker.io` with a cached token if one exists.
2. On 401, parse `WWW-Authenticate: Bearer realm=...,service=...,scope=...`. The realm must
   equal `https://auth.docker.io/token` exactly; otherwise 502 and the realm is not contacted.
3. `GET <realm>?service=<service>&scope=repository:<repo>:pull` with no credentials. The cache
   always asks for `pull` on the requested repository, whatever scope the challenge named.
4. Retry once with `Authorization: Bearer <token>`. Tokens are cached per scope until
   `expires_in` minus 15 seconds.
5. Redirects are followed by hand, at most 5. A blob redirect (Docker Hub sends 307 to a
   Cloudflare host under `docker.com`) is followed only to an `https` host under `docker.com`
   or `docker.io` on port 443, and never carries the `Authorization` header. K2 replaces this
   host check with the run's allow list.

## Tag revalidation

Each tag request sends one `HEAD` upstream. If the digest it names is cached, the cache serves
it and updates the tag file. If not, it fetches the manifest. If upstream fails (network error
or non-200 other than 404), the cache serves the last digest seen for the tag. A 404 is passed
on. Requests by digest never go upstream once cached.

## Numbers (real pull, 14 December 2026)

`skopeo copy --src-tls-verify=false --override-arch arm64 --override-os linux
docker://127.0.0.1:<port>/library/python:3.12 dir:/tmp/sk2-pull-N`, empty auth file.

| | Time | Upstream requests | Blob GETs | Manifest GETs | Tag HEADs | Token fetches |
|---|---|---|---|---|---|---|
| Pull 1 | 25 s | 21 | 8 | 2 | 1 | 1 |
| Pull 2 | 1 s | 1 | 0 | 0 | 1 | 0 |

The counts after pull 2 are the differences from pull 1. All 8 blobs of pull 1 were
redirected and fetched without the token. The cache held 407 MB in 13 files (8 blobs, 2
manifests, 2 type files, 1 tag). The image is about 1 GB unpacked; its compressed layers are
the 407 MB that a pull moves.

Not exercised: a pull from inside a VM through the gateway (step 2 of the plan). That needs
K1 and the gateway forward below. The pull ran from the Mac with skopeo.

## Proposed VM path

The VM reaches the cache by a reserved name, `registry.aviary.internal`, that the gateway
forwards to the helper's loopback port. This works the same way as `policy.LoopbackName`
(`mac.aviary.internal`, `gateway/internal/policy/policy.go:45`): no rule ever matches the
name, and only the forward path allows it. The image's
`/etc/containers/registries.conf.d/50-aviary-mirror.conf` names
`registry.aviary.internal:<port>` as an insecure mirror for `docker.io` (plain HTTP is fine
because the hop is VM to gateway inside the Mac, and every blob is verified by digest).

Security point: the cache fetches upstream from the Mac, not from the VM, so it bypasses the
run's network policy. The daemon must offer the mirror only to runs whose policy allows the
registry hosts (`registry-1.docker.io`, `auth.docker.io` and the blob host), and K3 must raise
an access request for a new registry host as stage C does. A run in blocked mode must not get
the forward.

## Points for K2

- A blob cached from one repository is served for any repository that asks for that digest.
  With anonymous Docker Hub pulls all content is public, so this leaks nothing; with private
  registries or credentials it would, and K2 must key access by repository.
- Waiting clients get the first byte only after the whole blob is verified. A large layer
  makes the client wait; podman's default timeouts were not a problem in this run.
- The client's `Accept` header is ignored: upstream is always asked for all four manifest
  types. Old clients that cannot read an index were not tested.
- Unit tests and mutation checks: `go test -race ./internal/regcache/... ./cmd/av-registry/...`.
  Removing each guard (realm check, digest check, redirect host check, token stripping, name
  grammar, read-only methods) makes its negative test fail. The truncation test still passes
  without the length check, because the HTTP client already reports the short body.
