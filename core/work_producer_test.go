//go:build (linux && !android) || windows

package core

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"path/filepath"
	"runtime"
	"sync/atomic"
	"testing"
	"time"

	"core/workpolicy"

	"github.com/metacubex/mihomo/common/utils"
	"github.com/metacubex/mihomo/component/egress"
	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/mihomo/component/resource"
	"github.com/metacubex/mihomo/listener/inner"
)

func TestWorkSpeedTestChecksSystemDNSAndRetainsTransportGeneration(t *testing.T) {
	oldResolver, oldIPv6 := resolver.SystemResolver, resolver.DisableIPv6
	lookup := &speedTestResolver{ips: []netip.Addr{
		netip.MustParseAddr("192.0.2.1"), netip.MustParseAddr("198.18.0.1"),
	}}
	resolver.SystemResolver, resolver.DisableIPv6 = lookup, true
	t.Cleanup(func() { resolver.SystemResolver, resolver.DisableIPv6 = oldResolver, oldIPv6 })
	domain := workpolicy.NewTransportDomain(func(_, address string) error {
		host, _, err := net.SplitHostPort(address)
		if err != nil {
			return err
		}
		if host == "corp.example" || host == "198.18.0.1" {
			return workpolicy.ErrRefused
		}
		return nil
	})
	t.Cleanup(domain.Revoke)
	transport, err := newSpeedTestTransport(egress.WithDomain(t.Context(), domain),
		SpeedTestParams{Direct: true, UseSystemDNS: true})
	if err != nil {
		t.Fatal(err)
	}
	defer transport.close()
	if _, err := transport.dial(t.Context(), "tcp", "corp.example:443"); !errors.Is(err, workpolicy.ErrRefused) || lookup.calls.Load() != 0 {
		t.Fatalf("work name reached system DNS: calls=%d, error=%v", lookup.calls.Load(), err)
	}
	if _, _, err := transport.listenUDP(t.Context(), "alias.example:443"); !errors.Is(err, workpolicy.ErrRefused) || lookup.calls.Load() != 1 {
		t.Fatalf("UDP accepted a work address from DNS: calls=%d, error=%v", lookup.calls.Load(), err)
	}
	domain.Revoke()
	if _, err := transport.dial(t.Context(), "tcp", "alias.example:443"); !errors.Is(err, workpolicy.ErrStale) || lookup.calls.Load() != 1 {
		t.Fatalf("retired speed test resolved a new address: calls=%d, error=%v", lookup.calls.Load(), err)
	}
}

func workProducerDomains(t *testing.T) (*workpolicy.TransportDomain, *workpolicy.TransportDomain) {
	t.Helper()
	old, fresh := workpolicy.NewTransportDomain(), workpolicy.NewTransportDomain()
	previous := desktopTransports.Swap(old)
	t.Cleanup(func() {
		desktopTransports.Store(previous)
		old.Revoke()
		fresh.Revoke()
	})
	return old, fresh
}

func TestWorkProviderRefreshCannotReacquireTheNextTransportGeneration(t *testing.T) {
	old, fresh := workProducerDomains(t)
	previousTunnel := inner.GetTunnel()
	inner.New(nil)
	t.Cleanup(func() { inner.New(previousTunnel) })
	var requests atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		requests.Add(1)
		io.WriteString(w, "provider payload")
	}))
	defer server.Close()
	vehicle := func() *resource.HTTPVehicle {
		return resource.NewHTTPVehicle(server.URL, "", "DIRECT", nil, time.Second, 1024,
			resource.WithFallbackURLs("work-test", []string{server.URL + "/fallback"}))
	}
	stale := vehicle()
	if payload, _, err := stale.Read(t.Context(), utils.HashType{}); err != nil || string(payload) != "provider payload" {
		t.Fatalf("initial provider fetch: %q %v", payload, err)
	}
	old.Revoke()
	desktopTransports.Store(fresh)
	if _, _, err := stale.Read(t.Context(), utils.HashType{}); !errors.Is(err, workpolicy.ErrStale) {
		t.Fatalf("retired provider refreshed through the new generation: %v", err)
	}
	if requests.Load() != 1 {
		t.Fatal("a retired refresh or fallback reached the endpoint")
	}
	if _, _, err := vehicle().Read(t.Context(), utils.HashType{}); err != nil || requests.Load() != 2 {
		t.Fatalf("new provider fetch: requests=%d, %v", requests.Load(), err)
	}
}

