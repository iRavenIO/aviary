package intake

import (
	"bytes"
	"context"
	"crypto/sha512"
	"crypto/tls"
	"encoding/hex"
	"errors"
	"fmt"
	"hash"
	"io"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/go/core/session"
	"github.com/iRavenIO/aviary/go/record"
)

// Client is a keeper's end of the wire. It sends one request at a time for each call and tries nothing
// again: the keeper decides when, after [Client.Hello] told it where to go on. An error that is no [Fault]
// leaves open whether the core did what was asked.
type Client struct {
	base string
	http *http.Client
}

// NewClient gives a client for the core at an address of the form host:port. own is the key of the keeper, whose pin
// the operator gave to the core. fingerprint is the one of the core's seal keys, from the operator too: a core
// that does not prove it gets nothing.
func NewClient(address string, own tls.Certificate, fingerprint string) *Client {
	dialer := &net.Dialer{Timeout: 10 * time.Second}
	return &Client{base: "https://" + address + "/v1/", http: &http.Client{
		Transport:     session.Client{Own: own, Fingerprint: fingerprint}.Transport(dialer.DialContext, perKeeper),
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}}
}

// Close closes the connections that nobody uses.
func (c *Client) Close() { c.http.CloseIdleConnections() }

func (c *Client) do(ctx context.Context, method, path string, body io.Reader) (*http.Response, error) {
	request, err := http.NewRequestWithContext(ctx, method, c.base+path, body)
	if err != nil {
		return nil, err
	}
	// A body that a reader gives cannot be sent twice, so the library does not do it behind our back.
	request.GetBody = nil
	response, err := c.http.Do(request)
	if err != nil {
		return nil, err
	}
	if response.StatusCode == http.StatusOK {
		return response, nil
	}
	value, err := read(response)
	if err != nil {
		return nil, fmt.Errorf("intake: the core answered %s: %w", response.Status, err)
	}
	fault, err := faultOf(value)
	if err != nil {
		return nil, fmt.Errorf("intake: the core answered %s in no known form", response.Status)
	}
	return nil, fault
}

func read(response *http.Response) (record.Value, error) {
	defer func() { _ = response.Body.Close() }()
	text, err := io.ReadAll(io.LimitReader(response.Body, maxAnswer+1))
	if err != nil {
		return record.Value{}, err
	}
	return record.Parse(text, maxAnswer)
}

func (c *Client) ask(ctx context.Context, method, path string, body io.Reader) (record.Value, error) {
	response, err := c.do(ctx, method, path, body)
	if err != nil {
		return record.Value{}, err
	}
	return read(response)
}

func (c *Client) post(ctx context.Context, path string, body []byte, err error) (record.Value, error) {
	if err != nil {
		return record.Value{}, err
	}
	return c.ask(ctx, http.MethodPost, path, bytes.NewReader(body))
}

// Hello begins, and begins again after a break.
func (c *Client) Hello(ctx context.Context, hello Hello) (Welcome, error) {
	body, err := hello.bytes()
	value, err := c.post(ctx, "hello", body, err)
	if err != nil {
		return Welcome{}, err
	}
	return welcomeOf(value)
}

// ErrTooLarge: the batch is over a limit of the wire. Send fewer items. When it is one item alone, a loss
// goes in its place.
var ErrTooLarge = errors.New("intake: the batch is too large")

// Send gives items to the core and waits until it has them.
func (c *Client) Send(ctx context.Context, batch Batch) (Taken, error) {
	body, err := batch.bytes()
	if err == nil && (len(body) > MaxBatch || len(batch.Items) > MaxItems) {
		err = ErrTooLarge
	}
	value, err := c.post(ctx, "items", body, err)
	if err != nil {
		return Taken{}, err
	}
	return takenOf(value)
}

// PutBody sends the body of an event. It has to be there before the event that names it, or the record says
// that it is missing.
func (c *Client) PutBody(ctx context.Context, sha256 string, content io.Reader) error {
	_, err := c.ask(ctx, http.MethodPut, "bodies/"+url.PathEscape(sha256), stream(content))
	return err
}

func filePath(kind, name string) string {
	return "files/" + url.PathEscape(kind) + "?" + url.Values{"name": {name}}.Encode()
}

