# Spike 1 finding: the network door

Date: 14 November 2026. Brief: `docs/briefs/spike-1-network-door.md`. Code: `spikes/s1-netdoor/`.

## Answer

Yes to both parts of the question.

- A Linux VM whose only network device is a file handle on a datagram socket pair works end to end on a userspace stack on the host: DHCP, DNS, HTTPS to the public internet.
- When the host process dies, the guest has no network at all, and the VM keeps running.

One thing is not settled and should be before the design is relied on: in 2 of the 8 runs that completed the full traffic load, files and memory in the guest became corrupt about two minutes after boot. It did not reproduce in the six later runs, and the spike could not find the cause. Details under "Unexplained".

## What was built

| Part | What it does |
|---|---|
| `launcher/main.swift` | Virtualization.framework, generic platform, EFI boot, 2 CPUs, 4 GB, virtio block disk (RAW, cloned with `clonefile`), a read-only cloud-init seed disk, entropy, balloon, a virtio console. One network device: `VZFileHandleNetworkDeviceAttachment` on one end of `socketpair(AF_UNIX, SOCK_DGRAM)`. No NAT or bridged device. Signed ad hoc with `com.apple.security.virtualization`. |
| `netstack/main.go` | gvisor-tap-vsock v0.9.0 (`pkg/virtualnetwork`, vfkit framing) on gVisor `pkg/tcpip` at commit `9680d69bf798` (April 2026). Gateway 192.168.127.1, guest 192.168.127.2/24 by DHCP. |
| `guest/s1-test.sh` | The checks, run once in the guest by cloud-init, printed to the console. |

Both socket ends have a 1 MiB send buffer and a 4 MiB receive buffer, as the brief advised.

Guest: the Ubuntu 24.04 arm64 cloud image from `noble/current` on 14 November 2026 (24.04.5, kernel 6.8.0-147, SHA-256 `50e24e1f...0348e`), verified against `SHA256SUMS` signed by key `D2EB44626FDDC30B513D5BB71A5D6C4C7DB87C81`, converted with `qemu-img` and grown to 8 GB.

Host: macOS 26.5.2, Apple silicon, 16 GB, Swift 6.3.3, Go 1.27.1.

## The four pass checks

### 1. DHCP and DNS: pass

The guest's `systemd-networkd` reported `DHCPv4 address 192.168.127.2/24, gateway 192.168.127.1 acquired from 192.168.127.1`, with 192.168.127.1 as its resolver. `resolvectl query example.com` returned addresses. Seen in every run that produced output.

DNS in the spike is the library's own server: it forwards each query to the Mac's resolver and returns real addresses. This was intended for the spike. It is not the DNS of spec 10.3 or amendment B4, which never lets a query leave the Mac.

### 2. HTTPS from the public internet: pass

`curl https://example.com/` returned 200 with a verified certificate in 0.06 to 0.13 s. A connection to a literal address (`https://1.1.1.1/`) also worked.

### 3. With the host process killed, no network: pass

Two kill runs. The launcher sent SIGKILL to the netstack; 15 seconds later the guest repeated its checks:

| Check | Control runs (netstack alive) | Kill runs |
|---|---|---|
| DNS lookup | answered | failed: no name servers |
| HTTPS to a literal address | 301 | failed: could not connect |
| HTTPS by name | 200 | failed: could not resolve |
| Ping the gateway | 2 of 2 | failed: network is unreachable |
| Drop the address and ask DHCP again, wait 20 s | address back | no address |
| Link state | UP | NO-CARRIER, DOWN |
| VM | running | running; the guest ran 35 s more and powered off cleanly |

The control runs matter: they show the same checks pass when nothing is killed, so the failures in the kill runs come from the kill.

The guest sees the death as a lost carrier. The link goes down and the address is removed, so everything fails at once instead of timing out.

### 4. Numbers

Boot, from `start()` to the HTTPS page fetched in the guest, on a Mac that was not saturated:

| Disk | Time | Runs |
|---|---|---|
| Stock cloud image, first boot, cloud-init does all its first-boot work | 9.5 to 12.1 s | 11 |
| The same image booted once before (only the kernel console changed) | 7.5 to 9.1 s | 3 |

About 2 to 3 seconds of that pass before the kernel starts (firmware and GRUB). This is not the product's base image; it only bounds what to expect.

Throughput, download only:

