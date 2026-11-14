# Spike 1: the network door

Throwaway code for the question in `docs/briefs/spike-1-network-door.md`. None of it is meant for the product. The result is in `docs/spikes/s1-network-door.md`.

## Parts

| Path | What it is |
|---|---|
| `launcher/main.swift` | Boots one Ubuntu VM with Virtualization.framework. Its only network device is one end of a `socketpair(AF_UNIX, SOCK_DGRAM)`. It starts the netstack, hands it the other end, timestamps the guest's console, and can kill the netstack when a marker line appears. |
| `netstack/main.go` | Serves the guest from gVisor's stack through gvisor-tap-vsock: DHCP, DNS forwarded to the Mac's resolver, outbound TCP and UDP relayed to the real network. It also serves zero bytes on `192.168.127.1:8080` inside the stack, to measure the stack without the internet. |
| `guest/s1-test.sh` | The checks, run once in the guest by cloud-init. Phase A expects a working network; phase B repeats the checks 15 seconds later. |
| `guest/s1-debug.sh` | Optional loop that checks the guest's system libraries against checksums every five seconds. |
| `fetch-image.sh` | Downloads the Ubuntu 24.04 arm64 cloud image, verifies the signed checksum file and converts the image to RAW. |
| `build.sh` | Builds both binaries into `build/` and signs the launcher ad hoc with the virtualization entitlement. |
| `run.sh` | One boot from a fresh clone of the base disk. |

## Needs

Apple silicon, Xcode's Swift, Go at `/opt/homebrew/bin/go`, `qemu-img`, `gpg`. No sudo, no change to the Mac's network settings.

## Run

    ./fetch-image.sh      # once; about 590 MB download, 2.4 GB on disk
    ./build.sh
    ./run.sh control      # the netstack stays up; phase B must pass
    ./run.sh kill         # the netstack is killed after phase A; phase B must fail
    ./run.sh prepare      # optional: make base-hvc0.raw, with the kernel console on hvc0

Everything outside the repository lives in `~/Library/Caches/aviary-spikes/s1/` (set `S1_CACHE` to move it): the downloaded image, the RAW base disks, a throwaway GPG keyring, and one folder per run under `runs/` with `console.log` and `netstack.log`. The run's disk clone is deleted when the run ends.

A full run takes about two and a half minutes and downloads the Ubuntu image three times to `/dev/null` in the guest as the internet throughput test.

## Settings

Environment variables for `run.sh`:

| Variable | Effect |
|---|---|
| `S1_BASE=base-hvc0.raw` | Boot from the prepared base disk, so kernel messages reach the log |
| `S1_DEBUG=1` | Start the library checksum loop in the guest |
| `S1_STACK_RUNS`, `S1_WAN_RUNS` | Number of throughput runs of each kind (default 3; 0 skips) |
| `S1_NO_POWEROFF=1` | Leave the guest up after the checks, until the timeout |
| `S1_TIMEOUT` | Seconds before the launcher stops the VM (default 900) |
| `S1_PCAP=1` | Write every frame to `frames.pcap` in the run folder. With the throughput tests this file grows to several GB |
| `S1_BALLOON=off`, `S1_DISK_CACHE`, `S1_DISK_SYNC` | Change the VM configuration away from spec 8.2 |
| `S1_SPEED_URL` | The file used for the internet throughput test |

## Things that cost time

- The guest's login prompt on `hvc0` hangs up every other writer on that console, so output written there stops when the prompt starts. `run.sh` masks `serial-getty@hvc0.service` in cloud-init's `bootcmd`.
- The launcher must close its own copy of the netstack's socket end after starting it. Otherwise the pair stays open when the netstack dies.
- The cloud image's kernel console is not `hvc0`, so kernel messages do not reach the log. `run.sh prepare` makes a base disk where they do.
- A clean `poweroff` on the first boot of the stock image did not finish while the network was up. On the prepared disk it takes about half a second.
- When the Mac is saturated by other work (load average above 40) the guest does not get far enough to print anything. Run on a quiet Mac.