// PutFile sends a result or a state.
func (c *Client) PutFile(ctx context.Context, kind, name string, content io.Reader) (File, error) {
	value, err := c.ask(ctx, http.MethodPut, filePath(kind, name), stream(content))
	if err != nil {
		return File{}, err
	}
	return fileOf(value)
}

// stream hides what kind of reader it is, so that every body goes in chunks and a short one is no whole one.
func stream(content io.Reader) io.Reader { return struct{ io.Reader }{content} }

// Files lists the uploads, the states and the results of the run.
func (c *Client) Files(ctx context.Context) ([]File, error) {
	value, err := c.ask(ctx, http.MethodGet, "files", nil)
	if err != nil {
		return nil, err
	}
	return filesOf(value)
}

// OpenFile reads a state. The content is whole and right only when the reader came to io.EOF.
func (c *Client) OpenFile(ctx context.Context, kind, name string) (io.ReadCloser, error) {
	response, err := c.do(ctx, http.MethodGet, filePath(kind, name), nil)
	if err != nil {
		return nil, err
	}
	return &checked{from: response.Body, sum: sha512.New384(), want: response.Header.Get("Aviary-SHA384"), size: -1}, nil
}

// OpenUpload reads what a client sent into the run of this keeper. name, size and digest are those that the request of the
// run declares, with `sha384:` before the digest. The core gives nothing else under the name, and the content is whole and
// right only when the reader came to io.EOF.
func (c *Client) OpenUpload(ctx context.Context, name string, size int64, digest string) (io.ReadCloser, error) {
	path, bare, err := uploadPath(name, size, digest)
	if err != nil {
		return nil, err
	}
	response, err := c.do(ctx, http.MethodGet, path, nil)
	if err != nil {
		return nil, err
	}
	out := &checked{from: response.Body, sum: sha512.New384(), want: bare, size: size}
	if text := response.Header.Get(session.ActorHeader); text != "" {
		if out.by, err = session.ActorOf(text); err != nil {
			return nil, errors.Join(err, response.Body.Close())
		}
	}
	return out, nil
}

// SenderOf says who sent the upload that OpenUpload gave, for the record that it came into the run. False: the core does not
// know it.
func SenderOf(upload io.ReadCloser) (record.Actor, bool) {
	c, ok := upload.(*checked)
	if !ok || c.by.ID == "" {
		return record.Actor{}, false
	}
	return c.by, true
}

// DropUpload tells the core that the machine has the upload, so that it takes it away. The core refuses it before the start
// marker, since the client may still ask. Without this call the upload goes when the run ends.
func (c *Client) DropUpload(ctx context.Context, name string, size int64, digest string) error {
	path, _, err := uploadPath(name, size, digest)
	if err != nil {
		return err
	}
	_, err = c.ask(ctx, http.MethodDelete, path, nil)
	return err
}

func uploadPath(name string, size int64, digest string) (path, bare string, err error) {
	bare, ok := strings.CutPrefix(digest, "sha384:")
	if !ok || !isSHA384(bare) || size < 0 {
		return "", "", errors.New("intake: an upload is asked for with its size and its digest")
	}
	query := url.Values{"name": {name}, "sha384": {bare}, "size": {strconv.FormatInt(size, 10)}}
	return "files/" + FileUpload + "?" + query.Encode(), bare, nil
}

// checked holds a content against its digest.
type checked struct {
	from io.ReadCloser
	sum  hash.Hash
	want string
	by   record.Actor
	// size is how many bytes may still come. Below 0: nobody said it.
	size int64
}

var errOther = errors.New("intake: the file is not the one that the core named")

func (c *checked) Read(into []byte) (int, error) {
	n, err := c.from.Read(into)
	_, _ = c.sum.Write(into[:n])
	if c.size >= 0 {
		if int64(n) > c.size {
			return 0, errOther // so that nobody fills a disk with it before its digest is known
		}
		c.size -= int64(n)
	}
	if err == io.EOF && hex.EncodeToString(c.sum.Sum(nil)) != c.want {
		return n, errOther
	}
	return n, err
}

func (c *checked) Close() error { return c.from.Close() }

// SignKeys gives a statement of the core about the public keys of the run, for the clients of the run. Its
// form is the one of the package runkey.
func (c *Client) SignKeys(ctx context.Context, request KeyRequest) ([]byte, error) {
	body, err := request.bytes()
	value, err := c.post(ctx, "keys", body, err)
	if err != nil {
		return nil, err
	}
	return value.Canonical()
}
