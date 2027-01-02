package runs

import (
	"bytes"
	"cmp"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"errors"
	"net/netip"
	"net/url"
	"regexp"
	"slices"
	"strings"
	"time"

	corev1 "k8s.io/api/core/v1"
	apimeta "k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/log"

	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
	contract "github.com/iRavenIO/aviary/go/run"
)

// applyTo writes an object as it should be. It needs no right to read: the API server compares, and gives
// back what is there now.
func applyTo(ctx context.Context, c client.Client, obj client.Object) error {
	raw, err := runtime.DefaultUnstructuredConverter.ToUnstructured(obj)
	if err != nil {
		return err
	}
	u := &unstructured.Unstructured{Object: raw}
	unstructured.RemoveNestedField(u.Object, "status")
	unstructured.RemoveNestedField(u.Object, "metadata", "creationTimestamp")
	if err := c.Apply(ctx, client.ApplyConfigurationFromUnstructured(u), client.FieldOwner(fieldOwner), client.ForceOwnership); err != nil {
		return err
	}
	return runtime.DefaultUnstructuredConverter.FromUnstructured(u.Object, obj)
}

func config(namespace, name string, data map[string]string) *corev1.ConfigMap {
	return &corev1.ConfigMap{
		TypeMeta:   metav1.TypeMeta{APIVersion: "v1", Kind: "ConfigMap"},
		ObjectMeta: meta(namespace, name),
		Data:       data,
	}
}

func (r *Runs) createOnce(ctx context.Context, obj client.Object) error {
	return client.IgnoreAlreadyExists(r.Client.Create(ctx, obj))
}

func asJSON(v any) string {
	out, err := json.Marshal(v)
	if err != nil {
		panic(err) // every type here is a plain structure of this module
	}
	return string(out)
}

// carried refuses what no keeper of this version carries out, before the first pod. It gives the values for the
// injector: the key of each secret by its name, and the login of a private clone. Each Secret that the Run names is
// checked first, so that a person learns of a mistake in it as well. A prompt and an environment are not taken.
func (r *Runs) carried(ctx context.Context, run *v1alpha1.Run, policy *v1alpha1.ClusterPolicy) (map[string][]byte, error) {
	if asksForRoot(run.Spec) {
		if why := rootFor(run.Spec, cmp.Or(run.Status.Level, run.Spec.Level, v1alpha1.LevelVM), policy.Spec.Root); why != "" {
			return nil, refuse("not_offered", "This run asks for root in its machine. %s", why)
		}
	}
	switch stored, sealed := namesSecrets(run.Spec); {
	case (stored || sealed) && !policy.Spec.AllowsSealed():
		return nil, refuse("not_offered", "This cluster does not allow keys for runs. Its administrator decides that with the word secrets of the ClusterPolicy.")
	case stored && !policy.Spec.AllowsSecrets():
		return nil, refuse("not_offered", "This cluster takes no key from a Kubernetes Secret. Send the value sealed: name no source for the secret.")
	}
	// An escape from the machine would reach the injector on the same kernel. The login of a clone is a key too.
	in := run.Spec.Inputs
	login := in != nil && in.Files != nil && in.Files.KubernetesSecret != nil
	if (len(run.Spec.Secrets) > 0 || login) && policy.Spec.SharedNode && cmp.Or(run.Status.Level, run.Spec.Level, v1alpha1.LevelVM) != v1alpha1.LevelVM {
		return nil, refuse("not_offered", "This cluster lets a run share the kernel of a node with its keeper (sharedNode), so a run with keys or with a login for a clone needs the level vm.")
	}
	if len(run.Spec.Secrets) > 0 {
		for _, want := range run.Spec.Secrets {
			if want.Use.Slot != "" && want.Source == nil && run.Spec.Program.Kind == "agent" {
				continue // the definition of the agent names the host, and the keeper has it
			}
			// Before anything is read: the gateway sends a key to one exact host, and a run that says none gets no copy.
			if len(want.Use.Hosts) != 1 {
				return nil, refuse("not_offered", "A secret has one host.")
			}
			// The keeper refuses these shapes too, but only when the copy is there.
			if _, after, found := strings.Cut(want.Use.Format, "{secret}"); want.Use.Variable == "" || want.Use.Format != "" && (!found || after != "") {
				return nil, refuse("not_offered", "A secret names the variable that gets its placeholder, and a format has text before {secret} only.")
			}
		}
	}
	inputs, secrets, _, err := r.given(ctx, run)
	if err != nil {
		return nil, err
	}
	if len(inputs) > 0 {
		return nil, refuse("not_offered", "The keepers of this version take only keys for the gateway and the login of a clone from a Kubernetes Secret.")
	}
	return secrets, nil
}

