# Brief: spike 1, the network door

Written 13 November 2026 by the managing session. For the development agent. Status: **not approved to start**; the owner gives the go-ahead.

## Question

Does a Linux VM whose only network device is a file handle work end to end on a userspace network stack on the host, and does the VM lose all network when that host process dies?

The whole network design of Aviary rests on a yes (mandatory control MC-5, spec 7.1).

## Read first, in full

From the specification (extract the text as the handover describes):

- 6.4, how the parts start and what happens when one stops;
- 8.2, the VM configuration (the network row and the boot setup);
- 8.3 steps 1 and 2, where the Ubuntu image comes from and how it is converted;
- 10.2 and 10.3, the network stack and DNS;
- 15.2, the Go packages chosen for this.

From this repository: ADR 0005, and amendments A7 and B4 in `docs/v1-amendments.md` for context only. The spike does not implement policy.

## What to build

Throwaway code under `spikes/s1-netdoor/`. None of it is reused in the product, so favour the shortest path over structure.

1. A small Swift command-line launcher that uses Virtualization.framework to boot the Ubuntu 24.04 arm64 cloud image with EFI. Its only network device is a `VZFileHandleNetworkDeviceAttachment` on one end of a `socketpair(AF_UNIX, SOCK_DGRAM)`. A serial console goes to the terminal or a log file. No NAT or bridged device, not even for convenience.
2. A small Go process that takes the other end of the socket pair and serves the guest from gVisor's `tcpip` stack, in the way gvisor-tap-vsock does: DHCP, DNS, and outbound TCP relayed to the real network.
3. A way to run a command in the guest and read the result (cloud-init user data and the serial console are enough).

Notes from the design review, to save time:

- Raise the send and receive buffer sizes on both ends of the socket pair; the default datagram buffers on macOS are small and drop frames under load.
- The launcher binary needs the `com.apple.security.virtualization` entitlement, so it must be signed (ad hoc signing with the entitlement is enough for a local spike).
- Virtualization.framework reads RAW disk images, not qcow2. `qemu-img` is installed for the conversion.
- Give the VM 2 CPUs and 4 GB of memory. The Mac has 16 GB.

## Limits

- Download only the Ubuntu 24.04 arm64 cloud image from `cloud-images.ubuntu.com` (about 600 MB) and the Go modules the spike needs. Verify the image against the release's signed checksum file. Keep downloads out of the repository (a cache folder outside it, or a path ignored by git).
- No Docker, no `docker` command, nothing that starts Docker Desktop.
- No change to the Mac's network settings, no packet filter rules, nothing that needs sudo.
- No real credential.
- When the spike is finished, stop the VM and say where the image and disk files are and how large, so the owner can decide to keep or delete them.

## Passes when

1. The guest gets an address by DHCP and resolves a name through the host process.
2. The guest fetches an HTTPS page from the public internet.
3. With the Go process killed, the guest has no network at all: no DHCP, no DNS, no connection. The VM itself keeps running.
4. Measured and written down: boot time to a usable guest, and download throughput through the stack against the Mac's own.

## What to deliver

- The code under `spikes/s1-netdoor/` with a short README on how to run it.
- A finding in `docs/spikes/s1-network-door.md`: the answer to the question, the numbers, what was run and what was not, every surprise, and anything in the specification or the amendments that the spike shows to be wrong.
- If the answer is no, or only with a change to the design: stop and report; do not redesign.