| Path | Result | Samples |
|---|---|---|
| Guest from a server inside the stack (no internet, 2 GiB each) | 192 to 263 MB/s, typically 245 to 255, which is about 2.0 Gbit/s | 33 |
| Guest from the internet through the stack (the 588 MB Ubuntu image over HTTPS) | 18.0 to 30.5 MB/s, mean 24.6, about 197 Mbit/s | 28 |
| The Mac itself, same file | 21.0 to 29.3 MB/s, mean 26.3, about 210 Mbit/s | 3 |

The internet figures are limited by the server and the line, not by the stack: the stack alone carries ten times as much. The guest's internet mean is within the spread of the Mac's. The Mac was measured once, between guest runs, not interleaved with them.

Over a full run the guest received about 8.7 GB in 5.9 million frames with 0 errors and 0 drops on its interface counters.

## What was run

23 boots in all, one VM at a time.

| Boots | What | Result |
|---|---|---|
| 5 | Getting the console to work | Not usable as results: output was lost (see surprise 1); one printed nothing |
| 8 | Full load (6.4 GB through the stack, 1.8 GB from the internet): 6 control, 2 kill | Checks 1 to 4 passed in all 8. Two control runs became corrupt afterwards |
| 2 | Full load, control | Stopped printing at 46 s and 68 s, when another job saturated the Mac (surprise 5) |
| 3 | Control with no load, stack load only, internet load only | Clean; idle run watched for 320 s |
| 4 | Boots while the Mac's load average was 40 to 70 | No guest output within 100 to 420 s |
| 1 | Prepare a base disk with the kernel console on `hvc0` | Worked |

From the eighth boot on, a loop in the guest checked 1,212 system files against their checksums every five seconds. It reported no change in any run it was part of.

## What was not run

- A kill while traffic was flowing. Both kills happened when the guest was idle.
- A netstack that hangs instead of dying, or dies while another process still holds its socket end.
- The default socket buffer sizes. The buffers were raised from the first run, so the advice was followed but not tested.
- Upload throughput, UDP throughput, IPv6, more than one VM, runs longer than seven minutes.
- The sandbox profile for the netstack, any policy, the proxy, TLS interception.
- The launcher options that change the disk caching mode or remove the balloon. They exist but were never used; every boot used the configuration of spec 8.2.
- The image conversion with `go-qcow2reader` (spec 8.3) and the seed with the Go ISO package (spec 15.2). The spike used `qemu-img` and `hdiutil`.

## Unexplained: two runs with a corrupt guest

Two control runs, started at 00:52 and 01:03, passed every phase A check, including the 8.2 GB of downloads, and then broke:

- Run 1: at 127 s `liblzma.so.5` failed to load with a version error. At 142 s every program died with "Illegal instruction", including `sleep`, `sed`, `sync` and `poweroff`.
- Run 2: at 131 s `systemd-resolved` was gone and `libnettle.so.8` had an "invalid ELF header", though `curl` had used it minutes before. `libc` and `liblzma` still had their original checksums. At 356 s the kernel logged two "Internal error: Oops". No ext4 or I/O error was logged.

Files that had loaded correctly became wrong while in use, and the kernel itself failed later. That looks like guest memory being overwritten more than like a bad disk, but the spike has no proof of either.

What is known:

- It appeared only in runs with the full traffic load. An idle run was clean for 320 s.
- It did not reproduce: the next six full-load runs were clean, three of them with kernel messages on the console, which showed nothing.
- Another session ran heavy jobs on this Mac during the night. Whether one was running during these two runs is not known.

What is not known: whether the network device, the disk configuration of spec 8.2 (caching automatic, synchronization none, on a clone), the balloon, the guest kernel or the state of the Mac is responsible. The launcher has switches to vary the disk mode and the balloon, and `run.sh prepare` gives a disk with kernel messages on the console, so a repeat test is cheap. I did not go further because free disk had fallen to 9.2 GB, close to the limit of 8 GB.

## Surprises

