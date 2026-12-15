package hook

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"strconv"
	"strings"
	"time"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// The command aviary-request (next version plan, task C5). The agent runs it
// in the VM to ask the person for access:
//
//	aviary-request host example.com --reason "to fetch the docs"
//
// It writes one JSON line to AccessSocket, reads one line back and prints
// "allowed" or "denied". It decides nothing: the guest agent forwards the
// request to the host and the person answers there.

const (
	// AccessSocket is the stream socket the guest agent makes at the agent's
	// start, owned by the agent's user.
	AccessSocket = "/run/aviary-guest/access.sock"
	// AccessWait is how long aviary-request waits for the answer. The host
	// ends an open request as denied after 120 seconds (rule R-C5).
	AccessWait = 130 * time.Second
	// accessDialWait bounds the connect.
	accessDialWait = 2 * time.Second
	// accessAnswerBytes bounds the line read back: "allowed\n" is the longest.
	accessAnswerBytes = 16
)

// The exit codes of aviary-request.
const (
	AccessAllowed  = 0
	AccessUsage    = 2
	AccessDenied   = 3
	AccessNoAnswer = 4
)

const accessUsage = "usage: aviary-request host|port|folder <target> [--port <n>] [--reason <text>]\n" +
	"       aviary-request path <path in the project> [--reason <text>]\n" +
	"       aviary-request root [--] <command> [<argument>...]\n" +
	"       aviary-request root-release [--] [<command> [<argument>...]]"

// Request is aviary-request. It prints "allowed" and returns AccessAllowed,
// or prints "denied" and returns AccessDenied. When the socket is missing,
// the guest agent closes without an answer or wait passes, it prints
// "denied" and returns AccessNoAnswer. A bad argument prints the usage and
// returns AccessUsage.
func Request(args []string, socket string, wait time.Duration, stdout, stderr io.Writer) int {
	line, err := accessLine(args)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "aviary-request: %v\n%s\n", err, accessUsage)
		return AccessUsage
	}
	answer, err := ask(socket, line, wait)
	switch {
	case err != nil:
		_, _ = fmt.Fprintf(stderr, "aviary-request: no answer: %v\n", err)
		_, _ = fmt.Fprintln(stdout, "denied")
		return AccessNoAnswer
	case answer == "allowed":
		_, _ = fmt.Fprintln(stdout, "allowed")
		return AccessAllowed
	default:
		_, _ = fmt.Fprintln(stdout, "denied")
		return AccessDenied
	}
}

// accessLine checks the arguments and returns the line to send, with its
// line feed. It checks what the guest agent checks again, so a mistake is
// told to the agent instead of answered "denied".
func accessLine(args []string) ([]byte, error) {
	req := struct {
		Kind   string   `json:"kind"`
		Target string   `json:"target"`
		Port   int64    `json:"port,omitempty"`
		Reason string   `json:"reason,omitempty"`
		Argv   []string `json:"argv,omitempty"`
	}{}
	var rest []string
	switch {
	case len(args) >= 1 && (args[0] == proto.AccessKindRoot || args[0] == proto.AccessKindRootRelease):
		// Stage R: root has one target; the rest is the command, as a list,
		// so the guest sees every argument border (review S2).
		req.Kind, req.Target = args[0], proto.AccessTargetRoot
		req.Argv = args[1:]
		if len(req.Argv) > 0 && req.Argv[0] == "--" {
			req.Argv = req.Argv[1:]
		}
		if args[0] == proto.AccessKindRoot && len(req.Argv) == 0 {
			return nil, fmt.Errorf("root needs a command")
		}
	case len(args) < 2:
		return nil, fmt.Errorf("a kind and a target are needed")
	default:
		req.Kind, req.Target = args[0], args[1]
		rest = args[2:]
	}
	for len(rest) > 0 {
		name, val, inline := strings.Cut(rest[0], "=")
		if !inline {
			if len(rest) < 2 {
				return nil, fmt.Errorf("%s needs a value", rest[0])
			}
			val = rest[1]
			rest = rest[2:]
		} else {
			rest = rest[1:]
		}
		switch name {
		case "--port":
			n, err := strconv.ParseInt(val, 10, 64)
			if err != nil || n < 1 || n > proto.AccessPortMax {
				return nil, fmt.Errorf("the port must be a number from 1 to %d", proto.AccessPortMax)
			}
			req.Port = n
		case "--reason":
			req.Reason = proto.CleanAccessReason(val)
		default:
			return nil, fmt.Errorf("unknown argument %q", name)
		}
	}
	// No HTML escaping: a "<" of a command would take six bytes of the line.
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(req); err != nil {
		return nil, err
	}
	data := bytes.TrimSuffix(buf.Bytes(), []byte("\n"))
	if _, err := proto.DecodeAccessLine(data); err != nil {
		return nil, fmt.Errorf("the request is not valid: %v", err)
	}
	return append(data, '\n'), nil
}

// ask sends line and reads one line back, all within wait.
func ask(socket string, line []byte, wait time.Duration) (string, error) {
	dial := accessDialWait
	if wait < dial {
		dial = wait
	}
	conn, err := net.DialTimeout("unix", socket, dial)
	if err != nil {
		return "", err
	}
	defer func() { _ = conn.Close() }()
	if err := conn.SetDeadline(time.Now().Add(wait)); err != nil {
		return "", err
	}
	if _, err := conn.Write(line); err != nil {
		return "", err
	}
	answer, err := bufio.NewReaderSize(io.LimitReader(conn, accessAnswerBytes), accessAnswerBytes).ReadString('\n')
	if err != nil {
		return "", err
	}
	return strings.TrimSuffix(answer, "\n"), nil
}
