package run

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"os"
	"syscall"
	"time"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// The parent of a context read (rulings S6, S7, S8). The host asks by entry id
// and number; the path comes from the accepted configureRun. The read itself
// runs in a child process with the agent's identity (contextchild.go), so a
// file the agent cannot read is not read with root's rights.

const (
	// ContextWait bounds one child. Spec is silent; the plan's brief sets 5 s.
	ContextWait = 5 * time.Second
	// ContextOutputBytes bounds the child's answer: 256 KiB as base64 and the
	// JSON around it fit.
	ContextOutputBytes = 512 * 1024
	// ContextCommand is the argument that makes the guest binary a child.
	ContextCommand = "context-read"
)

// ContextAnswer is the answer to a contextList or contextRead with the status
// and nothing else. It is nil for any other message.
func ContextAnswer(m proto.HostControl, status string) proto.GuestControl {
	switch m := m.(type) {
	case proto.ContextList:
		return proto.ContextListed{Request: m.Request, Status: status, Files: []proto.ContextListedFile{}}
	case proto.ContextRead:
		return proto.ContextData{Request: m.Request, Status: status, Data: []byte{}}
	}
	return nil
}

// Context answers a contextList or a contextRead through answer. The read
// runs in a goroutine; one at a time. Every outcome is an answer with a
// status: before configureRun or for an unknown entry notFound, while another
// read runs failed. answer is called exactly once, maybe before Context
// returns.
func (r *Runner) Context(m proto.HostControl, answer func(proto.GuestControl)) {
	var entryID string
	req := contextChildRequest{Op: contextOpList}
	switch m := m.(type) {
	case proto.ContextList:
		entryID = m.Entry
	case proto.ContextRead:
		entryID, req.Op, req.Index = m.Entry, contextOpRead, m.Index
	default:
		return
	}
	r.mu.Lock()
	if r.st < stateConfigured {
		r.mu.Unlock()
		answer(ContextAnswer(m, proto.ContextStatusNotFound))
		return
	}
	conf := r.conf
	var entry *proto.ContextFile
	for i := range conf.ContextFiles {
		if conf.ContextFiles[i].ID == entryID {
			entry = &conf.ContextFiles[i]
		}
	}
	if entry == nil {
		r.mu.Unlock()
		answer(ContextAnswer(m, proto.ContextStatusNotFound))
		return
	}
	if r.contextBusy {
		r.mu.Unlock()
		answer(ContextAnswer(m, proto.ContextStatusFailed))
		return
	}
	r.contextBusy = true
	r.mu.Unlock()

	req.Base = conf.GuestUser.Home
	if entry.Base == proto.ContextBaseWorkspace {
		req.Base = conf.MountPath
	}
	req.Path, req.Folder = entry.Path, entry.Folder
	go func() {
		out := r.contextChild(m, conf, req)
		r.mu.Lock()
		r.contextBusy = false
		r.mu.Unlock()
		answer(out)
	}()
}

// contextChild runs one child and checks its answer. Anything wrong with the
// child is failed.
func (r *Runner) contextChild(m proto.HostControl, conf proto.ConfigureRun, req contextChildRequest) proto.GuestControl {
	failed := ContextAnswer(m, proto.ContextStatusFailed)
	raw, ok := r.runContextChild(conf, req)
	if !ok {
		return failed
	}
	answer, err := decodeContextChild(raw)
	if err != nil {
		r.cfg.Log("context %s: the child's answer: %v", req.Op, err)
		return failed
	}
	var out proto.GuestControl
	switch m := m.(type) {
	case proto.ContextList:
		if answer.Size != 0 || len(answer.Data) > 0 || answer.Truncated || !namesFit(answer, req.Folder) {
			return failed
		}
		files := make([]proto.ContextListedFile, 0, len(answer.Files))
		for _, f := range answer.Files {
			files = append(files, proto.ContextListedFile{Name: f.Name, Size: f.Size})
		}
		out = proto.ContextListed{Request: m.Request, Status: answer.Status, Files: files}
	case proto.ContextRead:
		if len(answer.Files) > 0 {
			return failed
		}
		data := answer.Data
		if data == nil {
			data = []byte{}
		}
		out = proto.ContextData{Request: m.Request, Status: answer.Status, Size: answer.Size,
			Data: data, Truncated: answer.Truncated}
	}
	if err := out.Validate(); err != nil {
		r.cfg.Log("context %s: the child's answer: %v", req.Op, err)
		return failed
	}
	return out
}

// namesFit is false when a listing of a file entry is not one file without a
// name, or a listing of a folder entry has a file without one.
func namesFit(a contextChildAnswer, folder bool) bool {
	if a.Status != proto.ContextStatusOK {
		return true
	}
	if !folder {
		return len(a.Files) == 1 && a.Files[0].Name == ""
	}
	for _, f := range a.Files {
		if f.Name == "" {
			return false
		}
	}
	return true
}