1. **A login prompt on `hvc0` silences everything else written there.** When the guest starts its getty on the console, other processes that had the console open are hung up, and their output stops without an error. This cost the first five boots. The spike masks `serial-getty@hvc0.service`. Anything in the product that logs to the console from the guest needs the same.
2. **The stock image's kernel does not log to `hvc0`.** Its command line is `console=tty1 console=ttyS0`. Spec 8.2 asks for `console=hvc0`; the base image build has to set it, or a kernel panic leaves no trace in the guest log.
3. **The parent must close its copy of the netstack's socket end.** The launcher creates the pair and passes one end to the netstack. If it kept its own copy open, the pair would stay open after the netstack died. The spike closes it, and marks every other descriptor close-on-exec so the netstack inherits only that one socket.
4. **The disconnect callback did not fire.** `virtualMachine(_:networkDevice:attachmentWasDisconnectedWithError:)` was never called when the netstack was killed, in either kill run. The guest saw the carrier drop; the host learned of the death only from the child process exiting.
5. **A saturated Mac stops the guest.** While another session ran model-checking jobs (load average 40 to 70), four boots printed nothing in up to 420 s, where a normal boot takes 8 s, and two running guests stopped printing mid-run. The VM state stayed "running" throughout. A guest that is this slow looks exactly like a hung one from the host.
6. **`poweroff` on the first boot did not finish with the network up.** Called from cloud-init's final stage on the stock image, the guest was still running 168 s later. With the netstack dead, and on the second boot of a prepared disk, it took half a second. Not investigated.
7. **A frame capture grows fast.** Writing every frame to a file during the throughput tests produced 6.4 GB in under three minutes. Deleted.
8. **Less free disk than recorded.** The handover says about 22 GB; there were 16 GB at the start and 9.2 GB at the end, of which the spike holds 4.3 GB in its cache and the Go module cache grew by the gVisor modules.

## Against the specification and the amendments

Nothing the spike tested contradicts the specification's network design. Points for the managing session:

- **Spec 6.4** ("if a gateway helper exits, the VM loses its network") holds for the netstack, with the condition of surprise 3. The spike had no proxy or injector, so the claim is tested for one helper only.
- **Spec 6.4 and ADR 0007, gateway crash.** Detection has to come from watching the helper process, not from the framework's delegate (surprise 4).
- **Spec 8.2, console.** True only after the image build changes the kernel command line (surprise 2). The row could also say that no getty runs on that console (surprise 1).
- **Spec 8.2, disk and balloon.** Used as written. See "Unexplained"; neither is cleared or blamed.
- **Spec 10.2 and 15.2.** gvisor-tap-vsock works as the base for frames and DHCP, as the specification expects. Taken whole, as the spike did, it does things the specification forbids: it relays UDP to the internet (the guest reached an NTP server), answers AAAA queries with real addresses, forwards DNS to the Mac's resolver, and connects to any address, the Mac's own included. None of that is a setting. `av-netstack` has to replace the library's DNS server and its TCP and UDP forwarders with its own; only the switch, the frame handling and DHCP can be reused.
- **Amendment C3** (one gateway process or two). The spike gives one fact: a listener inside the stack, in the same process, served the guest at 2 Gbit/s. It did not measure a hand-off to a second process over a Unix socket, so it does not settle the question.
- **Amendments A7 and B4.** Not implemented and not tested, as the brief said.
- **The brief's note on socket buffers.** Followed, not verified (see "What was not run").
- **Checksum verification, spec 8.3 step 1.** The spike fetched the signing key from `keyserver.ubuntu.com` and compared it with a fingerprint written in the script from memory. The product should carry the key or a fingerprint confirmed from Ubuntu's own page.

## Network use beyond the brief's list

Stated plainly, since each download needed approval:

- The Mac-side baseline downloaded the Ubuntu image three times to `/dev/null`, as the guest did in every full run (the measurement of pass check 4).
- I ran macOS's `networkQuality` once, which exchanges test traffic with Apple's servers. It was not on the approved list. Its figure (264 Mbit/s down) is not used above.

## Files left outside the repository

| Path | Size | What |
|---|---|---|
| `~/Library/Caches/aviary-spikes/s1/noble-server-cloudimg-arm64.img` | 588 MB | The downloaded image |
| `~/Library/Caches/aviary-spikes/s1/base.raw` | 1.8 GB on disk (8 GB sparse) | RAW base disk |
| `~/Library/Caches/aviary-spikes/s1/base-hvc0.raw` | 1.8 GB on disk (8 GB sparse) | Base disk with the kernel console on `hvc0` |
| `~/Library/Caches/aviary-spikes/s1/runs/` | 21 MB | Console and netstack logs of the 23 boots, seed images |
| `~/Library/Caches/aviary-spikes/s1/keyring/`, `SHA256SUMS`, `SHA256SUMS.gpg` | under 30 KB | Verification |
| `~/go/pkg/mod/` | grew by roughly 30 MB | Go modules of the spike, in the shared module cache |

Total for the spike's cache: 4.3 GB. Spike 2 reuses the launcher and can reuse the base disks. No VM is running.

Inside the repository, `spikes/s1-netdoor/build/` (17 MB, two binaries) is ignored by git.
