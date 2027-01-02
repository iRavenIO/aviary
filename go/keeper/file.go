package keeper

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"time"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/core/session"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

// File is the file that tells a keeper its run. Whoever makes the pod writes it. It holds no secret: the
// key of the link is in a file of its own.
type File struct {
	Run run.Run `json:"run"`
	// Number is which keeper of the run this is. 0 and 1: the first one.
	Number int `json:"number,omitempty"`
	// Request is the body of createRun as it was sent. It is held against the contract again.
	Request json.RawMessage `json:"request"`

	Link struct {
		Listen      string `json:"listen"`      // the address for the machine
		Certificate string `json:"certificate"` // files with the identity of this keeper, in PEM
		Key         string `json:"key"`
		Guest       string `json:"guest"` // the pin of the machine's key, in hex
	} `json:"link"`

	// Session is where the core brings the calls that need the living machine. Without an address there are none.
	Session struct {
		Listen string `json:"listen"`
	} `json:"session"`

	Helpers struct {
		Folder string `json:"folder"`
		Users  struct {
			Netstack uint32 `json:"netstack"`
			Proxy    uint32 `json:"proxy"`
			Injector uint32 `json:"injector"`
			Line     uint32 `json:"line,omitempty"` // only of a run with a line
		} `json:"users"`
	} `json:"helpers"`
	MAC string `json:"mac"`

	Walls struct {
		Listen  []string `json:"listen"` // ports on this pod that the machine must not reach
		Canary  string   `json:"canary,omitempty"`
		Others  []Target `json:"others"`  // addresses elsewhere, at least one
		Nodes   []Target `json:"nodes"`   // the kubelets of the nodes that the machine can be on
		Reports string   `json:"reports"` // the address for the reports of the probe
		Probe   string   `json:"probe"`   // the pin of the probe's key, in hex
		Every   int      `json:"every_seconds"`
	} `json:"walls"`
	Core struct {
		Address     string `json:"address"`     // host:port
		Fingerprint string `json:"fingerprint"` // of the core's seal keys
		// The key of this one keeper for the core, in PEM. Without it, it is the one of the link. That one stays when
		// another keeper comes, and the core takes a new number only with a new key.
		Certificate string `json:"certificate,omitempty"`
		Key         string `json:"key,omitempty"`
	} `json:"core"`
	Blocked []netip.Prefix `json:"blocked"`

	ClusterPolicy *run.PolicyDocument `json:"cluster_policy,omitempty"`
	Exceptions    []Exception         `json:"guard_exceptions,omitempty"`
	Closed        []netip.Prefix      `json:"closed,omitempty"`
	SharedNode    bool                `json:"shared_node,omitempty"`
	Isolation     *Isolation          `json:"isolation,omitempty"`
	Root          bool                `json:"root,omitempty"`

	Folder      string `json:"folder"`
	LogBytes    int64  `json:"log_bytes"`
	OutputBytes int64  `json:"output_bytes"`
	VolumeBytes int64  `json:"volume_bytes"` // the size of the volume that folder is on
	MostMinutes int    `json:"most_minutes"`
	// PreparedAt is when the operator had everything for this keeper ready.
	PreparedAt time.Time `json:"prepared_at,omitzero"`
	// ResumeSeconds is how long the program goes on when the way to its keeper is broken. 0 is 20 seconds.
	ResumeSeconds int `json:"resume_seconds"`
	// CheckpointSeconds is the time between two checkpoints of the changes. 0 is five minutes.
	CheckpointSeconds int `json:"checkpoint_seconds"`
}

const maxFile = 4 << 20

// ReadFile reads such a file. An unknown member is an error: it could be a rule that this keeper would
// not carry out.
func ReadFile(path string) (File, error) {
	var f File
	r, err := os.Open(path)
	if err != nil {
		return f, err
	}
	defer func() { _ = r.Close() }()
	b, err := io.ReadAll(io.LimitReader(r, maxFile+1))
	if err != nil {
		return f, err
	}
	if len(b) > maxFile {
		return f, errors.New("keeper: the file of the run is too large")
	}
	d := json.NewDecoder(bytes.NewReader(b))
	d.DisallowUnknownFields()
	if err := d.Decode(&f); err != nil {
		return f, fmt.Errorf("keeper: the file of the run: %w", err)
	}
	if _, err := d.Token(); err != io.EOF {
		return f, errors.New("keeper: something follows the file of the run")
	}
	return f, nil
}

// limits are those of the contract, with the time that a client has for its files.
func limits() run.Limits {
	l := run.DefaultLimits()
	l.Supply = filesWait
	return l
}

// PodIP stands in the addresses of a File for the pod's own address, which nobody knows before it runs.
const PodIP = "pod-ip"