// namesSecrets says whether the Run names a Kubernetes Secret anywhere, and whether it waits for a sealed value.
func namesSecrets(s v1alpha1.RunSpec) (stored, sealed bool) {
	for _, one := range s.Secrets {
		stored, sealed = stored || one.Source != nil, sealed || one.Source == nil
	}
	in := s.Inputs
	return stored || in != nil && (in.Prompt != nil && in.Prompt.KubernetesSecret != nil ||
		in.Environment != nil && in.Environment.KubernetesSecret != nil || in.Files != nil && in.Files.KubernetesSecret != nil), sealed
}

func inPEM(c tls.Certificate) (cert, key []byte, err error) {
	der, err := x509.MarshalPKCS8PrivateKey(c.PrivateKey)
	if err != nil {
		return nil, nil, err
	}
	return pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: c.Certificate[0]}),
		pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}), nil
}

// given reads what the Run names in Kubernetes Secrets: the prompt and the environment for the program, and the
// secrets for the injector with the hosts of each.
func (r *Runs) given(ctx context.Context, run *v1alpha1.Run) (inputs, secrets map[string][]byte, hosts map[string][]string, err error) {
	hosts = map[string][]string{}
	var keys KeySource = secretsBeside{live: r.Live, namespace: run.Namespace, seen: map[string]*corev1.Secret{}}
	inputs, secrets = map[string][]byte{}, map[string][]byte{}
	if in := run.Spec.Inputs; in != nil {
		for name, text := range map[string]*v1alpha1.TextInput{"prompt": in.Prompt, "environment": in.Environment} {
			if text == nil || text.KubernetesSecret == nil {
				continue
			}
			v, allowed, err := keys.Key(ctx, *text.KubernetesSecret)
			if err != nil {
				return nil, nil, nil, err
			}
			// The program reads these. A Secret that names hosts is for the gateway alone.
			if allowed != nil {
				return nil, nil, nil, refuse("start_failed", "The Secret %q is for requests to hosts, so it cannot be the %s.", text.KubernetesSecret.Name, name)
			}
			inputs[name] = v
		}
	}
	if in := run.Spec.Inputs; in != nil && in.Files != nil && in.Files.KubernetesSecret != nil {
		at := *in.Files.KubernetesSecret
		v, allowed, err := keys.Key(ctx, at)
		if err != nil {
			return nil, nil, nil, err
		}
		host := cloneHost(in.Files.URL)
		if host == "" || !slices.Contains(allowed, host) {
			return nil, nil, nil, refuse("start_failed", "The Secret %q does not allow the host %q of the clone.", at.Name, host)
		}
		if !loginForm.Match(v) {
			return nil, nil, nil, refuse("start_failed", "The value %q in the Secret %q is not of the form name:token, in one line.", at.Key, at.Name)
		}
		// Only this one host, whatever else the Secret allows.
		hosts[cloneKey] = []string{host}
		secrets[cloneKey] = v
	}
	for _, want := range run.Spec.Secrets {
		if want.Source == nil {
			continue
		}
		at := want.Source.KubernetesSecret
		v, allowed, err := keys.Key(ctx, at)
		if err != nil {
			return nil, nil, nil, err
		}
		if len(allowed) == 0 {
			return nil, nil, nil, refuse("start_failed", "The Secret %q names no hosts in %s.", at.Name, v1alpha1.HostsAnnotation)
		}
		for _, h := range want.Use.Hosts {
			if !slices.Contains(allowed, string(h)) {
				return nil, nil, nil, refuse("start_failed", "The Secret %q does not allow the host %q.", at.Name, h)
			}
		}
		// The injector takes no other form. Its own refusal would go with the namespace, and the run would only say
		// that its keeper was lost. The mask of the answers needs the least length.
		if len(v) < 8 || len(v) > 16384 || !keyForm.Match(v) {
			why := ""
			if bytes.ContainsAny(v, "\r\n") {
				why = " It has a line end: store the value without one."
			}
			return nil, nil, nil, refuse("start_failed", "The value %q in the Secret %q is not a key: 8 to 16384 characters of ASCII, without spaces and ends of lines.%s", at.Key, at.Name, why)
		}
		// For a slot the agent's definition has the hosts. The injector takes those that are in both.
		hosts[want.Name] = allowed
		secrets[want.Name] = v
	}
	return inputs, secrets, hosts, nil
}