// decodeContextChild decodes the child's output: one JSON object with the
// known fields only, nothing after it.
func decodeContextChild(raw []byte) (contextChildAnswer, error) {
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	var a contextChildAnswer
	if err := dec.Decode(&a); err != nil {
		return a, err
	}
	if _, err := dec.Token(); !errors.Is(err, io.EOF) {
		return a, errors.New("data after the answer")
	}
	return a, nil
}

// runContextChild starts the child with the agent's identity and an empty
// environment, gives it the request and returns its output. False when it
// could not start, wrote more than ContextOutputBytes, did not exit 0 or ran
// longer than ContextWait (it is then killed with its group).
func (r *Runner) runContextChild(conf proto.ConfigureRun, req contextChildRequest) ([]byte, bool) {
	logf := r.cfg.Log
	program := r.cfg.ContextProgram
	if program == "" {
		exe, err := os.Executable()
		if err != nil {
			logf("context %s: %v", req.Op, err)
			return nil, false
		}
		program = exe
	}
	groups, err := supplementaryGroups(r.cfg.GroupFile, conf.GuestUser.Name, uint32(conf.GuestUser.GID))
	if err != nil {
		logf("context %s: groups: %v", req.Op, err)
		return nil, false
	}
	input, err := json.Marshal(req)
	if err != nil {
		return nil, false
	}
	inR, inW, err := os.Pipe()
	if err != nil {
		return nil, false
	}
	outR, outW, err := os.Pipe()
	if err != nil {
		_ = inR.Close()
		_ = inW.Close()
		return nil, false
	}
	p, err := r.cfg.Spawner.Start(Spec{
		Path: program, Argv: []string{"aviary-guest", ContextCommand}, Dir: "/", Env: []string{},
		Stdin: inR, Stdout: outW,
		Cred: &Cred{UID: uint32(conf.GuestUser.UID), GID: uint32(conf.GuestUser.GID), Groups: groups},
	})
	_ = inR.Close()
	_ = outW.Close()
	if err != nil {
		_ = inW.Close()
		_ = outR.Close()
		logf("context %s: cannot start the child: %v", req.Op, err)
		return nil, false
	}
	go func() {
		_, _ = inW.Write(input)
		_ = inW.Close()
	}()
	type read struct{ b []byte }
	outCh := make(chan read, 1)
	go func() {
		b, _ := io.ReadAll(io.LimitReader(outR, ContextOutputBytes+1))
		outCh <- read{b}
	}()
	type exit struct {
		st  ExitStatus
		err error
	}
	waitCh := make(chan exit, 1)
	go func() {
		st, err := p.Wait()
		waitCh <- exit{st, err}
	}()

	limit := r.cfg.ContextWait
	if limit <= 0 {
		limit = ContextWait
	}
	timer := time.NewTimer(limit)
	defer timer.Stop()
	timeout := timer.C
	ok := true
	var out []byte
	gotOut, gotExit := false, false
	var ended exit
	kill := func(why string) {
		if !gotExit {
			// Take an exit that is already waiting, so a reaped child is
			// seen as reaped.
			select {
			case ended = <-waitCh:
				gotExit = true
			default:
			}
		}
		if ok {
			logf("context %s: the child %s, killed", req.Op, why)
		}
		ok = false
		killUnlessReaped(gotExit, r.cfg.Kill, p.Pid())
	}
	for !gotOut || !gotExit {
		select {
		case o := <-outCh:
			gotOut, out = true, o.b
			_ = outR.Close()
			if len(out) > ContextOutputBytes {
				kill("wrote too much")
			}
		case ended = <-waitCh:
			gotExit = true
		case <-timeout:
			timeout = nil
			kill("ran too long")
			// A process that keeps the output open must not hold this read.
			_ = outR.Close()
		}
	}
	if !ok {
		return nil, false
	}
	if ended.err != nil || ended.st.Code != 0 || ended.st.Signal != 0 {
		logf("context %s: the child ended with %+v %v", req.Op, ended.st, ended.err)
		return nil, false
	}
	return out, true
}

// killUnlessReaped sends SIGKILL to the child's process group, unless the
// child was already reaped: its pid may then be reused as another group's id,
// and this process runs as root (review finding L1). A process the child
// left behind in its group is then not killed; it runs as the agent, which
// can start processes anyway.
func killUnlessReaped(reaped bool, kill func(pgid int, sig syscall.Signal) error, pid int) {
	if reaped {
		return
	}
	_ = kill(pid, syscall.SIGKILL)
}
