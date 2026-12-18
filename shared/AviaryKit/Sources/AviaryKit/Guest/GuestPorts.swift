/// The vsock ports of the guest channels (amendment A1, plan ruling Q3).
///
/// Spec 14.3 has the guest connect to the host on ports 1024 to 1027. Amendment A1 turns this
/// round: `aviary-guest` listens on ports below 1024, which only root can bind in the guest, and
/// `aviaryd` connects in. The guest serves one host connection per channel at a time.
public enum GuestPort: UInt32, Sendable, CaseIterable, Hashable {
    /// JSON control messages, both ways. The heartbeat is a control message.
    case control = 1020
    /// Binary terminal frames, both ways (run VMs): `TerminalFrame`, at most 64 KiB each.
    case terminal = 1021
    /// Build step output from the guest, and the host's acknowledgements.
    case events = 1022
    /// Files, both ways.
    case bulk = 1023
    /// Shell terminals (ruling J1, protocol 3): each host connection is one shell, with the
    /// frames of the terminal channel. Below 1024 as amendment A1 requires. The host connects to
    /// it only for a guest that said it speaks protocol 3 or later.
    case shell = 1019
    /// Forwarded TCP connections (ruling M1 of M5 wave 13, protocol 5): each host connection is
    /// one forwarded connection, opened with `PortForwardFrame`. Below 1024 as amendment A1
    /// requires. The host connects to it only for a guest that said it speaks protocol 5 or
    /// later.
    case forward = 1018
    /// The SSH gate (desktop SSH plan, D1, protocol 12): each host connection is one `sshd -i`,
    /// raw SSH bytes with no frames. The host connects to it only for a guest that said it
    /// speaks protocol 12 or later.
    case ssh = 1017

    /// The first port an unprivileged guest process may bind. Every guest port is below it.
    public static let firstUnprivilegedPort: UInt32 = 1024
}