func TestWorkSubscriptionBypassRetainsItsTransportGeneration(t *testing.T) {
	old, fresh := workProducerDomains(t)
	previousResolver, previousIPv6 := resolver.SystemResolver, resolver.DisableIPv6
	lookup := &speedTestResolver{ips: []netip.Addr{netip.MustParseAddr("127.0.0.1")}}
	resolver.SystemResolver, resolver.DisableIPv6 = lookup, true
	t.Cleanup(func() { resolver.SystemResolver, resolver.DisableIPv6 = previousResolver, previousIPv6 })
	server := httptest.NewServer(http.NotFoundHandler())
	defer server.Close()
	stale, err := bypassSubscriptionConnector()
	if err != nil {
		t.Fatal(err)
	}
	connection, err := stale.DialContext(t.Context(), "tcp", server.Listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	connection.Close()
	lookupsBeforeRetirement := lookup.calls.Load()
	old.Revoke()
	desktopTransports.Store(fresh)
	if connection, err := stale.DialContext(t.Context(), "tcp", server.Listener.Addr().String()); !errors.Is(err, workpolicy.ErrStale) {
		if connection != nil {
			connection.Close()
		}
		t.Fatalf("retired subscription connector redialed: %v", err)
	}
	if connection, err := stale.DialContext(t.Context(), "tcp", "retired.example.invalid:443"); !errors.Is(err, workpolicy.ErrStale) {
		if connection != nil {
			connection.Close()
		}
		t.Fatalf("retired connector performed a DNS lookup: %v", err)
	}
	if lookup.calls.Load() != lookupsBeforeRetirement {
		t.Fatal("retired subscription sent a new DNS query")
	}
	current, err := bypassSubscriptionConnector()
	if err != nil {
		t.Fatal(err)
	}
	connection, err = current.DialContext(t.Context(), "tcp", server.Listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	connection.Close()
}

func TestWorkProviderRetirementWaitsForParserAndFencesLaterCallbacks(t *testing.T) {
	old, fresh := workProducerDomains(t)
	entered, release, revoked := make(chan struct{}), make(chan struct{}), make(chan struct{})
	var updates atomic.Int32
	fetcher := resource.NewFetcher("work-parser", 0, resource.NewFileVehicle(filepath.Join(t.TempDir(), "provider")), nil,
		func(data []byte) (string, error) { close(entered); <-release; return string(data), nil },
		func(string) { updates.Add(1) })
	defer fetcher.Close()
	parsed := make(chan error, 1)
	go func() { _, _, err := fetcher.SideUpdate([]byte("first")); parsed <- err }()
	<-entered
	go func() { old.Revoke(); close(revoked) }()
	deadline := time.After(time.Second)
	for {
		if errors.Is(old.Run(func(context.Context) error { return nil }), workpolicy.ErrStale) {
			break
		}
		select {
		case <-deadline:
			t.Fatal("retirement did not start")
		default:
			runtime.Gosched()
		}
	}
	select {
	case <-revoked:
		t.Fatal("retirement completed before the parser callback")
	default:
	}
	close(release)
	if err := <-parsed; err != nil {
		t.Fatal(err)
	}
	<-revoked
	desktopTransports.Store(fresh)
	if _, _, err := fetcher.SideUpdate([]byte("second")); !errors.Is(err, workpolicy.ErrStale) {
		t.Fatalf("retired parse: %v", err)
	}
	if _, err := fetcher.Initial(); !errors.Is(err, workpolicy.ErrStale) {
		t.Fatalf("retired initial load: %v", err)
	}
	if updates.Load() != 1 {
		t.Fatalf("published %d updates", updates.Load())
	}
}

func TestWorkTelegramNetworkCannotReacquireTransportOrResolveAfterRetirement(t *testing.T) {
	old, fresh := workProducerDomains(t)
	network := newTelegramNetwork()
	server := httptest.NewServer(http.NotFoundHandler())
	defer server.Close()
	connection, err := network.dial(t.Context(), "tcp", server.Listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	connection.Close()
	if got := network.resolve(t.Context(), "127.0.0.1"); got != "127.0.0.1" {
		t.Fatalf("initial resolve: %q", got)
	}
	old.Revoke()
	desktopTransports.Store(fresh)
	if connection, err := network.dial(t.Context(), "tcp", server.Listener.Addr().String()); !errors.Is(err, workpolicy.ErrStale) {
		if connection != nil {
			connection.Close()
		}
		t.Fatalf("retired Telegram redial: %v", err)
	}
	if got := network.resolve(t.Context(), "127.0.0.1"); got != "" {
		t.Fatalf("retired resolver published %q", got)
	}
	if _, err := network.fetch(t.Context()); !errors.Is(err, workpolicy.ErrStale) {
		t.Fatalf("retired CF refresh: %v", err)
	}
}