// loginForm is a name and a token for the header of a request: visible ASCII, and no end of a line.
var loginForm = regexp.MustCompile(`\A[!-9;-~]+:[!-~]+\z`)

// keyForm is what a key for requests consists of: visible ASCII.
var keyForm = regexp.MustCompile(`\A[!-~]+\z`)

// cloneHost gives the host as the Secret has to name it: with the port when it is not the usual one, since
// that is another service on the same machine.
func cloneHost(address string) string {
	u, err := url.Parse(address)
	if err != nil || u.Scheme != "https" || u.User != nil {
		return ""
	}
	host := strings.TrimSuffix(strings.ToLower(u.Hostname()), ".")
	if host == "" {
		return ""
	}
	switch port := u.Port(); port {
	case "", "443":
		return host
	default:
		return host + ":" + port
	}
}

// followed writes what can change while the run lives. It gives the address of the keeper.
func (r *Runs) followed(ctx context.Context, run *v1alpha1.Run, ns string, asked []v1alpha1.GuardException) (string, error) {
	blocked, err := r.ranges(ctx)
	if err != nil {
		return "", err
	}
	// A rule without a host is refused where the keeper is told, before any pod is made.
	open, _ := needed(run.Spec, allowedExceptions(r.Config.System, asked))
	for _, p := range networkRules(ns, r.Config, blocked, open) {
		if err := applyTo(ctx, r.Client, p); err != nil {
			return "", err
		}
	}
	if err := r.publish(ctx, run); err != nil {
		return "", err
	}
	service := keeperServiceOf(ns)
	if err := applyTo(ctx, r.Client, service); err != nil {
		return "", err
	}
	if _, err := netip.ParseAddr(service.Spec.ClusterIP); err != nil {
		return "", errNoAddress
	}
	return service.Spec.ClusterIP, nil
}

// accessFile is one key that may enter, as the core reads it.
type accessFile struct {
	Name      string `json:"name"`
	PublicKey string `json:"public_key"`
	Role      string `json:"role"`
	CreatedBy string `json:"created_by"`
	// CreatedAt is the API server's time of the object, never a word of who made it.
	CreatedAt string `json:"created_at"`
	ExpiresAt string `json:"expires_at"`
}

// accesses lists the keys that may enter this run now, the newest first when there are too many. An access
// from before `from` is left out: nobody checked who made it.
func (r *Runs) accesses(ctx context.Context, run *v1alpha1.Run, from time.Time) ([]accessFile, error) {
	var list v1alpha1.RunAccessList
	if err := r.Client.List(ctx, &list, client.InNamespace(run.Namespace)); err != nil {
		return nil, err
	}
	slices.SortFunc(list.Items, func(a, b v1alpha1.RunAccess) int {
		if c := b.CreationTimestamp.Compare(a.CreationTimestamp.Time); c != 0 {
			return c
		}
		return strings.Compare(a.Name, b.Name)
	})
	out := []accessFile{}
	for i := range list.Items {
		a := &list.Items[i]
		ref := a.Spec.Run
		if ref == nil || ref.Name != run.Name || ref.UID != string(run.UID) || a.DeletionTimestamp != nil || a.CreationTimestamp.Time.Before(from) || !r.Now().Before(a.ExpiresAt()) {
			continue
		}
		if len(out) == maxAccesses {
			break
		}
		out = append(out, accessFile{
			Name: a.Name, PublicKey: a.Spec.PublicKey, Role: a.Spec.Role, CreatedBy: a.Spec.CreatedBy,
			CreatedAt: a.CreationTimestamp.UTC().Format(time.RFC3339),
			ExpiresAt: a.ExpiresAt().UTC().Format(time.RFC3339),
		})
	}
	return out, nil
}

// publish tells the core which keeper speaks for the run and who may read
// it. The core has no right on any kind of the cluster; it reads this in the system's namespace.
func (r *Runs) publish(ctx context.Context, run *v1alpha1.Run) error {
	list := []accessFile{}
	from, err := r.since(ctx)
	var open *NotHeld
	switch {
	case errors.As(err, &open):
		// Nobody can say who made an access now. So nobody enters until the rule is back.
		log.FromContext(ctx).Error(err, "no access is given")
	case err != nil:
		return err
	default:
		if list, err = r.accesses(ctx, run, from); err != nil {
			return err
		}
	}
	address, err := r.liveCalls(ctx, run)
	if err != nil {
		return err
	}
	return applyTo(ctx, r.Client, config(r.Config.System, systemRunPrefix+string(run.UID), map[string]string{"run.json": aboutRun(run, list, address)}))
}

