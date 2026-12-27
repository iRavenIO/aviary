package main

import (
	"bytes"
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"regexp"
	"strings"

	"github.com/iRavenIO/aviary/go/client"
	"github.com/iRavenIO/aviary/go/core/front"
	"github.com/iRavenIO/aviary/go/record"
)

// mostValue is the longest key that the gateway takes.
const mostValue = 16384

// errSecretLine repeats nothing of the command line: somebody may have written the value there.
var errSecretLine = wrongf("secret is: set <name> --host <host> [--replace], remove <name>, or rights <name>; the value is never an argument")

var namespaceForm = regexp.MustCompile(`^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$`)

// input is where `secret set` reads the value. A test has its own.
var input = os.Stdin

// secret is `aviary-run secret`.
func (c *command) secret(ctx context.Context, args []string) (int, error) {
	var host string
	var replace bool
	flags := flag.NewFlagSet("secret", flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	flags.StringVar(&c.place, "place", os.Getenv("AVIARY_PLACE"), "")
	flags.BoolVar(&c.json, "json", false, "")
	flags.StringVar(&host, "host", "", "")
	flags.BoolVar(&replace, "replace", false, "")
	// Options stand before and after the words.
	var words []string
	for {
		if err := flags.Parse(args); errors.Is(err, flag.ErrHelp) {
			c.screen.answer("%s", strings.TrimSuffix(usage, "\n"))
			return exitGood, nil
		} else if err != nil {
			return exitUsage, errSecretLine
		}
		if flags.NArg() == 0 {
			break
		}
		words, args = append(words, flags.Arg(0)), flags.Args()[1:]
	}
	c.screen.json = c.json
	if len(words) != 2 || words[0] != "set" && (host != "" || replace) || words[0] == "set" && host == "" && !replace {
		return exitUsage, errSecretLine
	}
	verb, name := words[0], words[1]
	if verb != "set" && verb != "remove" && verb != "rights" {
		return exitUsage, errSecretLine
	}
	if !front.SecretName(name) {
		return exitUsage, wrongf("the name of a secret has small letters, digits, - and points")
	}
	if c.place == "" {
		return exitUsage, wrongf("give the file of the place with --place or in AVIARY_PLACE")
	}
	place, err := client.ReadPlace(c.place)
	if err != nil {
		return exitUsage, wrong{err}
	}
	if !namespaceForm.MatchString(place.Namespace) {
		return exitUsage, wrongf("only a place of a cluster keeps secrets: its file names api and namespace")
	}
	if verb == "rights" {
		c.rights(name, place.Namespace)
		return exitGood, nil
	}
	if c.Client, err = place.Open(); err != nil {
		return exitUsage, wrong{err}
	}
	answer := map[string]any{"secret": name, "namespace": place.Namespace}
	if verb == "remove" {
		if err := c.RemoveSecret(ctx, name); err != nil {
			return exitUnavailable, err
		}
		if c.json {
			answer["removed"] = true
			c.screen.object(answer)
		} else {
			c.screen.answer("The secret %s is removed from %s. A run that has its copy goes on.", name, place.Namespace)
		}
		return exitGood, nil
	}
	value, err := readValue(ctx, input, c.screen.err)
	if err != nil {
		return exitFailed, err
	}
	defer clear(value)
	if replace {
		err = c.ReplaceSecret(ctx, name, host, value)
	} else {
		err = c.SetSecret(ctx, name, host, value)
	}
	if errors.Is(err, front.ErrSecretThere) {
		return exitUnavailable, fmt.Errorf("the secret %s is there already and was left as it is; --replace changes the value of one that aviary-run made", name)
	}
	if err != nil {
		return exitUnavailable, err
	}
	switch {
	case c.json:
		answer["replaced"] = replace
		if host != "" {
			answer["host"] = host
		}
		c.screen.object(answer)
	case replace:
		c.screen.answer("The secret %s has a new value. New runs take it; a run that is alive keeps the old one.", name)
	default:
		c.screen.answer("The secret %s is stored in %s, for %s.\nAviary may read it when the owner of the namespace allows it once:\n  aviary-run secret rights %s --place %s | kubectl apply -f -",
			name, place.Namespace, host, name, word(c.place))
	}
	return exitGood, nil
}

var plainWord = regexp.MustCompile(`^[A-Za-z0-9_./-]+$`)

// word writes a text as one word of a shell.
func word(text string) string {
	if plainWord.MatchString(text) {
		return text
	}
	return record.Show("'" + strings.ReplaceAll(text, "'", `'\''`) + "'")
}

// rights prints what lets the operator read this one Secret, and changes nothing. Both names are checked, so they hold
// nothing that would end a text of YAML.
func (c *command) rights(name, namespace string) {
	role := "aviary-key-" + name
	if c.json {
		meta := map[string]string{"name": role, "namespace": namespace}
		c.screen.object(map[string]any{"apiVersion": "v1", "kind": "List", "items": []any{
			map[string]any{"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "Role", "metadata": meta,
				"rules": []any{map[string]any{"apiGroups": []string{""}, "resources": []string{"secrets"}, "resourceNames": []string{name}, "verbs": []string{"get"}}}},
			map[string]any{"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "RoleBinding", "metadata": meta,
				"roleRef":  map[string]string{"apiGroup": "rbac.authorization.k8s.io", "kind": "Role", "name": role},
				"subjects": []any{map[string]string{"kind": "ServiceAccount", "name": "aviary-operator", "namespace": "aviary-system"}}},
		}})
		return
	}
	c.screen.answer(`apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: %[1]q, namespace: %[2]q}
rules:
  - {apiGroups: [""], resources: ["secrets"], resourceNames: [%[3]q], verbs: ["get"]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: %[1]q, namespace: %[2]q}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: %[1]q}
subjects:
  - {kind: ServiceAccount, name: "aviary-operator", namespace: "aviary-system"}`, role, namespace, name)
}

// readValue reads a key from a terminal without an echo, or from what is piped in. No error of it holds a byte of what
// was read.
func readValue(ctx context.Context, from *os.File, prompt io.Writer) ([]byte, error) {
	// Before the echo goes off, so that no signal ends the program while it is off.
	stopped := make(chan os.Signal, 1)
	signal.Notify(stopped, stops...)
	defer signal.Stop(stopped)
	restore, terminal, err := hide(from)
	if err != nil {
		return nil, errors.New("the echo of the terminal cannot be turned off, so nothing was read; give the value on standard input")
	}
	if terminal {
		defer func() {
			restore()
			_, _ = fmt.Fprintln(prompt)
		}()
		_, _ = fmt.Fprint(prompt, "Value (not shown): ")
	} else {
		// Nothing to put back: a signal does what it does elsewhere.
		signal.Stop(stopped)
	}
	type read struct {
		value []byte
		err   error
	}
	done := make(chan read, 1)
	go func() {
		var r read
		if terminal {
			r.value, r.err = typed(from)
		} else {
			r.value, r.err = piped(from)
		}
		done <- r
	}()
	select {
	case r := <-done:
		return r.value, r.err
	case <-ctx.Done():
	case <-stopped:
	}
	return nil, errors.New("interrupted: nothing was stored")
}

var errRead = errors.New("the value could not be read: nothing was stored")

// piped reads all of a file or a pipe, and takes one end of a line from its end.
func piped(from io.Reader) ([]byte, error) {
	// One buffer, so that no copy of the value is left behind.
	all := make([]byte, mostValue+3)
	n, err := io.ReadFull(from, all)
	if err != nil && !errors.Is(err, io.EOF) && !errors.Is(err, io.ErrUnexpectedEOF) {
		clear(all)
		return nil, errRead
	}
	return bytes.TrimSuffix(bytes.TrimSuffix(all[:n], []byte("\n")), []byte("\r")), nil
}

// typed reads a line from a terminal that gives each byte as it is typed: a terminal that collects the line itself
// cuts a long one short without a word.
func typed(from io.Reader) ([]byte, error) {
	line := make([]byte, 0, mostValue+1)
	var some [256]byte
	defer clear(some[:])
	for {
		n, err := from.Read(some[:])
		for _, b := range some[:n] {
			switch b {
			case '\n', '\r':
				return line, nil
			case 4: // Ctrl-D
				clear(line)
				return nil, errors.New("nothing was stored: end the value with Enter")
			case 8, 127:
				line = line[:max(len(line)-1, 0)]
			case 21: // Ctrl-U
				line = line[:0]
			default:
				if len(line) > mostValue {
					clear(line)
					return nil, errors.New("the value is too long: nothing was stored")
				}
				line = append(line, b)
			}
		}
		if err != nil || n == 0 {
			clear(line)
			return nil, errRead
		}
	}
}
