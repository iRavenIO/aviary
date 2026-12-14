# Spike SK-1: Podman and Compose in a run VM

Run on 14 December 2026 with the scenario `sk1-podman-spike` (bash agent, network Open, root
answered "session"), base image Ubuntu 24.04.5, kernel 6.8, arm64. The script took 81 s.

## Result

| Point | Finding |
| --- | --- |
| Packages | `podman 4.9.3+ds1-1ubuntu0.2`, `podman-docker`, `uidmap`, `slirp4netns 1.2.1`, `fuse-overlayfs 1.13`: about 0.5 GB on disk |
| Compose | Ubuntu package `docker-compose-v2 2.40.3` (noble-updates), plugin at `/usr/libexec/docker/cli-plugins/docker-compose`, about 0.4 GB. `docker compose version` works through `podman-docker`. No upstream file is needed. |
| subuid, subgid | Already present: `agent:100000:65536` in both files. |
| User systemd | No user session by default (`systemctl --user` fails). `sudo loginctl enable-linger agent` and `XDG_RUNTIME_DIR=/run/user/1000` make it work. |
| Socket | `systemctl --user enable --now podman.socket`; `DOCKER_HOST=unix:///run/user/1000/podman/podman.sock`; `_ping` answers OK. |
| Storage | `overlay`, rootless, netavark, cgroups v2, crun. |
| CA | Pulls work through the gateway's TLS inspection with the system store (`/etc/ssl/certs/ca-certificates.crt`, which holds `aviary-build-ca.crt`). No `/etc/containers/certs.d` file is needed. |
| Compose run | `nginx:alpine` (port 8080) and `redis:alpine` came up; `curl localhost:8080` answered 200; `down` removed both. |
| Memory | 488 MB used in the VM with both containers up; each container used 4 to 5 MB. |
| Registry hosts | `registry-1.docker.io` (200, 307, 401), `auth.docker.io`, `production.cloudfront.docker.com`. |

## For K1 (the image)

Install the five packages and `docker-compose-v2` in the base image, enable linger for `agent`,
set `XDG_RUNTIME_DIR` and `DOCKER_HOST` in the agent's environment, and enable `podman.socket`
for the user. The registry hosts above are what the network policy must allow when the network
is not Open (or what the Mac cache of SK-2 serves).
