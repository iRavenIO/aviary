package cluster

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/go/core"
	"github.com/iRavenIO/aviary/go/record"
)

// folderAccount is where a pod finds the token of its account and the certificate of the API server.
const folderAccount = "/var/run/secrets/kubernetes.io/serviceaccount"

// Kube is the place on a cluster, by the API server and with the rights of the account aviary-core:
//
//	configmaps            get, list, create      in the core's namespace
//	configmaps core-keys  update
//	runaccesses           get, list
type Kube struct {
	server, namespace, token string
	http                     *http.Client
}

// InCluster gives the place of the pod that this program runs in.
func InCluster(namespace string) (*Kube, error) {
	host, port := os.Getenv("KUBERNETES_SERVICE_HOST"), os.Getenv("KUBERNETES_SERVICE_PORT")
	if host == "" || port == "" {
		return nil, errors.New("cluster: this program runs in no pod: KUBERNETES_SERVICE_HOST and KUBERNETES_SERVICE_PORT are not set")
	}
	return NewKube("https://"+net.JoinHostPort(host, port), namespace, folderAccount)
}

// NewKube gives a place by the address of the API server. account is a folder with the files token and ca.crt.
func NewKube(server, namespace, account string) (*Kube, error) {
	if !objectName(namespace) {
		return nil, fmt.Errorf("cluster: %q is no namespace", namespace)
	}
	ca, err := os.ReadFile(filepath.Join(account, "ca.crt"))
	if err != nil {
		return nil, fmt.Errorf("cluster: the certificate of the API server: %w", err)
	}
	roots := x509.NewCertPool()
	if !roots.AppendCertsFromPEM(ca) {
		return nil, errors.New("cluster: ca.crt has no certificate")
	}
	k := &Kube{server: strings.TrimSuffix(server, "/"), namespace: namespace, token: filepath.Join(account, "token")}
	if !strings.HasPrefix(k.server, "https://") {
		return nil, errors.New("cluster: the address of the API server begins with https://")
	}
	if _, err := k.bearer(); err != nil {
		return nil, err
	}
	k.http = &http.Client{
		Timeout: 15 * time.Second,
		// A token follows no redirect.
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: roots, MinVersion: tls.VersionTLS13},
			TLSHandshakeTimeout: 10 * time.Second, IdleConnTimeout: time.Minute, ForceAttemptHTTP2: true},
	}
	return k, nil
}

// bearer reads the token each time: the kubelet puts a new one there before the old one ends.
func (k *Kube) bearer() (string, error) {
	token, err := os.ReadFile(k.token)
	if err != nil {
		return "", fmt.Errorf("cluster: the token of the account: %w", err)
	}
	text := strings.TrimSpace(string(token))
	if text == "" || strings.ContainsAny(text, "\r\n") {
		return "", errors.New("cluster: the token of the account cannot be read")
	}
	return text, nil
}

// refused is an answer of the API server that is no success. It is told to the person who runs the core.
type refused struct {
	status        int
	what, message string
}

func (r *refused) Error() string {
	if r.status == http.StatusForbidden {
		return "cluster: the account of the core lacks a right: " + r.what + ": " + r.message
	}
	return fmt.Sprintf("cluster: %s: the API server answered %d: %s", r.what, r.status, r.message)
}

func is(err error, status int) bool {
	var r *refused
	return errors.As(err, &r) && r.status == status
}

// mostAnswer is the most bytes of one answer of the API server that are read.
const mostAnswer = 64 << 20

func (k *Kube) do(ctx context.Context, method, path string, query url.Values, body, into any) error {
	var content io.Reader
	if body != nil {
		text, err := json.Marshal(body)
		if err != nil {
			return err
		}
		content = bytes.NewReader(text)
	}
	address := k.server + path
	if len(query) > 0 {
		address += "?" + query.Encode()
	}
	request, err := http.NewRequestWithContext(ctx, method, address, content)
	if err != nil {
		return err
	}
	token, err := k.bearer()
	if err != nil {
		return err
	}
	request.Header.Set("Authorization", "Bearer "+token)
	request.Header.Set("Accept", "application/json")
	if body != nil {
		request.Header.Set("Content-Type", "application/json")
	}
	response, err := k.http.Do(request)
	if err != nil {
		return err
	}
	defer func() { _ = response.Body.Close() }()
	text, err := io.ReadAll(io.LimitReader(response.Body, mostAnswer+1))
	if err != nil {
		return err
	}
	if len(text) > mostAnswer {
		return errors.New("cluster: an answer of the API server is too long")
	}
	if response.StatusCode/100 != 2 {
		var status struct {
			Message string `json:"message"`
		}
		_ = json.Unmarshal(text, &status)
		return &refused{response.StatusCode, method + " " + path, cut(status.Message, 300)}
	}
	return json.Unmarshal(text, into)
}

func cut(text string, most int) string {
	if len(text) > most {
		text = strings.ToValidUTF8(text[:most], "")
	}
	return text
}

type meta struct {
	Name            string            `json:"name,omitempty"`
	Namespace       string            `json:"namespace,omitempty"`
	ResourceVersion string            `json:"resourceVersion,omitempty"`
	Labels          map[string]string `json:"labels,omitempty"`
	Annotations     map[string]string `json:"annotations,omitempty"`
	Continue        string            `json:"continue,omitempty"`
}

type configMap struct {
	APIVersion string            `json:"apiVersion"`
	Kind       string            `json:"kind"`
	Metadata   meta              `json:"metadata"`
	Data       map[string]string `json:"data,omitempty"`
}

