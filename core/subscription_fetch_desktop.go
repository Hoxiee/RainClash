//go:build !android

package core

import (
	"context"
	"errors"
	"net"

	"github.com/metacubex/mihomo/component/dialer"
	"github.com/metacubex/mihomo/component/resolver"
)

type desktopSubscriptionConnector struct{ dialer dialer.Dialer }

func init() {
	bypassSubscriptionConnector = func() (subscriptionConnector, error) {
		systemResolver := resolver.SystemResolver
		if systemResolver == nil {
			return nil, errors.New("system DNS resolver unavailable")
		}
		return desktopSubscriptionConnector{dialer.NewDialer(
			dialer.WithFallbackBind(true),
			dialer.WithResolver(systemResolver),
		)}, nil
	}
}

func (connector desktopSubscriptionConnector) DialContext(
	ctx context.Context,
	network string,
	address string,
) (net.Conn, error) {
	return connector.dialer.DialContext(ctx, network, address)
}
