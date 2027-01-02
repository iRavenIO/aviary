package together

import (
	"bufio"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"os/exec"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/iRavenIO/aviary/go/keeper"
	"github.com/iRavenIO/aviary/go/link"
	"gvisor.dev/gvisor/pkg/buffer"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/link/channel"
	"gvisor.dev/gvisor/pkg/tcpip/link/ethernet"
	"gvisor.dev/gvisor/pkg/tcpip/network/arp"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"
)

// guestFile tells the stand-in guest its keeper.
type guestFile struct{ Address, Certificate, Key, Pin string }

// standIn is the guest where there is no Linux. The link, its messages and the packets are the real ones. It starts a
// program without walls around it, and `fetch` is not a program but a part of itself: the network of the run
// is in this process alone.
type standIn struct {
	link    *link.Link
	control *link.Stream
	sending sync.Mutex
	net     *stack.Stack
	roots   *x509.CertPool
	program *exec.Cmd
}

func guestRole(ctx context.Context, path string) error {
	var f guestFile
	b, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	if err := json.Unmarshal(b, &f); err != nil {
		return err
	}
	pin, err := keeper.ParsePin(f.Pin)
	if err != nil {
		return err
	}
	own, err := tls.LoadX509KeyPair(f.Certificate, f.Key)
	if err != nil {
		return err
	}
	g := &standIn{roots: x509.NewCertPool()}
	if g.link, err = link.Guest(link.Config{Identity: own, Peer: pin}, func(ctx context.Context) (net.Conn, error) {
		return new(net.Dialer).DialContext(ctx, "tcp", f.Address)
	}); err != nil {
		return err
	}
	defer func() { _ = g.link.Close() }()
	if g.control, err = g.link.Accept(ctx, link.Main); err != nil {
		return err
	}
	go g.files(ctx, path+".cloned")
	g.send(link.Hello{Contract: link.ContractVersion, Version: "stand-in"})
	for {
		m, err := link.ReadMessage(g.control, link.ControlChannel, link.KeeperSide)
		if err != nil {
			g.end(syscall.SIGKILL) // as the real one: no keeper, no program
			return fmt.Errorf("the keeper is gone: %w", err)
		}
		switch m := m.(type) {
		case link.Configure:
			// Its probes are not tried: on one machine without a rule between the two, each would answer.
			g.link.SetResume(time.Duration(m.ResumeSeconds) * time.Second)
			g.roots.AppendCertsFromPEM([]byte(m.CertificateAuthority))
			s, err := g.link.OpenChannel(ctx, link.TunnelChannel, "")
			if err != nil {
				return err
			}
			if g.net, err = network(s, m.MAC); err != nil {
				return err
			}
			g.send(link.Configured{Reached: []string{}})
		case link.Start:
			go g.run(ctx, m)
		case link.Stop:
			g.end(syscall.SIGTERM)
			g.send(link.Stopped{})
		}
	}
}

// files does the one thing with files that these tests ask of a machine: it says that a clone is complete, and
// writes down the address it was asked to clone.
func (g *standIn) files(ctx context.Context, note string) {
	for {
		s, err := g.link.Accept(ctx, link.Main)
		if err != nil {
			return
		}
		if ch, _, err := s.Channel(); err != nil || ch != link.FilesChannel {
			return
		}
		m, err := link.ReadMessage(s, link.FilesChannel, link.KeeperSide)
		if c, is := m.(link.Clone); is && err == nil && os.WriteFile(note, []byte(c.URL), 0o600) == nil {
			_ = link.WriteMessage(s, link.Cloned{Commit: strings.Repeat("ab", 20)})
		}
		_ = s.CloseWrite()
	}
}

func (g *standIn) send(m link.Message) {
	g.sending.Lock()
	defer g.sending.Unlock()
	_ = link.WriteMessage(g.control, m)
}

func (g *standIn) end(s syscall.Signal) {
	g.sending.Lock()
	defer g.sending.Unlock()
	if g.program != nil && g.program.Process != nil {
		_ = syscall.Kill(-g.program.Process.Pid, s)
	}
}