// liveCalls is where the core reaches the run's program: the session port of its first keeper, by the service of the
// run. Empty for a run without one. A later keeper has no program to call for.
func (r *Runs) liveCalls(ctx context.Context, run *v1alpha1.Run) (string, error) {
	k := run.Status.Keeper
	if k == nil || k.Number > firstKeeper || run.Status.EndedAt != nil || run.Status.Namespace == "" {
		return "", nil
	}
	// The operator may apply a service and not read it. The answer has its address.
	service := keeperServiceOf(run.Status.Namespace)
	if err := applyTo(ctx, r.Client, service); err != nil {
		return "", err
	}
	if _, err := netip.ParseAddr(service.Spec.ClusterIP); err != nil {
		return "", nil
	}
	return hostPort(service.Spec.ClusterIP, SessionPort), nil
}

// aboutEnd is what `run.json` says of an end that the keeper told.
type aboutEnd struct {
	LogWhole bool `json:"log_whole"`
}

type aboutUpload struct {
	Bytes  int64           `json:"bytes"`
	Digest v1alpha1.Digest `json:"digest"`
}

// AboutRun is what the core reads about a run that nobody enters.
func AboutRun(run *v1alpha1.Run) string { return aboutRun(run, []accessFile{}, "") }

func aboutRun(run *v1alpha1.Run, list []accessFile, address string) string {
	about := struct {
		ID        v1alpha1.RunID `json:"id"`
		UID       string         `json:"uid"`
		CreatedBy string         `json:"created_by"`
		CreatedAt string         `json:"created_at"`
		// Request and CreatedBy are signed by the core with the keys of the run.
		Request v1alpha1.Digest `json:"request_digest,omitempty"`
		// StartBefore and StartOnce are for the core, which decides about the start.
		StartBefore string `json:"start_before,omitempty"`
		StartOnce   string `json:"start_once,omitempty"`
		Keeper      int32  `json:"keeper,omitempty"`
		KeeperKey   string `json:"keeper_key,omitempty"`
		// KeeperAddress is where the keeper takes the live calls, and Files the upload that the request declares.
		KeeperAddress string       `json:"keeper_address,omitempty"`
		Files         *aboutUpload `json:"files,omitempty"`
		// Run is what the core shows to clients.
		Run    json.RawMessage `json:"run"`
		Access []accessFile    `json:"access"`
		// End is there when the end of the run is the word of its keeper.
		End *aboutEnd `json:"keeper_end,omitempty"`
	}{ID: run.Status.ID, UID: string(run.UID), CreatedBy: run.Spec.CreatedBy, Request: run.Spec.RequestDigest,
		CreatedAt: run.CreationTimestamp.UTC().Format(time.RFC3339), Access: list, StartOnce: run.Spec.StartOnce}
	if before := run.Spec.StartBefore; before != nil {
		about.StartBefore = before.UTC().Format(time.RFC3339)
	}
	// A request that does not fit the contract is refused elsewhere. Its run is shown as far as it goes.
	request, _, _ := requestOf(run.Spec)
	shown := described(run, request)
	about.Run = []byte(asJSON(shown))
	if len(about.Run) > mostShown && len(shown.Program.Argv) > 0 {
		// Too large a ConfigMap would not be written, and a key that may no longer enter would stay in the old one.
		shown.Program.Argv = []string{"(too long to show)"}
		about.Run = []byte(asJSON(shown))
	}
	if k := run.Status.Keeper; k != nil {
		about.Keeper, about.KeeperKey, about.KeeperAddress = k.Number, string(k.Key), address
	}
	if in := run.Spec.Inputs; in != nil && in.Files != nil && in.Files.Kind == contract.KindArchive {
		about.Files = &aboutUpload{Bytes: in.Files.Bytes, Digest: in.Files.Digest}
	}
	if c := apimeta.FindStatusCondition(run.Status.Conditions, v1alpha1.KeeperWord); c != nil {
		about.End = &aboutEnd{LogWhole: c.Status == metav1.ConditionTrue}
	}
	return asJSON(about)
}
