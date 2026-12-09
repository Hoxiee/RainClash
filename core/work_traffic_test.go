//go:build (linux && !android) || windows

package core

import (
	"context"
	"errors"
	"net/netip"
	"testing"

	"core/workpolicy"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/outbound"
	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/mihomo/component/trie"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel"
	D "github.com/miekg/dns"
)

func TestWorkClaimPrecedesPersonalPolicyThroughTheEngine(t *testing.T) {
	b, exit := workTrafficFixture(t)
	previousClaim, previousPolicy := tunnel.WorkClaimHook, tunnel.MetadataPolicyHook
	previousHosts := resolver.DefaultHosts
	t.Cleanup(func() {
		tunnel.WorkClaimHook, tunnel.MetadataPolicyHook = previousClaim, previousPolicy
		resolver.DefaultHosts = previousHosts
	})
	hosts := trie.New[resolver.HostValue]()
	if err := hosts.Insert("db.work.test", resolver.HostValue{IsDomain: true, Domain: "personal.example.invalid"}); err != nil {
		t.Fatal(err)
	}
	resolver.DefaultHosts = resolver.NewHosts(hosts)
	tunnel.WorkClaimHook = func(m *C.Metadata) (C.Proxy, error) { return workClaimFrom(b, m) }
	tunnel.MetadataPolicyHook = func(*C.Metadata) error {
		t.Fatal("work request reached personal routing policy")
		return workpolicy.ErrRefused
	}
	for _, opened := range []bool{false, true} {
		if opened {
			if err := b.Open(1); err != nil {
				t.Fatal(err)
			}
		}
		for _, special := range []string{"DIRECT", "GLOBAL", "personal"} {
			m := &C.Metadata{Host: "db.work.test", NetWork: C.TCP, DstPort: 443, Type: C.SOCKS5, SpecialProxy: special}
			proxy, err := tunnel.ResolveRoute(m)
			if !opened && !errors.Is(err, workpolicy.ErrRefused) || opened && (err != nil || proxy != exit.Proxy()) {
				t.Fatalf("opened %v, special %s: %v %v", opened, special, proxy, err)
			}
			if m.Host != "personal.example.invalid" || m.WorkOriginalHost != "db.work.test" {
				t.Fatalf("work identity was lost during hosts mapping: %+v", m)
			}
		}
	}
}

func TestWorkDialClassifiesAllResolvedAddressesBeforeInternalBypasses(t *testing.T) {
	b, _ := workTrafficFixture(t)
	if err := b.Open(1); err != nil {
		t.Fatal(err)
	}
	previous, previousIPv6 := resolver.DefaultResolver, resolver.DisableIPv6
	t.Cleanup(func() { resolver.DefaultResolver, resolver.DisableIPv6 = previous, previousIPv6 })
	lookup := &speedTestResolver{ips: []netip.Addr{netip.MustParseAddr("203.0.113.1"), netip.MustParseAddr("198.18.0.1")}}
	resolver.DefaultResolver, resolver.DisableIPv6 = lookup, true
	personal := adapter.NewProxy(outbound.NewDirect())
	for _, kind := range []C.Type{C.INNER, C.SOCKS5} {
		m := &C.Metadata{Host: "alias.example.invalid", NetWork: C.TCP, DstPort: 443, Type: kind, SpecialProxy: "DIRECT"}
		if _, err := checkWorkDialFrom(b, personal, m); !errors.Is(err, workpolicy.ErrRefused) {
			t.Fatalf("personal dial of a work IP via alias: %v", err)
		}
		if m.DstIP.String() != "198.18.0.1" {
			t.Fatal("the first personal answer hid a later work address")
		}
	}
	lookup.err = errors.New("configured DNS unavailable")
	m := &C.Metadata{Host: "alias.example.invalid", Type: C.INNER}
	if _, err := checkWorkDialFrom(b, personal, m); err != lookup.err {
		t.Fatalf("unclassified internal dial proceeded: %v", err)
	}
}