func (g *standIn) run(ctx context.Context, m link.Start) {
	stdout, err := g.link.OpenChannel(ctx, link.OutputChannel, m.ID)
	if err != nil {
		return
	}
	second := link.ErrorChannel
	if m.Terminal != nil {
		second = link.InputChannel // a terminal has one output. Nobody types in these tests
	}
	stderr, err := g.link.OpenChannel(ctx, second, m.ID)
	if err != nil {
		return
	}
	exited := link.Exited{ID: m.ID}
	if m.Argv[0] == "fetch" {
		g.send(link.Started{ID: m.ID})
		for _, host := range m.Argv[1:] {
			_, _ = fmt.Fprintf(stdout, "%s: %s\n", host, g.fetch(ctx, host))
			time.Sleep(50 * time.Millisecond) // see "Not finished" in the README: no burst
		}
	} else if m.Argv[0] == "watch" {
		g.send(link.Started{ID: m.ID})
		g.watch(ctx, stdout, m.Argv[1:])
	} else if m.Argv[0] == "download" {
		g.send(link.Started{ID: m.ID})
		_, _ = fmt.Fprintln(stdout, g.download(ctx, m.Argv[1]))
	} else if m.Argv[0] == "send" {
		g.send(link.Started{ID: m.ID})
		g.sendKey(ctx, stdout, m.Env)
	} else {
		c := exec.Command(m.Argv[0], m.Argv[1:]...)
		c.Env, c.Stdout, c.Stderr = m.Env, stdout, stderr
		c.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
		if err := c.Start(); err != nil {
			g.send(link.NotStarted{ID: m.ID, Error: "it cannot be started"})
			return
		}
		g.sending.Lock()
		g.program = c
		g.sending.Unlock()
		g.send(link.Started{ID: m.ID})
		_ = c.Wait()
		if s, is := c.ProcessState.Sys().(syscall.WaitStatus); is && s.Signaled() {
			exited.Signal = int(s.Signal())
		} else {
			exited.Status = c.ProcessState.ExitCode()
		}
	}
	_, _ = stdout.CloseWrite(), stderr.CloseWrite()
	g.send(exited)
}

// client is an HTTP client whose names and connections go over the network of the run.
func (g *standIn) client() *http.Client {
	const gateway = "192.168.127.1"
	at := func(a netip.AddrPort) tcpip.FullAddress {
		return tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFrom4(a.Addr().As4()), Port: a.Port()}
	}
	names := &net.Resolver{PreferGo: true, Dial: func(context.Context, string, string) (net.Conn, error) {
		to := at(netip.MustParseAddrPort(gateway + ":53"))
		return gonet.DialUDP(g.net, nil, &to, ipv4.ProtocolNumber)
	}}
	client := &http.Client{Timeout: 30 * time.Second, Transport: &http.Transport{
		TLSClientConfig: &tls.Config{RootCAs: g.roots, MinVersion: tls.VersionTLS12},
		DialContext: func(ctx context.Context, _, address string) (net.Conn, error) {
			name, port, _ := net.SplitHostPort(address)
			all, err := names.LookupNetIP(ctx, "ip4", name)
			if err != nil {
				return nil, err
			}
			to, err := netip.ParseAddrPort(net.JoinHostPort(all[0].Unmap().String(), port))
			if err != nil {
				return nil, err
			}
			return gonet.DialContextTCP(ctx, g.net, at(to), ipv4.ProtocolNumber)
		},
	}}
	return client
}

// sendKey is a program that uses the variable TOKEN of its environment in the right place and in wrong ones. It
// writes all of its environment first: that is all that it has of a secret.
func (g *standIn) sendKey(ctx context.Context, out io.Writer, env []string) {
	token := ""
	for _, v := range env {
		_, _ = fmt.Fprintln(out, "env "+v)
		if value, is := strings.CutPrefix(v, "TOKEN="); is {
			token = value
		}
	}
	client := g.client()
	for _, c := range []struct{ name, method, host, header, value, body string }{
		{"right", http.MethodGet, listed, "Authorization", "Bearer " + token, ""},
		{"other-host", http.MethodGet, otherListed, "Authorization", "Bearer " + token, ""},
		{"other-header", http.MethodGet, listed, "X-Other", token, ""},
		{"body", http.MethodGet, listed, "", "", "key " + token},
		{"header-and-body", http.MethodGet, listed, "Authorization", "Bearer " + token, "key " + token},
		{"plain-body", http.MethodGet, listed, "Authorization", "Bearer " + token, plainBody},
	} {
		said := "no answer"
		r, err := http.NewRequestWithContext(ctx, c.method, "https://"+c.host+"/"+c.name, strings.NewReader(c.body))
		if err == nil {
			if c.header != "" {
				r.Header.Set(c.header, c.value)
			}
			var w *http.Response
			if w, err = client.Do(r); err == nil {
				said = w.Status
				_, _ = io.Copy(io.Discard, w.Body)
				_ = w.Body.Close()
			}
		}
		_, _ = fmt.Fprintf(out, "%s: %s\n", c.name, said)
		time.Sleep(50 * time.Millisecond) // as for fetch
	}
}

