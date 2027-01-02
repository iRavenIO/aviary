// Package confine closes a helper of the keeper pod in: a system call filter
// that lists what the helper may ask of the kernel and refuses everything
// else.
//
// The containers of a pod share one network, so no network rule can tell the
// helpers apart. The filter does: av-netstack and av-proxy cannot create a
// network socket or connect to a named one.
//
// The lists are in this file, each entry with its reason. A call that is not
// listed fails with EPERM. A call of another processor mode ends the process.
package confine

// Helper names the list of one helper.
type Helper string

// The helpers that have a list.
const (
	Netstack Helper = "av-netstack"
	Proxy    Helper = "av-proxy"
	Injector Helper = "av-injector"
	Line     Helper = "av-line"
)

// Rule allows one system call.
type Rule struct {
	Call string
	// Any limits the arguments: one of the sets must hold. No set means the
	// arguments do not matter.
	Any []Args
	Why string
}

// Args is a set of conditions that must all hold.
type Args []Cond

// Cond holds when argument Arg, masked with Mask, equals Want. A filter sees
// the numbers only, never what a pointer leads to.
type Cond struct {
	Arg        int
	Mask, Want uint64
	// Self puts the process id in the place of Want.
	Self bool
}

const (
	// low32 is the part of a register the kernel reads for a C int.
	low32 = 0xffffffff
	all64 = 0xffffffffffffffff
)

// Values of the Linux interface, the same on amd64 and arm64.
const (
	protExec = 0x4

	// threadFlags are the flags the Go runtime starts a thread with: VM, FS,
	// FILES, SIGHAND, SYSVSEM, THREAD. On amd64 it adds SETTLS. Any other
	// set, such as that of a new process, is refused.
	threadFlags = 0x00050f00
	setTLS      = 0x00080000

	fGetFD       = 1
	fSetFD       = 2
	fGetFL       = 3
	fSetFL       = 4
	fDupFDCloexe = 1030

	afUnix    = 1
	afInet    = 2
	afInet6   = 10
	afNetlink = 16

	sockStream = 1
	sockDgram  = 2
	sockRaw    = 3
	// sockKind takes SOCK_NONBLOCK and SOCK_CLOEXEC out of a socket type.
	sockKind = low32 &^ (0x800 | 0x80000)

	// notReadOnly are the open flags that write, create or give a handle
	// without a check: ACCMODE, CREAT, TRUNC, APPEND, PATH, TMPFILE.
	notReadOnly = 0x3 | 0x40 | 0x200 | 0x400 | 0x200000 | 0x400000

	// netlinkAddr is the size of a netlink address. An IPv4 address has 16
	// bytes and an IPv6 address 28, and the kernel refuses a shorter one.
	netlinkAddr = 12
)

func eq(arg int, want uint64) Cond { return Cond{Arg: arg, Mask: low32, Want: want} }

func one(c ...Cond) []Args { return []Args{c} }

// runtime is what a Go program needs with no I/O but on descriptors it has.
// The calls used most are first: the filter looks from the top.
var runtimeRules = []Rule{
	{Call: "read", Why: "every descriptor it has: channels, streams, the poller's wake-up"},
	{Call: "write", Why: "the same, and the log on standard error"},
	{Call: "futex", Why: "the runtime's locks and sleeping threads"},
	{Call: "epoll_pwait", Why: "the network poller waits"},
	{Call: "epoll_ctl", Why: "the network poller takes in and drops a descriptor"},
	{Call: "nanosleep", Why: "the runtime's monitor thread"},
	{Call: "close", Why: "ends a stream"},
	{Call: "clock_gettime", Why: "the time, where the kernel page for it is not used"},
	{Call: "sched_yield", Why: "the runtime's locks"},
	{Call: "tgkill", Any: one(Cond{Arg: 0, Mask: low32, Self: true}), Why: "the scheduler interrupts its own threads; no other process"},
	{Call: "rt_sigreturn", Why: "the return from a signal handler"},
	{Call: "rt_sigprocmask", Why: "around the start of a thread"},
	{Call: "sigaltstack", Why: "the start of a thread"},
	{Call: "rt_sigaction", Why: "signal.Notify and a crash"},
	{Call: "gettid", Why: "the start of a thread"},
	{Call: "getpid", Why: "the scheduler's own signals; the log line at the start"},
	{Call: "clone", Any: []Args{
		{{Arg: 0, Mask: all64, Want: threadFlags}},
		{{Arg: 0, Mask: all64, Want: threadFlags | setTLS}},
	}, Why: "a new thread, never a new process; the thread inherits the filter"},
	{Call: "mmap", Any: one(Cond{Arg: 2, Mask: protExec}), Why: "the heap; never memory that can be run"},
	{Call: "munmap", Why: "the heap"},
	{Call: "madvise", Why: "gives memory back"},
	{Call: "mprotect", Any: one(Cond{Arg: 2, Mask: protExec}), Why: "the heap takes access away; never memory that can be run"},
	{Call: "getrandom", Why: "keys, hashes and the network stack's numbers"},
	{Call: "sched_getaffinity", Why: "the runtime follows a changed CPU limit"},
	{Call: "pread64", Why: "the same: it reads the limit's file, open since the start"},
	{Call: "restart_syscall", Why: "the kernel goes on with a wait after a stop"},
	{Call: "exit", Why: "the end of a thread"},
	{Call: "exit_group", Why: "the end of the process"},
}