func workTrafficFixture(t *testing.T) (*workpolicy.Barrier, *workpolicy.WorkExit) {
	t.Helper()
	b := new(workpolicy.Barrier)
	policy, err := workpolicy.NewCoverage([]netip.Prefix{netip.MustParsePrefix("198.18.0.0/24")}, []string{"work.test"})
	if err != nil {
		t.Fatal(err)
	}
	if err := b.Seal(1, policy); err != nil {
		t.Fatal(err)
	}
	exit, err := b.Stage(1, workpolicy.Peer{
		Endpoint: netip.MustParseAddrPort("127.0.0.1:51820"), Resolver: netip.MustParseAddrPort("198.18.0.1:53"),
		Local4: netip.MustParsePrefix("198.18.0.2/32"), Allowed: []netip.Prefix{netip.MustParsePrefix("198.18.0.0/24")},
		PrivateKey: [32]byte{17}, PublicKey: [32]byte{9},
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { b.Seal(2, nil) })
	return b, exit
}

func TestWorkClaimKeepsPrivateExitAndRefusesInternalBypasses(t *testing.T) {
	b, exit := workTrafficFixture(t)
	m := &C.Metadata{Host: "db.work.test", NetWork: C.TCP, DstPort: 443, Type: C.SOCKS5}
	if _, err := workClaimFrom(b, m); !errors.Is(err, workpolicy.ErrRefused) {
		t.Fatal(err)
	}
	if err := b.Open(1); err != nil {
		t.Fatal(err)
	}
	for _, special := range []string{"", "DIRECT", "GLOBAL", "personal"} {
		m.SpecialProxy = special
		proxy, err := workClaimFrom(b, m)
		if err != nil || proxy != exit.Proxy() {
			t.Fatalf("special %q: %v %v", special, proxy, err)
		}
	}
	m.Type = C.INNER
	if _, err := workClaimFrom(b, m); !errors.Is(err, workpolicy.ErrRefused) {
		t.Fatalf("internal claim: %v", err)
	}
	m.WorkAuthorized = true
	if proxy, err := workClaimFrom(b, m); err != nil || proxy != exit.Proxy() {
		t.Fatalf("controlled probe: %v", err)
	}
	m.WorkAuthorized, m.Type = false, C.SOCKS5
	personal := adapter.NewProxy(outbound.NewDirect())
	if _, err := checkWorkDialFrom(b, personal, m); !errors.Is(err, workpolicy.ErrRefused) {
		t.Fatalf("personal dial: %v", err)
	}
	if own, err := checkWorkDialFrom(b, exit.Proxy().(*adapter.Proxy), m); !own || err != nil {
		t.Fatalf("work dial: %v", err)
	}
	m.Host, m.DstIP = "", netip.MustParseAddr("203.0.113.7")
	if proxy, err := workClaimFrom(b, m); proxy != nil || err != nil {
		t.Fatalf("personal claim: %v %v", proxy, err)
	}
}

func TestWorkDNSRefusesBeforePersonalUpstreamOrPublication(t *testing.T) {
	b, _ := workTrafficFixture(t)
	query := new(D.Msg)
	query.SetQuestion("db.work.test.", D.TypeA)
	called := false
	claimed, err := workDNSFrom(b, t.Context(), query, func(*D.Msg) error { called = true; return nil })
	if !claimed || !errors.Is(err, workpolicy.ErrRefused) || called {
		t.Fatalf("closed DNS: %v %v %v", claimed, err, called)
	}
	query.SetQuestion("personal.test.", D.TypeA)
	claimed, err = workDNSFrom(b, t.Context(), query, func(*D.Msg) error { t.Fatal("personal query was claimed"); return nil })
	if claimed || err != nil {
		t.Fatalf("personal DNS: %v %v", claimed, err)
	}
	query.Question = append(query.Question, D.Question{Name: "db.work.test.", Qtype: D.TypeA, Qclass: D.ClassINET})
	if claimed, err := workDNSFrom(b, context.Background(), query, func(*D.Msg) error { t.Fatal("mixed query published"); return nil }); !claimed || !errors.Is(err, workpolicy.ErrRefused) {
		t.Fatalf("mixed DNS: %v %v", claimed, err)
	}
}

func TestWorkUDPRejectsPersonalAndRevokedPacketSessions(t *testing.T) {
	b, _ := workTrafficFixture(t)
	m := &C.Metadata{DstIP: netip.MustParseAddr("198.18.0.1"), NetWork: C.UDP, DstPort: 443, Type: C.SOCKS5}
	if err := b.Open(1); err != nil {
		t.Fatal(err)
	}
	if err := checkWorkPacketFrom(b, m, nil); !errors.Is(err, workpolicy.ErrRefused) {
		t.Fatalf("personal packet session: %v", err)
	}
	m.DstIP = netip.MustParseAddr("203.0.113.1")
	if err := checkWorkPacketFrom(b, m, nil); err != nil {
		t.Fatalf("personal destination: %v", err)
	}
	domain := workpolicy.NewTransportDomain()
	domain.Revoke()
	m.EgressDomain = domain
	if err := checkWorkPacketFrom(b, m, nil); !errors.Is(err, workpolicy.ErrStale) {
		t.Fatalf("revoked queued packet: %v", err)
	}
}

type workPinnedAdapter struct {
	*outbound.Base
	received *C.Metadata
}

var errWorkPinned = errors.New("pinned destination reached the protocol adapter")

func (a *workPinnedAdapter) DialContext(_ context.Context, metadata *C.Metadata) (C.Conn, error) {
	a.received = metadata.Clone()
	return nil, errWorkPinned
}
func (a *workPinnedAdapter) ListenPacketContext(_ context.Context, metadata *C.Metadata) (C.PacketConn, error) {
	a.received = metadata.Clone()
	return nil, errWorkPinned
}

func TestWorkPersonalProxyReceivesTheAdmittedAddressInsteadOfRemoteDNS(t *testing.T) {
	b, _ := workTrafficFixture(t)
	if err := b.Open(1); err != nil {
		t.Fatal(err)
	}
	previousResolver, previousIPv6, previousPolicy := resolver.DefaultResolver, resolver.DisableIPv6, adapter.DialPolicyHook
	lookup := &speedTestResolver{ips: []netip.Addr{netip.MustParseAddr("203.0.113.9")}}
	resolver.DefaultResolver, resolver.DisableIPv6 = lookup, true
	adapter.DialPolicyHook = func(proxy *adapter.Proxy, metadata *C.Metadata) error {
		_, err := checkWorkDialFrom(b, proxy, metadata)
		return err
	}
	t.Cleanup(func() {
		resolver.DefaultResolver, resolver.DisableIPv6, adapter.DialPolicyHook = previousResolver, previousIPv6, previousPolicy
	})
	raw := &workPinnedAdapter{Base: outbound.NewBase(outbound.BaseOption{Name: "personal", Type: C.Socks5, UDP: true})}
	proxy := adapter.NewProxy(raw)
	for _, protocol := range []C.NetWork{C.TCP, C.UDP} {
		metadata := &C.Metadata{Host: "alias.personal.test", NetWork: protocol, Type: C.SOCKS5, DstPort: 443}
		var err error
		if protocol == C.TCP {
			_, err = proxy.DialContext(t.Context(), metadata)
		} else {
			_, err = proxy.ListenPacketContext(t.Context(), metadata)
		}
		if !errors.Is(err, errWorkPinned) {
			t.Fatal(err)
		}
		if raw.received.Host != "" || raw.received.DstIP != lookup.ips[0] || raw.received.WorkOriginalHost != metadata.Host {
			t.Fatalf("remote DNS was left available: %+v", raw.received)
		}
		if metadata.Host != "alias.personal.test" {
			t.Fatal("pinning destroyed the routing identity")
		}
	}
}