// watch asks hosts again and again, and writes a line when one gives another answer than before. While a host answers, a big
// file of it is read slowly, and a line says when that ends.
func (g *standIn) watch(ctx context.Context, out io.Writer, hosts []string) {
	var mu sync.Mutex
	say := func(text string) { mu.Lock(); defer mu.Unlock(); _, _ = fmt.Fprintln(out, text) }
	for _, host := range hosts {
		go func() {
			last, reading := "", false
			for ctx.Err() == nil {
				if now := g.fetch(ctx, host); now != last {
					last = now
					say(host + ": " + now)
				}
				if !strings.HasPrefix(last, "4") || strings.HasPrefix(last, "403") {
					reading = false
				} else if !reading {
					reading = true
					go func() {
						say(host + " stream: " + g.trickle(ctx, host, say))
					}()
				}
				time.Sleep(200 * time.Millisecond)
			}
		}()
	}
	<-ctx.Done()
}

// trickle reads the big file of a host in small pieces until it ends.
func (g *standIn) trickle(ctx context.Context, host string, say func(string)) string {
	client := g.client()
	client.Timeout = 0
	r, err := http.NewRequestWithContext(ctx, http.MethodGet, "https://"+host+"/big", nil)
	if err != nil {
		return "no address"
	}
	w, err := client.Do(r)
	if err != nil {
		return "no answer"
	}
	defer func() { _ = w.Body.Close() }()
	say(host + " stream: open")
	for b := make([]byte, 1000); ; time.Sleep(10 * time.Millisecond) {
		if _, err := io.ReadFull(w.Body, b); err != nil {
			return "ended"
		}
	}
}

// download gets the big file of a host over the network of the run and gives its bytes and the seconds it took.
func (g *standIn) download(ctx context.Context, host string) string {
	client := g.client()
	client.Timeout = 0
	from := time.Now()
	r, err := http.NewRequestWithContext(ctx, http.MethodGet, "https://"+host+"/big", nil)
	if err != nil {
		return err.Error()
	}
	w, err := client.Do(r)
	if err != nil {
		return err.Error()
	}
	defer func() { _ = w.Body.Close() }()
	n, err := io.Copy(io.Discard, w.Body)
	if err != nil {
		return err.Error()
	}
	return fmt.Sprintf("%d %.3f", n, time.Since(from).Seconds())
}

// fetch asks a host over the network of the run and gives the status of the answer, or "no answer".
func (g *standIn) fetch(ctx context.Context, host string) string {
	client := g.client()
	r, err := http.NewRequestWithContext(ctx, http.MethodGet, "https://"+host+"/", nil)
	if err != nil {
		return "no address"
	}
	w, err := client.Do(r)
	if err != nil {
		return "no answer: " + err.Error()
	}
	defer func() { _ = w.Body.Close() }()
	_, _ = io.Copy(io.Discard, w.Body)
	return w.Status
}

// network is the kernel's part of the program's network: a device whose packets go through s.
func network(s *link.Stream, mac string) (*stack.Stack, error) {
	hardware, err := net.ParseMAC(mac)
	if err != nil {
		return nil, err
	}
	const mtu = 1400
	dev := channel.New(256, mtu+header.EthernetMinimumSize, tcpip.LinkAddress(hardware))
	n := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol, arp.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol},
	})
	if err := n.CreateNIC(1, ethernet.New(dev)); err != nil {
		return nil, errors.New(err.String())
	}
	if err := n.AddProtocolAddress(1, tcpip.ProtocolAddress{Protocol: ipv4.ProtocolNumber, AddressWithPrefix: tcpip.AddressWithPrefix{
		Address: tcpip.AddrFrom4([4]byte{192, 168, 127, 2}), PrefixLen: 24,
	}}, stack.AddressProperties{}); err != nil {
		return nil, errors.New(err.String())
	}
	n.SetRouteTable([]tcpip.Route{{Destination: header.IPv4EmptySubnet, Gateway: tcpip.AddrFrom4([4]byte{192, 168, 127, 1}), NIC: 1}})
	go func() {
		for {
			p := dev.ReadContext(context.Background())
			if p == nil {
				return
			}
			err := link.WritePacket(s, p.ToView().AsSlice())
			p.DecRef()
			if err != nil {
				return
			}
		}
	}()
	go func() {
		r, room := bufio.NewReader(s), make([]byte, link.MaxPacket)
		for {
			b, err := link.ReadPacket(r, room)
			if err != nil {
				return
			}
			p := stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: buffer.MakeWithData(append([]byte(nil), b...))})
			dev.InjectInbound(0, p)
			p.DecRef()
		}
	}()
	return n, nil
}
