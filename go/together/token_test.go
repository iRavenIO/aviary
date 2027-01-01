//go:build envtest

package together

import (
	"context"
	"errors"
	"net"
	"net/http"
	"net/netip"
	"os"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/client"
	"github.com/iRavenIO/aviary/go/operator/relay"
	"github.com/iRavenIO/aviary/go/run"
	authenticationv1 "k8s.io/api/authentication/v1"
	corev1 "k8s.io/api/core/v1"
	discoveryv1 "k8s.io/api/discovery/v1"
	rbacv1 "k8s.io/api/rbac/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	"k8s.io/client-go/rest"
	kube "sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/envtest"
)

// lines keeps what a program wrote.
type lines struct {
	mu   sync.Mutex
	text strings.Builder
}

func (l *lines) Write(b []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.text.Write(b)
}

func (l *lines) all() []string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return strings.Fields(l.text.String())
}

// theRelay is the real relay, with a count of the ways it opened and a means to cut them.
type theRelay struct {
	relay.Relay
	mu    sync.Mutex
	lines []net.Conn
}

func (r *theRelay) opened() int {
	r.mu.Lock()
	defer r.mu.Unlock()
	return len(r.lines)
}

func (r *theRelay) cut() {
	r.mu.Lock()
	defer r.mu.Unlock()
	for _, line := range r.lines {
		_ = line.Close()
	}
}

