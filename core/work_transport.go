//go:build (linux && !android) || windows

package core

import (
	"net"
	"net/netip"
	"sync"
	"sync/atomic"

	"core/workpolicy"

	"github.com/metacubex/mihomo/component/egress"
	"github.com/metacubex/mihomo/dns"
)

var desktopTransports atomic.Pointer[workpolicy.TransportDomain]
var desktopTransportMu sync.Mutex
var desktopTransportsStopped bool

func init() {
	desktopTransports.Store(workpolicy.NewTransportDomain(checkWorkEndpoint))
	egress.Capture = func() egress.Domain { return desktopTransports.Load() }
	egress.Unowned = func() error {
		if workBarrier.Active() {
			return workpolicy.ErrRefused
		}
		return nil
	}
	dns.ResetSystemResolver()
}

func checkWorkEndpoint(_ string, address string) error {
	host, _, err := net.SplitHostPort(address)
	if err != nil {
		return workpolicy.ErrRefused
	}
	ip, _ := netip.ParseAddr(host)
	if workBarrier.Claim(workpolicy.Destination{Host: host, IP: ip}).Route != workpolicy.Outside {
		return workpolicy.ErrRefused
	}
	return nil
}

func retireDesktopTransports() error {
	desktopTransports.Load().Revoke()
	if tun := desktopWorkTun.Load(); tun != nil {
		if err := tun.retire(); err != nil {
			return err
		}
	}
	desktopTransportMu.Lock()
	defer desktopTransportMu.Unlock()
	if desktopTransportsStopped {
		return workpolicy.ErrStale
	}
	desktopTransports.Store(workpolicy.NewTransportDomain(checkWorkEndpoint))
	dns.ResetSystemResolver()
	return nil
}

func stageDesktopTransports() error {
	domain := desktopTransports.Load()
	if tun := desktopWorkTun.Load(); tun != nil {
		return tun.stage(domain)
	}
	return nil
}

func stopDesktopTransports() {
	desktopTransportMu.Lock()
	desktopTransportsStopped = true
	domain := desktopTransports.Load()
	desktopTransportMu.Unlock()
	domain.Revoke()
}
