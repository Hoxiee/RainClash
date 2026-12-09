//go:build (linux && !android) || windows

package core

import (
	"context"
	"errors"
	"net/netip"
	"reflect"

	"core/sitelock"
	"core/workpolicy"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/component/egress"
	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/hub/route"
	LC "github.com/metacubex/mihomo/listener/config"
	"github.com/metacubex/mihomo/listener/sing_tun"
	"github.com/metacubex/mihomo/tunnel"
	D "github.com/miekg/dns"
)

func workLockProblems(set *sitelock.Set) []sitelock.Problem {
	if workBarrier.Active() {
		return set.WorkCompatibility()
	}
	return nil
}

func init() {
	route.MutationPolicyHook = func() error {
		if workBarrier.Active() {
			return errors.New("strict work protection requires changes through the desktop controller")
		}
		return nil
	}
	sing_tun.WorkDestinationHook = func(ip netip.Addr) bool {
		return workBarrier.Claim(workpolicy.Destination{IP: ip}).Route != workpolicy.Outside
	}
	tunnel.WorkClaimHook = workClaim
	egress.UDPPartition = func() string { return workBarrier.UDPPartition() }
	tunnel.UDPSendHook = func(origin, resolved *C.Metadata, connection C.PacketConn) error {
		if err := checkWorkPacketFrom(workBarrier, origin, connection); err != nil {
			return err
		}
		return checkWorkPacketFrom(workBarrier, resolved, connection)
	}
	resolver.WorkQueryHook = func(ctx context.Context, query *D.Msg, publish func(*D.Msg) error) (bool, error) {
		return workDNSFrom(workBarrier, ctx, query, publish)
	}
}

func checkWorkPacketFrom(barrier *workpolicy.Barrier, metadata *C.Metadata, connection C.PacketConn) error {
	if err := egress.Run(metadata.EgressDomain, func(context.Context) error { return nil }); err != nil {
		return err
	}
	claim := barrier.Claim(workpolicy.MetadataDestination(metadata))
	if claim.Route == workpolicy.Outside {
		return nil
	}
	if claim.Route == workpolicy.Denied || metadata.Type == C.INNER && !metadata.WorkAuthorized {
		return workpolicy.ErrRefused
	}
	exit := barrier.Exit(claim.Generation)
	if exit == nil || !exit.OwnsConnection(connection) {
		return workpolicy.ErrRefused
	}
	return nil
}

func workClaim(metadata *C.Metadata) (C.Proxy, error) {
	return workClaimFrom(workBarrier, metadata)
}

func workClaimFrom(barrier *workpolicy.Barrier, metadata *C.Metadata) (C.Proxy, error) {
	claim, err := classifyWorkMetadata(barrier, metadata)
	if err != nil {
		return nil, err
	}
	if claim.Route == workpolicy.Outside {
		return nil, nil
	}
	if claim.Route == workpolicy.Denied || metadata.Type == C.INNER && !metadata.WorkAuthorized {
		return nil, workpolicy.ErrRefused
	}
	exit := barrier.Exit(claim.Generation)
	if exit == nil {
		return nil, workpolicy.ErrRefused
	}
	metadata.DNSMode = C.DNSNormal
	return exit.Proxy(), nil
}

func classifyWorkMetadata(barrier *workpolicy.Barrier, metadata *C.Metadata) (workpolicy.Claim, error) {
	if err := egress.Run(metadata.EgressDomain, func(context.Context) error { return nil }); err != nil {
		return workpolicy.Claim{}, err
	}
	dst := workpolicy.MetadataDestination(metadata)
	claim := barrier.Claim(dst)
	if claim.Route == workpolicy.Outside && metadata.Host != "" && !metadata.DstIP.IsValid() && barrier.NeedsAddressResolution() {
		ctx, cancel := context.WithTimeout(egress.WithDomain(context.Background(), metadata.EgressDomain), resolver.DefaultDNSTimeout)
		defer cancel()
		ips, err := resolver.LookupIP(ctx, metadata.Host)
		if err != nil {
			return workpolicy.Claim{}, err
		}
		if len(ips) == 0 {
			return workpolicy.Claim{}, resolver.ErrIPNotFound
		}
		metadata.DstIP = ips[0]
		for _, ip := range ips {
			dst.IP = ip
			if claim = barrier.Claim(dst); claim.Route != workpolicy.Outside {
				metadata.DstIP = ip
				break
			}
		}
	}
	if claim.Route == workpolicy.Outside && barrier.NeedsAddressResolution() && metadata.Host != "" && metadata.DstIP.IsValid() {
		if !metadata.WorkOriginalSet {
			metadata.WorkOriginalSet, metadata.WorkOriginalHost, metadata.WorkOriginalIP = true, metadata.Host, metadata.DstIP
		}
		metadata.WorkPinnedIP = metadata.DstIP
	}
	return claim, nil
}

func checkWorkDial(proxy *adapter.Proxy, metadata *C.Metadata) (bool, error) {
	return checkWorkDialFrom(workBarrier, proxy, metadata)
}

func checkWorkDialFrom(barrier *workpolicy.Barrier, proxy *adapter.Proxy, metadata *C.Metadata) (bool, error) {
	claim, err := classifyWorkMetadata(barrier, metadata)
	if err != nil {
		return false, err
	}
	if claim.Route == workpolicy.Outside {
		return false, nil
	}
	if claim.Route == workpolicy.Denied || metadata.Type == C.INNER && !metadata.WorkAuthorized {
		return false, workpolicy.ErrRefused
	}
	exit := barrier.Exit(claim.Generation)
	if exit == nil || exit.Proxy() != proxy {
		return false, workpolicy.ErrRefused
	}
	return true, nil
}

func workDNSFrom(barrier *workpolicy.Barrier, ctx context.Context, query *D.Msg, publish func(*D.Msg) error) (bool, error) {
	if query == nil {
		return false, nil
	}
	for _, question := range query.Question {
		claim := barrier.Claim(workpolicy.Destination{Host: question.Name})
		if claim.Route == workpolicy.Outside {
			continue
		}
		if claim.Route == workpolicy.Denied || len(query.Question) != 1 || query.Response {
			return true, workpolicy.ErrRefused
		}
		exit := barrier.Exit(claim.Generation)
		if exit == nil {
			return true, workpolicy.ErrRefused
		}
		return true, exit.Exchange(ctx, query, publish)
	}
	return false, nil
}

func validateWorkTunChange(previous, next LC.Tun) error {
	if recoveryStatus.Load() != nil && workBarrier.Status().Blocked {
		return nil
	}
	if workBarrier.Active() && !reflect.DeepEqual(previous, next) {
		return errors.New("disable strict work protection before replacing its TUN configuration")
	}
	return nil
}

func validateWorkConfig(cfg *config.Config) error {
	if workBarrier.Active() && currentConfig != nil {
		return validateWorkTunChange(currentConfig.General.Tun, cfg.General.Tun)
	}
	return nil
}
