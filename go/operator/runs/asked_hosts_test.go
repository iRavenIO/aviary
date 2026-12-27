package runs

import (
	"net/netip"
	"strings"
	"testing"

	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"

	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
)

func listing(rules string) v1alpha1.RunSpec {
	return v1alpha1.RunSpec{Settings: map[string]apiextensionsv1.JSON{keyAllow: {Raw: []byte(rules)}}}
}

var forge = []v1alpha1.GuardException{{Host: "git.example.com", Port: 3000, Reason: "our forge"}}

// A rule of the list may be a text or an object with its host.
func TestTheHostOfARuleObject(t *testing.T) {
	got, err := needed(listing(`["other.example.com",{"id":"git","host":"git.example.com","port":3000}]`), forge)
	if err != nil || len(got) != 1 || got[0].Port != 3000 {
		t.Errorf("%+v %v", got, err)
	}
	if _, err := needed(listing(`[{"id":"nowhere","port":3000}]`), forge); err == nil || !strings.Contains(err.Error(), `"nowhere"`) {
		t.Errorf("a rule without a host: %v", err)
	}
}

// A run that needs an exception and more closed addresses than the gateway takes is refused before a pod is made.
func TestTooManyClosedAddresses(t *testing.T) {
	r := &v1alpha1.Run{Spec: listing(`["git.example.com"]`)}
	r.Spec.Program.Kind, r.Spec.Program.Argv = "command", []v1alpha1.Argument{"true"}
	r.Spec.Interaction, r.Spec.Life = "none", "task"
	facts := Facts{Exceptions: forge}
	for i := range mostClosed + 1 {
		a := netip.AddrFrom4([4]byte{10, byte(i >> 16), byte(i >> 8), byte(i)})
		facts.Closed = append(facts.Closed, netip.PrefixFrom(a, 32))
	}
	_, err := newRunFile(Config{System: system}, r, facts)
	if err == nil || !strings.Contains(err.Error(), "stay closed") {
		t.Errorf("too many addresses: %v", err)
	}
	facts.Closed = facts.Closed[:mostClosed]
	if _, err := newRunFile(Config{System: system}, r, facts); err != nil {
		t.Error("at the limit:", err)
	}
}