// TestASessionOnAnAPIServerOutlivesItsToken: a person follows a run through the proxy of a real API server. The token that opened
// the sessions ends. They live on and carry bytes both ways; a new connection needs a new token, and nothing of the
// output is lost or doubled over the break. What ends a session is the access, and not the token.
//
// The shortest token lives ten minutes. With AVIARY_TIMING the test waits for its end, and else it takes the account of the
// token away, which the API server refuses in the same way.
func TestASessionOnAnAPIServerOutlivesItsToken(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	never := false // never the cluster of a kubeconfig
	env := &envtest.Environment{UseExistingCluster: &never}
	env.ControlPlane.GetAPIServer().Configure().Set("authorization-mode", "RBAC")
	admin, err := env.Start()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = env.Stop() })
	scheme := runtime.NewScheme()
	if err := clientgoscheme.AddToScheme(scheme); err != nil {
		t.Fatal(err)
	}
	root := must[kube.Client](t)(kube.New(admin, kube.Options{Scheme: scheme}))
	create := func(o kube.Object) {
		t.Helper()
		if err := root.Create(ctx, o); err != nil {
			t.Fatalf("%T %s: %v", o, o.GetName(), err)
		}
	}

	p, m := beginMade(t, nil, "/bin/sh", "-c", `i=0; while [ $i -lt 20000 ]; do i=$((i+1)); echo $i; sleep 0.1; done`)
	look := p.core.shown(m.about)
	p.core.tell(strings.Replace(m.about, "{", `{"keeper_address":"`+m.session+`",`, 1))
	eventually(t, "a run that is running", func() bool { return look().State == run.Running })

	// The relay at an address of this machine: the API server passes nothing on to a loopback address.
	way := &theRelay{Relay: relay.Relay{System: system, Most: 20, MostEach: 20, MostClient: 20,
		From: []netip.Prefix{netip.MustParsePrefix("0.0.0.0/0"), netip.MustParsePrefix("::/0")}}}
	way.Dial = func(ctx context.Context, network, address string) (net.Conn, error) {
		if address != "core."+system+".svc:8443" {
			return nil, errors.New("no such service: " + address)
		}
		line, err := new(net.Dialer).DialContext(ctx, network, p.core.calls)
		if err == nil {
			way.mu.Lock()
			way.lines = append(way.lines, line)
			way.mu.Unlock()
		}
		return line, err
	}
	probe, err := net.Dial("udp", "192.0.2.1:9") // it sends nothing and finds the address of this machine
	if err != nil {
		t.Skip("this machine has no address but its loopback one: ", err)
	}
	here := probe.LocalAddr().(*net.UDPAddr).IP.String()
	_ = probe.Close()
	listener := must[net.Listener](t)(net.Listen("tcp", net.JoinHostPort(here, "0")))
	server := &http.Server{Handler: way, ReadHeaderTimeout: time.Minute}
	go func() { _ = server.Serve(listener) }()
	t.Cleanup(func() { _ = server.Close() })
	port := int32(listener.Addr().(*net.TCPAddr).Port) //nolint:gosec // a port
	for _, name := range []string{system, "team"} {
		create(&corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: name}})
	}
	create(&corev1.Service{ObjectMeta: metav1.ObjectMeta{Namespace: system, Name: "relay"},
		Spec: corev1.ServiceSpec{Ports: []corev1.ServicePort{{Name: "session", Port: 8080}}}})
	// The API server passes a request on to the address of a pod only.
	pod := &corev1.Pod{ObjectMeta: metav1.ObjectMeta{Namespace: system, Name: "relay-0"}, Spec: corev1.PodSpec{Containers: []corev1.Container{{Name: "relay", Image: "x"}}}}
	create(pod)
	pod.Status = corev1.PodStatus{Phase: corev1.PodRunning, PodIP: here, PodIPs: []corev1.PodIP{{IP: here}}}
	if err := root.Status().Update(ctx, pod); err != nil {
		t.Fatal(err)
	}
	named, tcp, ready := "session", corev1.ProtocolTCP, true
	create(&discoveryv1.EndpointSlice{ObjectMeta: metav1.ObjectMeta{Namespace: system, Name: "relay-1", Labels: map[string]string{discoveryv1.LabelServiceName: "relay"}},
		AddressType: discoveryv1.AddressTypeIPv4, Endpoints: []discoveryv1.Endpoint{{Addresses: []string{here}, Conditions: discoveryv1.EndpointConditions{Ready: &ready},
			TargetRef: &corev1.ObjectReference{Kind: "Pod", Namespace: system, Name: pod.Name}}},
		Ports: []discoveryv1.EndpointPort{{Name: &named, Protocol: &tcp, Port: &port}}})

	create(&rbacv1.Role{ObjectMeta: metav1.ObjectMeta{Namespace: system, Name: "session"}, Rules: []rbacv1.PolicyRule{
		{APIGroups: []string{""}, Resources: []string{"services/proxy"}, ResourceNames: []string{"relay:session"}, Verbs: []string{"get"}}}})
	// account makes somebody who may use the relay, and writes the token that the place reads.
	account := func(name string) {
		t.Helper()
		who := &corev1.ServiceAccount{ObjectMeta: metav1.ObjectMeta{Namespace: "team", Name: name}}
		create(who)
		create(&rbacv1.RoleBinding{ObjectMeta: metav1.ObjectMeta{Namespace: system, Name: name}, Subjects: []rbacv1.Subject{{Kind: "ServiceAccount", Namespace: "team", Name: name}},
			RoleRef: rbacv1.RoleRef{APIGroup: rbacv1.GroupName, Kind: "Role", Name: "session"}})
		seconds := int64(600)
		token := &authenticationv1.TokenRequest{Spec: authenticationv1.TokenRequestSpec{ExpirationSeconds: &seconds}}
		if err := root.SubResource("token").Create(ctx, who, token); err != nil {
			t.Fatal(err)
		}
		write(t, p.core.folder+"/token", []byte(token.Status.Token))
	}
	account("first")
	began := time.Now()

	write(t, p.core.folder+"/api.pem", admin.CAData)
	public := must[string](t)(client.NewKeyFile(p.core.folder + "/person.pem"))
	p.core.public = append(p.core.public, public)
	p.core.tell(strings.Replace(m.about, "{", `{"keeper_address":"`+m.session+`",`, 1))
	place := client.Place{Relay: strings.TrimSuffix(admin.Host, "/") + "/api/v1/namespaces/" + system + "/services/relay:session/proxy",
		KeyFile: p.core.folder + "/person.pem", CAFile: p.core.folder + "/api.pem", TokenFile: p.core.folder + "/token",
		Fingerprint: p.core.fingerprint, IdentityFile: p.core.folder + "/identity.json"}
	person := must[*client.Client](t)(place.Open())
	defer person.Close()
	get := func(c *client.Client) error {
		ctx, stop := context.WithTimeout(ctx, 30*time.Second)
		defer stop()
		_, err := c.Get(ctx, runID)
		return err
	}
	for err = get(person); err != nil; err = get(person) {
		if time.Since(began) > 20*time.Second {
			_, said, _ := api{must[*http.Client](t)(rest.HTTPClientFor(admin)), strings.TrimSuffix(admin.Host, "/")}.Do(ctx, http.MethodGet,
				"/api/v1/namespaces/"+system+"/services/relay:session/proxy/core", nil)
			t.Fatalf("no session through the API server: %v; the server says %s", err, said)
		}
		time.Sleep(time.Second)
	}

	out := &lines{}
	following, stopped := context.WithCancel(ctx)
	defer stopped()
	over := make(chan error, 1)
	stream := person.NewStream(runID, client.Output{Stdout: out, Stderr: out})
	go func() {
		// As aviary-run does it: an error ends one try, and the next one goes on where it was.
		for {
			if err := stream.Follow(following); err == nil || following.Err() != nil || client.Final(err) {
				over <- err
				return
			}
			time.Sleep(time.Second)
		}
	}()
	moves := func(what string) {
		t.Helper()
		before := len(out.all())
		eventually(t, what, func() bool { return len(out.all()) > before+10 })
	}
	moves("the output of the run")
	before := way.opened()

	// The end of the token. fresh says what a new connection hears.
	fresh := func() error {
		c := must[*client.Client](t)(place.Open())
		defer c.Close()
		return get(c)
	}
	if os.Getenv("AVIARY_TIMING") == "" {
		if err := root.Delete(ctx, &corev1.ServiceAccount{ObjectMeta: metav1.ObjectMeta{Namespace: "team", Name: "first"}}); err != nil {
			t.Fatal(err)
		}
	}
	for refused := false; !refused; {
		if time.Since(began) > 15*time.Minute {
			t.Fatal("the token is still good")
		}
		var no *client.Error
		refused = errors.As(fresh(), &no) && no.Status == http.StatusUnauthorized
		if err := get(person); err != nil { // the session stays in use
			t.Fatal("the session ended before its token: ", err)
		}
		time.Sleep(5 * time.Second)
	}
	t.Logf("the API server refused the token after %s", time.Since(began).Round(time.Second))
	opened := way.opened()
	moves("output over the session whose token has ended")
	if err := get(person); err != nil {
		t.Error("the open session takes no question any more:", err)
	}
	if way.opened() != opened || opened < before {
		t.Errorf("the client opened %d new ways", way.opened()-opened)
	}

	// The connections break. The client comes back with the token that its caller wrote.
	way.cut()
	time.Sleep(500 * time.Millisecond)
	account("second")
	moves("output after a break")
	if err := get(person); err != nil {
		t.Error("after the break:", err)
	}
	got := out.all()
	for i, one := range got {
		if i > 0 && one != strconv.Itoa(i+1) {
			t.Fatalf("line %d is %s, after %s", i+1, one, strings.Join(got[max(0, i-3):i], " "))
		}
	}
	if !stream.Whole() {
		t.Error("the stream says that bytes are lost")
	}

	// The access is taken away: that ends the open session too.
	p.core.public = slices.DeleteFunc(p.core.public, func(one string) bool { return one == public })
	taken := time.Now()
	p.core.tell(strings.Replace(m.about, "{", `{"keeper_address":"`+m.session+`",`, 1))
	eventually(t, "the end of the session", func() bool {
		n := len(out.all())
		time.Sleep(2 * time.Second)
		return len(out.all()) == n
	})
	t.Logf("without its access the session ended after %s", time.Since(taken).Round(time.Second))
	if err := get(person); err == nil {
		t.Error("a key without an access is heard")
	}
	stopped()
	<-over
}
