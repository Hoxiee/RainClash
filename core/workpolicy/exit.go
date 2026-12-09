package workpolicy

import (
	"context"
	"crypto/ecdh"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net"
	"net/netip"
	"sync"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/outbound"
	N "github.com/metacubex/mihomo/common/net"
	C "github.com/metacubex/mihomo/constant"
)

// Peer is prepared in memory. Endpoint and Resolver are already resolved so
// sending through the private adapter can never consult the personal resolver.
type Peer struct {
	Endpoint, Resolver                  netip.AddrPort
	Local4, Local6                      netip.Prefix
	Allowed                             []netip.Prefix
	PrivateKey, PublicKey, PresharedKey [32]byte
	MTU, PersistentKeepalive            int
	Registration                        string
}

func (p Peer) option() (outbound.WireGuardOption, error) {
	var opt outbound.WireGuardOption
	if !p.Endpoint.IsValid() || p.Endpoint.Port() == 0 || !p.Resolver.IsValid() || p.Resolver.Port() == 0 ||
		!p.Local4.IsValid() && !p.Local6.IsValid() || p.PrivateKey == [32]byte{} || p.PublicKey == [32]byte{} {
		return opt, errors.New("incomplete work WireGuard peer")
	}
	if p.MTU != 0 && (p.MTU < 1280 || p.MTU > 9000) || p.PersistentKeepalive < 0 || p.PersistentKeepalive > 65535 {
		return opt, errors.New("invalid work WireGuard transport options")
	}
	opt.MTU, opt.PersistentKeepalive = p.MTU, p.PersistentKeepalive
	if p.Local4.IsValid() {
		if !p.Local4.Addr().Is4() {
			return opt, errors.New("invalid work IPv4 address")
		}
		opt.Ip = p.Local4.String()
	}
	if p.Local6.IsValid() {
		if !p.Local6.Addr().Is6() || p.Local6.Addr().Is4In6() {
			return opt, errors.New("invalid work IPv6 address")
		}
		opt.Ipv6 = p.Local6.String()
	}
	key := base64.StdEncoding.EncodeToString
	peer := outbound.WireGuardPeerOption{
		Server: p.Endpoint.Addr().String(), Port: int(p.Endpoint.Port()),
		PublicKey: key(p.PublicKey[:]),
	}
	if p.PresharedKey != [32]byte{} {
		peer.PreSharedKey = key(p.PresharedKey[:])
	}
	resolverCovered := false
	for _, prefix := range p.Allowed {
		if !prefix.IsValid() {
			return opt, errors.New("invalid allowed IP on work peer")
		}
		resolverCovered = resolverCovered || prefix.Contains(p.Resolver.Addr())
		peer.AllowedIPs = append(peer.AllowedIPs, prefix.Masked().String())
	}
	if !resolverCovered {
		return opt, errors.New("work resolver outside peer allowed IPs")
	}
	opt.Name, opt.UDP, opt.PrivateKey = "work", true, key(p.PrivateKey[:])
	opt.Peers = []outbound.WireGuardPeerOption{peer}
	return opt, nil
}

// PublicDigest commits public identity and configuration, never secrets or their fingerprints.
func (p Peer) PublicDigest() (string, error) {
	if _, err := p.option(); err != nil {
		return "", err
	}
	key, err := ecdh.X25519().NewPrivateKey(p.PrivateKey[:])
	if err != nil {
		return "", errors.New("invalid work device identity")
	}
	public := struct {
		Version             int      `json:"version"`
		Endpoint            string   `json:"endpoint"`
		Resolver            string   `json:"resolver"`
		Local4              string   `json:"local4"`
		Local6              string   `json:"local6"`
		Allowed             []string `json:"allowed"`
		Device              []byte   `json:"device"`
		Server              []byte   `json:"server"`
		MTU                 int      `json:"mtu"`
		PersistentKeepalive int      `json:"persistentKeepalive"`
		Registration        string   `json:"registration"`
	}{Version: 1, Endpoint: p.Endpoint.String(), Resolver: p.Resolver.String(),
		Device: key.PublicKey().Bytes(), Server: p.PublicKey[:],
		MTU: p.MTU, PersistentKeepalive: p.PersistentKeepalive,
		Registration: p.Registration,
		Allowed:      []string{}}
	if p.Local4.IsValid() {
		public.Local4 = p.Local4.String()
	}
	if p.Local6.IsValid() {
		public.Local6 = p.Local6.String()
	}
	for _, prefix := range p.Allowed {
		public.Allowed = append(public.Allowed, prefix.Masked().String())
	}
	data, err := json.Marshal(public)
	if err != nil {
		return "", errors.New("invalid public work peer")
	}
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:]), nil
}

type WorkExit struct {
	barrier    *Barrier
	generation uint64
	wg         *outbound.WireGuard
	resolver   netip.AddrPort
	proxyOnce  sync.Once
	proxy      C.Proxy
	ipv4, ipv6 bool
}

func (b *Barrier) Stage(generation uint64, peer Peer) (*WorkExit, error) {
	b.transition.Lock()
	defer b.transition.Unlock()
	b.mu.Lock()
	defer b.mu.Unlock()
	if !b.closed || generation != b.generation || b.next == nil || b.exit != nil {
		return nil, ErrStale
	}
	opt, err := peer.option()
	if err != nil {
		return nil, err
	}
	wg, err := outbound.NewWireGuard(opt)
	if err != nil {
		return nil, err
	}
	b.exit = &WorkExit{barrier: b, generation: generation, wg: wg, resolver: peer.Resolver, ipv4: peer.Local4.IsValid(), ipv6: peer.Local6.IsValid()}
	return b.exit, nil
}