// Config opens what f names. podIP is the pod's own address.
func (f File) Config(podIP string) (Config, error) {
	c := Config{
		Run: f.Run, Number: f.Number, MAC: f.MAC, Blocked: f.Blocked, Dir: f.Folder,
		ClusterPolicy: f.ClusterPolicy, Exceptions: f.Exceptions, Closed: f.Closed, SharedNode: f.SharedNode, Isolation: f.Isolation, Root: f.Root,
		LogBytes: f.LogBytes, OutputBytes: f.OutputBytes, VolumeBytes: f.VolumeBytes, MostMinutes: f.MostMinutes, Prepared: f.PreparedAt,
		Limits: limits(), Resume: link.DefaultResume,
		Walls: WallsConfig{Others: f.Walls.Others, Nodes: f.Walls.Nodes, Every: time.Duration(f.Walls.Every) * time.Second},
	}
	if f.ResumeSeconds < 0 || f.ResumeSeconds > int(link.MaxResume/time.Second) {
		return c, errors.New("keeper: resume_seconds is out of range")
	}
	if f.CheckpointSeconds < 0 || f.CheckpointSeconds > 86400 {
		return c, errors.New("keeper: checkpoint_seconds is out of range")
	}
	c.Checkpoint = time.Duration(f.CheckpointSeconds) * time.Second
	if f.ResumeSeconds > 0 {
		c.Resume = time.Duration(f.ResumeSeconds) * time.Second
	}
	var err error
	if c.Request, _, err = run.ParseRequest(f.Request); err != nil {
		return c, err
	}
	own := func(a string) (string, error) {
		host, port, err := net.SplitHostPort(a)
		if err == nil && host == PodIP {
			if net.ParseIP(podIP) == nil {
				return "", errors.New("keeper: the address of the pod is not known")
			}
			host = podIP
		}
		return net.JoinHostPort(host, port), err
	}
	for _, a := range f.Walls.Listen {
		if a, err = own(a); err != nil {
			return c, err
		}
		c.Walls.Listen = append(c.Walls.Listen, a)
	}
	if f.Walls.Canary != "" {
		if c.Walls.Canary, err = own(f.Walls.Canary); err != nil {
			return c, err
		}
	}
	if c.Guest, err = ParsePin(f.Link.Guest); err != nil {
		return c, err
	}
	if c.Walls.Probe, err = ParsePin(f.Walls.Probe); err != nil {
		return c, err
	}
	if c.Identity, err = tls.LoadX509KeyPair(f.Link.Certificate, f.Link.Key); err != nil {
		// The error can name a file, and never its content.
		return c, fmt.Errorf("keeper: the identity of the keeper: %w", err)
	}
	if f.Core.Address == "" || f.Core.Fingerprint == "" {
		return c, errors.New("keeper: the core of the cluster is not named")
	}
	forCore := c.Identity
	if f.Core.Certificate != "" || f.Core.Key != "" {
		if forCore, err = tls.LoadX509KeyPair(f.Core.Certificate, f.Core.Key); err != nil {
			return c, fmt.Errorf("keeper: the key for the core: %w", err)
		}
	}
	c.Core = intake.NewClient(f.Core.Address, forCore, f.Core.Fingerprint)
	if c.CoreHost, _, err = net.SplitHostPort(f.Core.Address); err != nil {
		return c, errors.New("keeper: the address of the core does not have its form")
	}
	c.OwnAddress, _ = netip.ParseAddr(podIP)
	users := pod.Users{
		Keeper: uint32(os.Geteuid()), Netstack: f.Helpers.Users.Netstack,
		Proxy: f.Helpers.Users.Proxy, Injector: f.Helpers.Users.Injector, Line: f.Helpers.Users.Line,
	}
	c.Connect = func(ctx context.Context) (*pod.Conns, error) { return pod.Open(ctx, f.Helpers.Folder, users) }
	listen, err := own(f.Link.Listen)
	if err != nil {
		return c, err
	}
	reports, err := own(f.Walls.Reports)
	if err != nil {
		return c, err
	}
	if c.Listener, err = net.Listen("tcp", listen); err != nil {
		return c, err
	}
	if c.Walls.Reports, err = net.Listen("tcp", reports); err != nil {
		_ = c.Listener.Close()
		return c, err
	}
	if f.Session.Listen == "" || f.Number > 1 { // a later keeper has no program to call for
		return c, nil
	}
	var ln net.Listener
	if listen, err = own(f.Session.Listen); err == nil {
		ln, err = net.Listen("tcp", listen)
	}
	if err != nil {
		_, _ = c.Listener.Close(), c.Walls.Reports.Close()
		return c, err
	}
	c.Session = session.FromCore(ln, forCore, f.Core.Fingerprint)
	return c, nil
}

// ParsePin reads a pin in the form of File.
func ParsePin(text string) (link.Pin, error) {
	var p link.Pin
	b, err := hex.DecodeString(text)
	if err != nil || len(b) != len(p) {
		return p, errors.New("keeper: a pin does not have its form")
	}
	copy(p[:], b)
	return p, nil
}

// PinText gives the pin of a certificate in the form of File.
func PinText(c *x509.Certificate) string {
	p := link.PinOf(c)
	return hex.EncodeToString(p[:])
}
