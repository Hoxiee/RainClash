package core

import (
	"context"
	"net"

	"core/telegram"

	"github.com/metacubex/mihomo/component/egress"
)

type telegramNetwork struct {
	dial    telegram.DialFunc
	resolve telegram.ResolveFunc
	fetch   telegram.CFFetchFunc
}

func newTelegramNetwork() telegramNetwork {
	network := newCoreNetwork()
	client := network.HTTPClient()
	resolve := telegram.NewResolver(client, network.LookupHost)
	return telegramNetwork{
		dial: network.DialContext,
		resolve: func(ctx context.Context, name string) (address string) {
			_ = egress.Run(network.domain, func(live context.Context) error {
				ctx, cancel := context.WithCancel(egress.WithDomain(ctx, network.domain))
				defer cancel()
				stop := context.AfterFunc(live, cancel)
				defer stop()
				if err := network.check(net.JoinHostPort(name, "443")); err != nil {
					return err
				}
				address = resolve(ctx, name)
				return nil
			})
			return
		},
		fetch: func(ctx context.Context) (string, error) {
			return telegram.FetchCFDomains(egress.WithDomain(ctx, network.domain), client)
		},
	}
}
