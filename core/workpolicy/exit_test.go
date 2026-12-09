package workpolicy

import (
	"net/netip"
	"testing"
)

func TestWorkPeerRetainsTransportOptions(t *testing.T) {
	peer := nativePlan(1, emptyPublicCoverage(), nativeWorkCoverage()).Peer
	peer.MTU, peer.PersistentKeepalive = 1380, 25
	option, err := peer.option()
	if err != nil {
		t.Fatal(err)
	}
	if option.MTU != 1380 || option.PersistentKeepalive != 25 || len(option.Peers) != 1 {
		t.Fatal("work transport options or explicit peer were lost")
	}
	for _, invalid := range []Peer{
		func() Peer { p := peer; p.MTU = 1279; return p }(),
		func() Peer { p := peer; p.MTU = 9001; return p }(),
		func() Peer { p := peer; p.PersistentKeepalive = -1; return p }(),
		func() Peer { p := peer; p.PersistentKeepalive = 65536; return p }(),
	} {
		if _, err := invalid.option(); err == nil {
			t.Fatal("invalid work transport options accepted")
		}
	}
}

func TestPublicWorkPeerBindingCoversIdentityAndTransport(t *testing.T) {
	peer := nativePlan(1, emptyPublicCoverage(), nativeWorkCoverage()).Peer
	original, err := peer.PublicDigest()
	if err != nil {
		t.Fatal(err)
	}
	for name, change := range map[string]func(*Peer){
		"device":    func(p *Peer) { p.PrivateKey[1]++ },
		"server":    func(p *Peer) { p.PublicKey[1]++ },
		"endpoint":  func(p *Peer) { p.Endpoint = netip.MustParseAddrPort("127.0.0.1:51821") },
		"resolver":  func(p *Peer) { p.Resolver = netip.MustParseAddrPort("198.18.0.3:53") },
		"local":     func(p *Peer) { p.Local4 = netip.MustParsePrefix("198.18.0.3/32") },
		"allowed":   func(p *Peer) { p.Allowed = append([]netip.Prefix{netip.MustParsePrefix("192.0.2.0/24")}, p.Allowed...) },
		"mtu":       func(p *Peer) { p.MTU = 1380 },
		"keepalive": func(p *Peer) { p.PersistentKeepalive = 25 },
	} {
		t.Run(name, func(t *testing.T) {
			changed := peer
			change(&changed)
			binding, err := changed.PublicDigest()
			if err != nil || binding == original {
				t.Fatalf("public %s change did not change binding: %v", name, err)
			}
		})
	}
	peer.PresharedKey[1]++
	if binding, err := peer.PublicDigest(); err != nil || binding != original {
		t.Fatal("the public binding exposed a secret fingerprint")
	}
}
