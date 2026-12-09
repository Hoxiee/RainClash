package core

import (
	"context"
	"net"
	"net/http"
	"time"

	"github.com/metacubex/mihomo/component/dialer"
	"github.com/metacubex/mihomo/component/egress"
	"github.com/metacubex/mihomo/component/resolver"
	C "github.com/metacubex/mihomo/constant"
)

func networkEffect[T any](run func() (T, error)) (value T, err error) {
	domain := egress.Snapshot()
	err = egress.Run(domain, func(context.Context) error {
		value, err = run()
		return err
	})
	return
}

type coreNetwork struct {
	domain   egress.Domain
	resolver resolver.Resolver
	dialer   dialer.Dialer
}

func newCoreNetwork() *coreNetwork {
	dns := resolver.SystemResolver
	return &coreNetwork{domain: egress.Snapshot(), resolver: dns, dialer: dialer.NewDialer(dialer.WithResolver(dns))}
}

func (n *coreNetwork) check(address string) error {
	metadata, err := probeMetadata(address)
	if err != nil {
		return err
	}
	metadata.Type, metadata.EgressDomain = C.INNER, n.domain
	_, err = checkWorkDial(nil, metadata)
	return err
}

func (n *coreNetwork) DialContext(ctx context.Context, network, address string) (connection net.Conn, err error) {
	err = egress.Run(n.domain, func(context.Context) error {
		if err := n.check(address); err != nil {
			return err
		}
		connection, err = n.dialer.DialContext(egress.WithDomain(ctx, n.domain), network, address)
		return err
	})
	return
}

func (n *coreNetwork) LookupHost(ctx context.Context, name string) ([]string, error) {
	ips, err := resolver.LookupIPWithResolver(egress.WithDomain(ctx, n.domain), name, n.resolver)
	values := make([]string, len(ips))
	for i, ip := range ips {
		values[i] = ip.String()
	}
	return values, err
}

func (n *coreNetwork) HTTPClient() *http.Client {
	return &http.Client{Transport: &http.Transport{DialContext: n.DialContext, DisableKeepAlives: true, TLSHandshakeTimeout: 10 * time.Second}}
}

type coreHTTPTransport struct{}

func (coreHTTPTransport) RoundTrip(request *http.Request) (*http.Response, error) {
	return newCoreNetwork().HTTPClient().Transport.RoundTrip(request)
}