// socketRules are for sockets the helper has: net.FileConn asks for the kind
// and the addresses of a socket it takes over.
var socketRules = []Rule{
	{Call: "fcntl", Any: []Args{
		{eq(1, fGetFL)}, {eq(1, fSetFL)}, {eq(1, fDupFDCloexe)}, {eq(1, fGetFD)}, {eq(1, fSetFD)},
	}, Why: "net.FileConn: a copy of the descriptor, not blocking, closed on exec"},
	{Call: "getsockopt", Why: "the kind of a socket; the result of a connect"},
	{Call: "getsockname", Why: "net.FileConn"},
	{Call: "getpeername", Why: "net.FileConn"},
	{Call: "shutdown", Why: "ends one direction of a stream"},
	{Call: "fstat", Why: "os.File asks what a descriptor is"},
}

// streamPair makes the two ends of a stream that is handed on. Only a stream
// pair: a datagram socket could send to any named socket it is given.
var streamPair = Rule{
	Call: "socketpair",
	Any:  one(eq(0, afUnix), Cond{Arg: 1, Mask: sockKind, Want: sockStream}),
	Why:  "a new stream for the next helper, both ends in this process",
}

var netstackRules = []Rule{
	streamPair,
	{Call: "sendmsg", Why: "hands a stream to av-proxy with its descriptor"},
	// No recvmsg: nobody can give av-netstack a socket that leads outside.
}

var proxyRules = []Rule{
	streamPair,
	{Call: "sendmsg", Why: "hands a stream to av-injector with its descriptor"},
	{Call: "recvmsg", Why: "takes a stream from av-netstack with its descriptor"},
}

var injectorRules = []Rule{
	streamPair,
	{Call: "sendmsg", Why: "hands a call to the model to av-line with its descriptor"},
	{Call: "recvmsg", Why: "takes a stream from av-proxy with its descriptor"},
	{Call: "socket", Any: []Args{
		{eq(0, afInet), {Arg: 1, Mask: sockKind, Want: sockStream}},
		{eq(0, afInet6), {Arg: 1, Mask: sockKind, Want: sockStream}},
		{eq(0, afInet), {Arg: 1, Mask: sockKind, Want: sockDgram}},
		{eq(0, afInet6), {Arg: 1, Mask: sockKind, Want: sockDgram}},
		{eq(0, afNetlink), {Arg: 1, Mask: sockKind, Want: sockRaw}, eq(2, 0)},
	}, Why: "TCP to a server, UDP to the resolver, and the list of the pod's own addresses for the dial guard; no Unix socket"},
	{Call: "connect", Why: "TCP to a server, UDP to the resolver"},
	{Call: "setsockopt", Why: "keep-alive, no delay, IPv6 only"},
	{Call: "bind", Any: one(eq(2, netlinkAddr)), Why: "the question for the pod's own addresses; the size lets no network address through"},
	{Call: "sendto", Why: "the same question"},
	{Call: "recvfrom", Why: "its answer"},
	{Call: "openat", Any: one(Cond{Arg: 2, Mask: notReadOnly}), Why: "reads resolv.conf, hosts and nsswitch.conf, which can change"},
	{Call: "newfstatat", Why: "whether those files changed"},
}

// lineRules let it take a stream and no more: it makes no socket, and opens no file.
var lineRules = []Rule{
	{Call: "recvmsg", Why: "takes a stream from the keeper or av-injector with its descriptor"},
}

// Rules returns the list of h, or nil for a helper that has none.
func Rules(h Helper) []Rule {
	var own []Rule
	switch h {
	case Netstack:
		own = netstackRules
	case Proxy:
		own = proxyRules
	case Injector:
		own = injectorRules
	case Line:
		own = lineRules
	default:
		return nil
	}
	out := append([]Rule(nil), runtimeRules...)
	out = append(out, socketRules...)
	return append(out, own...)
}

// numbers are the numbers of the calls in the lists. A test compares them
// with those of golang.org/x/sys/unix, for both processors on any machine.
var numbers = map[string]struct{ amd64, arm64 uint32 }{
	"read":              {0, 63},
	"write":             {1, 64},
	"close":             {3, 57},
	"fstat":             {5, 80},
	"mmap":              {9, 222},
	"mprotect":          {10, 226},
	"munmap":            {11, 215},
	"rt_sigaction":      {13, 134},
	"rt_sigprocmask":    {14, 135},
	"rt_sigreturn":      {15, 139},
	"pread64":           {17, 67},
	"sched_yield":       {24, 124},
	"madvise":           {28, 233},
	"nanosleep":         {35, 101},
	"getpid":            {39, 172},
	"socket":            {41, 198},
	"connect":           {42, 203},
	"sendto":            {44, 206},
	"recvfrom":          {45, 207},
	"sendmsg":           {46, 211},
	"recvmsg":           {47, 212},
	"shutdown":          {48, 210},
	"bind":              {49, 200},
	"getsockname":       {51, 204},
	"getpeername":       {52, 205},
	"socketpair":        {53, 199},
	"setsockopt":        {54, 208},
	"getsockopt":        {55, 209},
	"clone":             {56, 220},
	"exit":              {60, 93},
	"fcntl":             {72, 25},
	"sigaltstack":       {131, 132},
	"gettid":            {186, 178},
	"futex":             {202, 98},
	"sched_getaffinity": {204, 123},
	"restart_syscall":   {219, 128},
	"clock_gettime":     {228, 113},
	"exit_group":        {231, 94},
	"epoll_ctl":         {233, 21},
	"tgkill":            {234, 131},
	"openat":            {257, 56},
	"newfstatat":        {262, 79},
	"epoll_pwait":       {281, 22},
	"getrandom":         {318, 278},
}
