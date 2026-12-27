package runs

import (
	"context"
	"net/netip"
	"slices"
	"strings"

	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/util/intstr"
)

var linkLocal = []netip.Prefix{netip.MustParsePrefix("169.254.0.0/16"), netip.MustParsePrefix("fe80::/10")}

// ranges gives what no run may reach: what the administrator named, link-local addresses (the metadata
// service of a cloud among them), and the addresses and pod ranges of every node there is now.
func (r *Runs) ranges(ctx context.Context) ([]netip.Prefix, error) {
	var nodes corev1.NodeList
	if err := r.Client.List(ctx, &nodes); err != nil {
		return nil, err
	}
	out := slices.Concat(r.Config.Ranges, r.Config.APIServer, linkLocal)
	for _, node := range nodes.Items {
		for _, text := range append(slices.Clone(node.Spec.PodCIDRs), node.Spec.PodCIDR) {
			if p, err := netip.ParsePrefix(text); err == nil {
				out = append(out, p)
			}
		}
		for _, a := range node.Status.Addresses {
			if ip, err := netip.ParseAddr(a.Address); err == nil {
				out = append(out, netip.PrefixFrom(ip, ip.BitLen()))
			}
		}
	}
	for i := range out {
		out[i] = netip.PrefixFrom(out[i].Addr().Unmap(), out[i].Bits()).Masked()
	}
	slices.SortFunc(out, func(a, b netip.Prefix) int {
		if c := a.Addr().Compare(b.Addr()); c != 0 {
			return c
		}
		return a.Bits() - b.Bits()
	})
	return slices.Compact(out), nil
}

func meta(namespace, name string) metav1.ObjectMeta {
	return metav1.ObjectMeta{Namespace: namespace, Name: name}
}

func part(name string) *metav1.LabelSelector {
	return &metav1.LabelSelector{MatchLabels: map[string]string{PartLabel: name}}
}

func wall() *metav1.LabelSelector {
	return &metav1.LabelSelector{MatchLabels: map[string]string{WallLabel: WallMachine}}
}

func tcp(ports ...int32) []networkingv1.NetworkPolicyPort {
	return onPorts(corev1.ProtocolTCP, ports...)
}

func onPorts(protocol corev1.Protocol, ports ...int32) []networkingv1.NetworkPolicyPort {
	var out []networkingv1.NetworkPolicyPort
	for _, p := range ports {
		number := intstr.FromInt32(p)
		out = append(out, networkingv1.NetworkPolicyPort{Protocol: &protocol, Port: &number})
	}
	return out
}

func rule(name, forPart string) *networkingv1.NetworkPolicy {
	out := &networkingv1.NetworkPolicy{
		TypeMeta: metav1.TypeMeta{APIVersion: "networking.k8s.io/v1", Kind: "NetworkPolicy"},
		Spec: networkingv1.NetworkPolicySpec{
			PolicyTypes: []networkingv1.PolicyType{networkingv1.PolicyTypeIngress, networkingv1.PolicyTypeEgress},
		},
	}
	out.Name = name
	if forPart != "" {
		out.Spec.PodSelector = *part(forPart)
	}
	return out
}

