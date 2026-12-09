package workpolicy

import (
	"context"
	"io"
	"net"
	"sync"

	"github.com/metacubex/mihomo/component/egress"
)

type TransportDomain struct {
	mu        sync.Mutex
	ctx       context.Context
	cancel    context.CancelCauseFunc
	active    sync.WaitGroup
	resources map[*transportResource]struct{}
	revoke    sync.Once
	check     func(string, string) error
}

func NewTransportDomain(check ...func(string, string) error) *TransportDomain {
	ctx, cancel := context.WithCancelCause(context.Background())
	d := &TransportDomain{ctx: ctx, cancel: cancel, resources: make(map[*transportResource]struct{})}
	if len(check) != 0 {
		d.check = check[0]
	}
	return d
}

func (d *TransportDomain) Check(network, address string) error {
	if d.check != nil {
		return d.check(network, address)
	}
	return nil
}

func (d *TransportDomain) Run(effect func(context.Context) error) error {
	d.mu.Lock()
	if err := context.Cause(d.ctx); err != nil {
		d.mu.Unlock()
		return err
	}
	d.active.Add(1)
	d.mu.Unlock()
	defer d.active.Done()
	return effect(d.ctx)
}

func (d *TransportDomain) Revoke() {
	d.revoke.Do(func() {
		d.mu.Lock()
		d.cancel(ErrStale)
		resources := make([]*transportResource, 0, len(d.resources))
		for resource := range d.resources {
			resources = append(resources, resource)
		}
		d.mu.Unlock()
		for _, resource := range resources {
			resource.close()
		}
		d.active.Wait()
	})
}

type transportResource struct {
	domain *TransportDomain
	close  func() error
}

func transportContext(ctx, live context.Context) (context.Context, func()) {
	ctx, cancel := context.WithCancelCause(ctx)
	stop := context.AfterFunc(live, func() { cancel(context.Cause(live)) })
	return ctx, func() {
		stop()
		cause := context.Cause(live)
		if cause == nil {
			cause = context.Canceled
		}
		cancel(cause)
	}
}

func (d *TransportDomain) register(close func() error) (*transportResource, error) {
	d.mu.Lock()
	if err := context.Cause(d.ctx); err != nil {
		d.mu.Unlock()
		close()
		return nil, err
	}
	r := &transportResource{domain: d, close: close}
	d.resources[r] = struct{}{}
	d.mu.Unlock()
	return r, nil
}

type transportListener struct {
	net.Listener
	resource *transportResource
}

func (l *transportListener) Close() error { return l.resource.Close() }

func (l *transportListener) Accept() (conn net.Conn, err error) {
	d := l.resource.domain
	err = d.Run(func(context.Context) error {
		raw, err := l.Listener.Accept()
		if err != nil {
			return err
		}
		resource, err := d.register(raw.Close)
		if err == nil {
			conn = &transportStream{Conn: raw, resource: resource, network: raw.RemoteAddr().Network(), address: raw.RemoteAddr().String()}
		}
		return err
	})
	return
}

func (d *TransportDomain) Listen(ctx context.Context, network, address string, listen func(context.Context, string, string) (net.Listener, error)) (listener net.Listener, err error) {
	err = d.Run(func(live context.Context) error {
		ctx, cleanup := transportContext(ctx, live)
		retained := false
		defer func() {
			if !retained {
				cleanup()
			}
		}()
		raw, err := listen(ctx, network, address)
		if err != nil {
			return err
		}
		resource, err := d.register(func() error { cleanup(); return raw.Close() })
		if err == nil {
			retained = true
			listener = &transportListener{raw, resource}
		}
		return err
	})
	return
}

func (r *transportResource) Close() error {
	err := r.close()
	r.domain.mu.Lock()
	delete(r.domain.resources, r)
	r.domain.mu.Unlock()
	return err
}

type transportStream struct {
	net.Conn
	resource         *transportResource
	network, address string
}

type transportDatagrams struct{ *transportStream }

func (s *transportDatagrams) ReadFrom(p []byte) (int, net.Addr, error) {
	n, err := s.Read(p)
	return n, s.RemoteAddr(), err
}

func (s *transportDatagrams) WriteTo(p []byte, address net.Addr) (int, error) {
	if address == nil || address.String() != s.RemoteAddr().String() {
		return 0, ErrRefused
	}
	return s.Write(p)
}

func (s *transportStream) Close() error { return s.resource.Close() }

func (s *transportStream) Domain() egress.Domain { return s.resource.domain }

func (s *transportStream) Read(p []byte) (n int, err error) {
	err = s.resource.domain.Run(func(context.Context) error { n, err = s.Conn.Read(p); return err })
	return
}

func (s *transportStream) Write(p []byte) (n int, err error) {
	err = s.resource.domain.Run(func(context.Context) error {
		if err := s.resource.domain.Check(s.network, s.address); err != nil {
			return err
		}
		n, err = s.Conn.Write(p)
		return err
	})
	return
}

type transportPackets struct {
	net.PacketConn
	resource *transportResource
	network  string
}

func (s *transportPackets) Close() error { return s.resource.Close() }

func (s *transportPackets) ReadFrom(p []byte) (n int, addr net.Addr, err error) {
	err = s.resource.domain.Run(func(context.Context) error { n, addr, err = s.PacketConn.ReadFrom(p); return err })
	return
}

func (s *transportPackets) WriteTo(p []byte, addr net.Addr) (n int, err error) {
	err = s.resource.domain.Run(func(context.Context) error {
		if addr == nil {
			return ErrRefused
		}
		if err := s.resource.domain.Check(s.network, addr.String()); err != nil {
			return err
		}
		n, err = s.PacketConn.WriteTo(p, addr)
		return err
	})
	return
}

func (d *TransportDomain) DialContext(ctx context.Context, network, address string, dial func(context.Context, string, string) (net.Conn, error)) (conn net.Conn, err error) {
	err = d.Run(func(live context.Context) error {
		if err := d.Check(network, address); err != nil {
			return err
		}
		ctx, cleanup := transportContext(ctx, live)
		retained := false
		defer func() {
			if !retained {
				cleanup()
			}
		}()
		raw, err := dial(ctx, network, address)
		if err != nil {
			return err
		}
		resource, err := d.register(func() error { cleanup(); return raw.Close() })
		if err == nil {
			retained = true
			conn = &transportStream{Conn: raw, resource: resource, network: network, address: address}
			if _, datagrams := raw.(net.PacketConn); datagrams {
				conn = &transportDatagrams{conn.(*transportStream)}
			}
		}
		return err
	})
	return
}

func (d *TransportDomain) ListenPacket(ctx context.Context, network, address string, listen func(context.Context, string, string) (net.PacketConn, error)) (conn net.PacketConn, err error) {
	err = d.Run(func(live context.Context) error {
		ctx, cleanup := transportContext(ctx, live)
		retained := false
		defer func() {
			if !retained {
				cleanup()
			}
		}()
		raw, err := listen(ctx, network, address)
		if err != nil {
			return err
		}
		resource, err := d.register(func() error { cleanup(); return raw.Close() })
		if err == nil {
			retained = true
			conn = &transportPackets{PacketConn: raw, resource: resource, network: network}
		}
		return err
	})
	return
}

func (d *TransportDomain) Track(closer io.Closer) (func(), error) {
	resource, err := d.register(closer.Close)
	if err != nil {
		return nil, err
	}
	return func() {
		d.mu.Lock()
		delete(d.resources, resource)
		d.mu.Unlock()
	}, nil
}