func (k *Kube) maps(name string) string {
	path := "/api/v1/namespaces/" + k.namespace + "/configmaps"
	if name != "" {
		path += "/" + name
	}
	return path
}

// own reads the ConfigMap of the core. Nil: it is not there. The API server has said so: no other error means it.
func (k *Kube) own(ctx context.Context) (*configMap, error) {
	var out configMap
	err := k.do(ctx, http.MethodGet, k.maps(mapCore), nil, nil, &out)
	if is(err, http.StatusNotFound) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	if out.Metadata.Name != mapCore || out.Metadata.ResourceVersion == "" {
		return nil, errors.New("cluster: the API server gave another object than the one that was asked for")
	}
	return &out, nil
}

// markIn gives the mark that a ConfigMap has. One without a mark was not written by a core, or somebody took the
// mark out. That is not the same as a place where no core ever was.
func markIn(m *configMap) ([]byte, error) {
	if m == nil {
		return nil, nil
	}
	text, there := m.Data[memberMark]
	if !there || text == "" {
		return nil, fmt.Errorf("cluster: the ConfigMap %s has no %s: somebody has changed it", mapCore, memberMark)
	}
	return []byte(text), nil
}

// Load is part of [core.Marks].
func (k *Kube) Load(ctx context.Context) ([]byte, error) {
	m, err := k.own(ctx)
	if err != nil {
		return nil, err
	}
	return markIn(m)
}

// tries is how often a write begins again because somebody else wrote another member of the same object.
const tries = 5

// Save is part of [core.Marks]. The version of the object makes the comparison and the write one step.
func (k *Kube) Save(ctx context.Context, old, next []byte) error {
	return k.change(ctx, func(m *configMap) error {
		now, err := markIn(m)
		if err != nil {
			return err
		}
		if (now == nil) != (old == nil) || !bytes.Equal(now, old) {
			return core.ErrMarkMoved
		}
		return nil
	}, memberMark, string(next))
}

// Publish is part of [Source].
func (k *Kube) Publish(ctx context.Context, keys []record.PublicKey) error {
	text, err := keysText(keys)
	if err != nil {
		return err
	}
	return k.change(ctx, func(m *configMap) error {
		if m == nil {
			return errNoMark
		}
		return nil
	}, memberKeys, text)
}

var errNoMark = errors.New("cluster: the keys are shown after the mark is written, and there is none")

// change sets one member of the core's ConfigMap when check allows it, and leaves the others as they are.
func (k *Kube) change(ctx context.Context, check func(*configMap) error, member, value string) error {
	for range tries {
		m, err := k.own(ctx)
		if err != nil {
			return err
		}
		if err := check(m); err != nil {
			return err
		}
		if m == nil {
			m = &configMap{APIVersion: "v1", Kind: "ConfigMap", Metadata: meta{Name: mapCore, Namespace: k.namespace}, Data: map[string]string{member: value}}
			err = k.do(ctx, http.MethodPost, k.maps(""), nil, m, &configMap{})
		} else if m.Data[member] == value {
			return nil
		} else {
			m.APIVersion, m.Kind = "v1", "ConfigMap"
			if m.Data == nil {
				m.Data = map[string]string{}
			}
			m.Data[member] = value
			err = k.do(ctx, http.MethodPut, k.maps(mapCore), nil, m, &configMap{})
		}
		if !is(err, http.StatusConflict) {
			return err
		}
	}
	return fmt.Errorf("cluster: the ConfigMap %s changes all the time", mapCore)
}

// keysText is the form that the operator reads.
func keysText(keys []record.PublicKey) (string, error) {
	type one struct {
		Alg   string `json:"alg"`
		KeyID string `json:"key_id"`
	}
	list := []one{}
	for _, key := range keys {
		list = append(list, one{strings.ToUpper(key.Algorithm()), key.ID()})
	}
	text, err := json.Marshal(list)
	return string(text), err
}

// pageSize keeps one answer below the limit: a run has up to 500 accesses.
const pageSize = "50"

// each goes over a list, page by page. When the list changes too much in between, the API server says so (410), and
// the caller reads again the next time.
func (k *Kube) each(ctx context.Context, path string, take func(json.RawMessage) error) error {
	query := url.Values{"limit": {pageSize}}
	for {
		var page struct {
			Metadata meta              `json:"metadata"`
			Items    []json.RawMessage `json:"items"`
		}
		if err := k.do(ctx, http.MethodGet, path, query, nil, &page); err != nil {
			return err
		}
		for _, item := range page.Items {
			if err := take(item); err != nil {
				return err
			}
		}
		if page.Metadata.Continue == "" {
			return nil
		}
		query.Set("continue", page.Metadata.Continue)
	}
}

// Read is part of [Source].
func (k *Kube) Read(ctx context.Context) (Raw, error) {
	out := Raw{Maps: map[string]map[string]string{}}
	err := k.each(ctx, k.maps(""), func(item json.RawMessage) error {
		var m configMap
		if err := json.Unmarshal(item, &m); err != nil {
			return err
		}
		if m.Metadata.Name == mapPlace || strings.HasPrefix(m.Metadata.Name, mapRun) {
			out.Maps[m.Metadata.Name] = m.Data
		}
		return nil
	})
	if err != nil {
		return Raw{}, err
	}
	err = k.each(ctx, "/apis/aviary.iraven.io/v1alpha1/namespaces/"+k.namespace+"/runaccesses", func(item json.RawMessage) error {
		out.Accesses = append(out.Accesses, item)
		return nil
	})
	if err != nil {
		return Raw{}, err
	}
	return out, nil
}