// networkRules are the third wall: the pod of the program reaches the
// link of its keeper and nothing else, and nobody reaches it. Nobody enters a keeper from outside: aviary-keeper has no
// session yet.
func networkRules(namespace string, cfg Config, blocked []netip.Prefix, exceptions []v1alpha1.GuardException) []*networkingv1.NetworkPolicy {
	all := rule("closed", "")

	// For the machine and for the probe, which has to stand behind the same rule.
	agent := rule("machine", "")
	agent.Spec.PodSelector = *wall()
	agent.Spec.Egress = []networkingv1.NetworkPolicyEgressRule{{
		To: []networkingv1.NetworkPolicyPeer{{PodSelector: part(PartKeeper)}}, Ports: tcp(LinkPort),
	}}

	probe := rule("probe", PartProbe)
	probe.Spec.PolicyTypes = []networkingv1.PolicyType{networkingv1.PolicyTypeEgress}
	probe.Spec.Egress = []networkingv1.NetworkPolicyEgressRule{{
		To: []networkingv1.NetworkPolicyPeer{{PodSelector: part(PartKeeper)}}, Ports: tcp(ReportsPort),
	}}

	keeper := rule("keeper", PartKeeper)
	keeper.Spec.Ingress = []networkingv1.NetworkPolicyIngressRule{
		{From: []networkingv1.NetworkPolicyPeer{{PodSelector: part(PartAgent)}}, Ports: tcp(LinkPort)},
		// The live calls come from the core, by its namespace and its part together.
		{From: []networkingv1.NetworkPolicyPeer{corePeer(cfg)}, Ports: tcp(SessionPort)},
		// Open on this side, so that only the rule of the machine can be what stops a try.
		{From: []networkingv1.NetworkPolicyPeer{{PodSelector: wall()}}, Ports: tcp(WallPort, CanaryPort)},
		{From: []networkingv1.NetworkPolicyPeer{{PodSelector: part(PartProbe)}}, Ports: tcp(ReportsPort)},
	}
	var outside []networkingv1.NetworkPolicyPeer
	for _, all := range []string{"0.0.0.0/0", "::/0"} {
		block := &networkingv1.IPBlock{CIDR: all}
		for _, p := range blocked {
			if p.Bits() == 0 || p.Addr().Is4() != (all == "0.0.0.0/0") {
				continue
			}
			block.Except = append(block.Except, p.String())
		}
		outside = append(outside, networkingv1.NetworkPolicyPeer{IPBlock: block})
	}
	dns := networkingv1.NetworkPolicyPeer{NamespaceSelector: &metav1.LabelSelector{
		MatchLabels: map[string]string{corev1.LabelMetadataName: metav1.NamespaceSystem},
	}}
	keeper.Spec.Egress = []networkingv1.NetworkPolicyEgressRule{
		{To: outside},
		// The core takes the records of the run. Nothing else of the system's namespace is open.
		{To: []networkingv1.NetworkPolicyPeer{corePeer(cfg)}, Ports: tcp(RecordsPort)},
		{To: []networkingv1.NetworkPolicyPeer{dns}, Ports: append(onPorts(corev1.ProtocolUDP, 53), tcp(53)...)},
	}
	// A rule of the cluster knows no host names. It opens the port of an exception, and the injector's
	// guard lets only the named host through.
	inside := opened(cfg, blocked)
	var ports []int32
	for _, e := range exceptions {
		if !slices.Contains(ports, e.Port) {
			ports = append(ports, e.Port)
		}
	}
	if len(ports) > 0 && len(inside) > 0 {
		keeper.Spec.Egress = append(keeper.Spec.Egress, networkingv1.NetworkPolicyEgressRule{To: inside, Ports: tcp(ports...)})
	}
	out := []*networkingv1.NetworkPolicy{all, agent, probe, keeper}
	for _, p := range out {
		p.Namespace = namespace
	}
	return out
}

// closedOf are the addresses of blocked that no exception opens: the API server, link-local and every single address,
// such as that of a node.
func closedOf(cfg Config, blocked []netip.Prefix) []netip.Prefix {
	out := slices.Concat(cfg.APIServer, linkLocal)
	for _, p := range blocked {
		if p.IsSingleIP() {
			out = append(out, p)
		}
	}
	slices.SortFunc(out, func(a, b netip.Prefix) int {
		if c := a.Addr().Compare(b.Addr()); c != 0 {
			return c
		}
		return a.Bits() - b.Bits()
	})
	return slices.Compact(out)
}

func corePeer(cfg Config) networkingv1.NetworkPolicyPeer {
	return networkingv1.NetworkPolicyPeer{
		NamespaceSelector: &metav1.LabelSelector{MatchLabels: map[string]string{corev1.LabelMetadataName: cfg.System}},
		PodSelector:       part(PartCore),
	}
}

// opened are the ranges in which the port of an exception is open: those that the administrator named for
// pods, services and nodes. The API server and every single address, such as that of a node, stay closed.
func opened(cfg Config, blocked []netip.Prefix) []networkingv1.NetworkPolicyPeer {
	var out []networkingv1.NetworkPolicyPeer
	within := func(p, all netip.Prefix) bool { return p.Bits() >= all.Bits() && all.Contains(p.Addr()) }
	for _, o := range cfg.Ranges {
		o = o.Masked()
		if o.IsSingleIP() || slices.ContainsFunc(cfg.APIServer, func(p netip.Prefix) bool { return within(o, p.Masked()) }) {
			continue
		}
		block := &networkingv1.IPBlock{CIDR: o.String()}
		for _, p := range blocked {
			if within(p, o) && (p.IsSingleIP() || slices.ContainsFunc(cfg.APIServer, func(a netip.Prefix) bool { return a.Masked() == p })) {
				block.Except = append(block.Except, p.String())
			}
		}
		out = append(out, networkingv1.NetworkPolicyPeer{IPBlock: block})
	}
	return out
}

// allowedExceptions leaves out what no exception may name: the API server, the namespace of the system,
// and an address in place of a name. The definition of the kind refuses these too; this holds for an object
// that is older than the definition, and for each way to write a name.
func allowedExceptions(system string, asked []v1alpha1.GuardException) []v1alpha1.GuardException {
	out := []v1alpha1.GuardException{}
	for _, e := range asked {
		labels := strings.Split(strings.TrimRight(strings.ToLower(string(e.Host)), "."), ".")
		name := "." + strings.Join(labels, ".") + "."
		last := labels[len(labels)-1]
		// Behind these ports is a kubelet, and a keeper gets no way to one.
		if e.Port == kubeletPort || e.Port == 10255 || len(labels) < 2 || last == "" || last[0] >= '0' && last[0] <= '9' ||
			strings.Contains(name, "."+system+".") || strings.Contains(name, ".kubernetes.default.") {
			continue
		}
		e.Host = v1alpha1.Host(strings.Join(labels, "."))
		out = append(out, e)
	}
	return out
}