func (b *Barrier) Exit(generation uint64) *WorkExit {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.generation != generation || b.closed {
		return nil
	}
	return b.exit
}

func (e *WorkExit) Proxy() C.Proxy {
	e.proxyOnce.Do(func() {
		e.proxy = adapter.NewProxy(&workAdapter{
			Base: outbound.NewBase(outbound.BaseOption{Name: "WORK", Type: C.WireGuard, UDP: true}),
			exit: e,
		})
	})
	return e.proxy
}

type workAdapter struct {
	*outbound.Base
	exit *WorkExit
}

func MetadataDestination(m *C.Metadata) Destination {
	return Destination{IP: m.DstIP, Host: m.Host, SniffHost: m.SniffHost, OriginalIP: m.WorkOriginalIP, OriginalHost: m.WorkOriginalHost}
}

func (a *workAdapter) DialContext(ctx context.Context, m *C.Metadata) (C.Conn, error) {
	dst := MetadataDestination(m)
	ip, err := a.exit.Resolve(ctx, dst)
	if err != nil {
		return nil, err
	}
	dst.IP = ip
	conn, err := a.exit.Dial(ctx, "tcp", dst, m.DstPort)
	if err != nil {
		return nil, err
	}
	return outbound.NewConn(conn, a), nil
}

func (a *workAdapter) ResolveUDP(ctx context.Context, m *C.Metadata) error {
	ip, err := a.exit.Resolve(ctx, MetadataDestination(m))
	if err == nil {
		m.DstIP = ip
	}
	return err
}

func (a *workAdapter) ListenPacketContext(ctx context.Context, m *C.Metadata) (C.PacketConn, error) {
	dst := MetadataDestination(m)
	ip, err := a.exit.Resolve(ctx, dst)
	if err != nil {
		return nil, err
	}
	dst.IP = ip
	m.DstIP = ip
	s, err := a.exit.dial(ctx, "udp", dst, netip.AddrPortFrom(ip, m.DstPort))
	if err != nil {
		return nil, err
	}
	return outbound.NewPacketConn(dnsDatagrams{s}, a), nil
}

type session struct {
	net.Conn
	op   *Operation
	exit *WorkExit
}

func (s *session) WorkExit() *WorkExit { return s.exit }

func (e *WorkExit) OwnsConnection(value any) bool {
	type owner interface{ WorkExit() *WorkExit }
	_, ok := N.FindUpstream[owner](value, func(candidate owner) bool { return candidate.WorkExit() == e })
	return ok
}

func (s *session) Write(p []byte) (n int, err error) {
	err = s.op.Run(func(context.Context) error {
		n, err = s.Conn.Write(p)
		return err
	})
	return
}

func (s *session) Close() error {
	err := s.Conn.Close()
	s.op.Finish()
	return err
}

// A UDP session can send only to the address for which it was admitted.
type datagrams struct {
	net.PacketConn
	remote netip.AddrPort
}

func (d *datagrams) RemoteAddr() net.Addr        { return net.UDPAddrFromAddrPort(d.remote) }
func (d *datagrams) Write(p []byte) (int, error) { return d.WriteTo(p, d.RemoteAddr()) }
func (d *datagrams) Read(p []byte) (int, error) {
	for {
		n, from, err := d.ReadFrom(p)
		if err != nil {
			return n, err
		}
		udp, ok := from.(*net.UDPAddr)
		if ok && netip.AddrPortFrom(udp.AddrPort().Addr().Unmap(), uint16(udp.Port)) == d.remote {
			return n, nil
		}
	}
}

func (e *WorkExit) dial(ctx context.Context, network string, claim Destination, addr netip.AddrPort) (*session, error) {
	if !addr.IsValid() || addr.Port() == 0 || (network != "tcp" && network != "udp") {
		return nil, ErrRefused
	}
	op, err := e.barrier.Begin(context.Background(), claim, Claim{ViaWorkExit, e.generation})
	if err != nil {
		return nil, err
	}
	var conn net.Conn
	err = op.Run(func(live context.Context) error {
		dialCtx, cancel := context.WithCancel(ctx)
		stop := context.AfterFunc(live, cancel)
		defer stop()
		defer cancel()
		if err := e.wg.StartTransport(dialCtx); err != nil {
			return err
		}
		m := &C.Metadata{DstIP: addr.Addr(), DstPort: addr.Port()}
		if network == "tcp" {
			stream, err := e.wg.DialContext(dialCtx, m)
			if err != nil {
				return err
			}
			conn = stream
		} else {
			m.NetWork = C.UDP
			pc, err := e.wg.ListenPacketContext(dialCtx, m)
			if err != nil {
				return err
			}
			conn = &datagrams{pc, netip.AddrPortFrom(addr.Addr().Unmap(), addr.Port())}
		}
		context.AfterFunc(live, func() { conn.Close() })
		return context.Cause(live)
	})
	if err != nil {
		op.Finish()
		return nil, err
	}
	return &session{conn, op, e}, nil
}

func (e *WorkExit) Dial(ctx context.Context, network string, dst Destination, port uint16) (net.Conn, error) {
	s, err := e.dial(ctx, network, dst, netip.AddrPortFrom(dst.IP, port))
	if err != nil {
		return nil, err
	}
	return s, nil
}
