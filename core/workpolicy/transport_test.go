package workpolicy

import (
	"context"
	"errors"
	"net"
	"sync"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"github.com/miekg/dns"
)

type queuedStream struct {
	net.Conn
	entered chan struct{}
	release chan struct{}
	once    sync.Once
	writes  atomic.Int32
	closed  atomic.Bool
}

func (s *queuedStream) Write(p []byte) (int, error) {
	s.once.Do(func() { close(s.entered) })
	<-s.release
	if s.closed.Load() {
		return 0, net.ErrClosed
	}
	s.writes.Add(1)
	return len(p), nil
}

func (s *queuedStream) Close() error {
	s.closed.Store(true)
	return nil
}

func TestTransportDomainDrainsActualWritesAndIsTerminal(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		domain := NewTransportDomain()
		raw := &queuedStream{entered: make(chan struct{}), release: make(chan struct{})}
		conn, err := domain.DialContext(t.Context(), "tcp", "proxy.test:443", func(context.Context, string, string) (net.Conn, error) { return raw, nil })
		if err != nil {
			t.Fatal(err)
		}
		written := make(chan error, 1)
		go func() { _, err := conn.Write([]byte("old queued payload")); written <- err }()
		<-raw.entered
		revoked := make(chan struct{})
		go func() { domain.Revoke(); close(revoked) }()
		synctest.Wait()
		select {
		case <-revoked:
			t.Fatal("acknowledged before the OS send boundary drained")
		default:
		}
		close(raw.release)
		if err := <-written; !errors.Is(err, net.ErrClosed) {
			t.Fatal(err)
		}
		<-revoked
		if n, err := conn.Write([]byte("late queued payload")); n != 0 || !errors.Is(err, ErrStale) {
			t.Fatalf("late send: %d %v", n, err)
		}
		if raw.writes.Load() != 0 {
			t.Fatal("revoked payload entered the OS")
		}
		if _, err := domain.DialContext(context.Background(), "tcp", "proxy.test:443", func(context.Context, string, string) (net.Conn, error) {
			t.Fatal("old background redial obtained new transport")
			return nil, nil
		}); !errors.Is(err, ErrStale) {
			t.Fatal(err)
		}
		if err := domain.Run(func(context.Context) error { t.Fatal("old DNS publication ran"); return nil }); !errors.Is(err, ErrStale) {
			t.Fatal(err)
		}
		domain.Revoke()
		fresh := NewTransportDomain()
		defer fresh.Revoke()
		if err := fresh.Run(func(context.Context) error { return nil }); err != nil {
			t.Fatal(err)
		}
		if err := domain.Run(func(context.Context) error { t.Fatal("old domain reopened"); return nil }); !errors.Is(err, ErrStale) {
			t.Fatal(err)
		}
	})
}

func TestTransportDomainRejectsLateDialResult(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		domain := NewTransportDomain()
		entered, release, done := make(chan struct{}), make(chan struct{}), make(chan error, 1)
		raw := &queuedStream{}
		go func() {
			_, err := domain.DialContext(t.Context(), "tcp", "proxy.test:443", func(ctx context.Context, _, _ string) (net.Conn, error) {
				close(entered)
				<-ctx.Done()
				<-release
				return raw, nil
			})
			done <- err
		}()
		<-entered
		revoked := make(chan struct{})
		go func() { domain.Revoke(); close(revoked) }()
		synctest.Wait()
		select {
		case <-revoked:
			t.Fatal("creation escaped the drain")
		default:
		}
		close(release)
		if err := <-done; !errors.Is(err, ErrStale) {
			t.Fatal(err)
		}
		<-revoked
		if !raw.closed.Load() {
			t.Fatal("late socket leaked")
		}
	})
}

func TestTransportDomainOwnsUDPAndHidesBypassInterfaces(t *testing.T) {
	domain := NewTransportDomain()
	pc, err := domain.ListenPacket(t.Context(), "udp4", "127.0.0.1:0", new(net.ListenConfig).ListenPacket)
	if err != nil {
		t.Fatal(err)
	}
	defer pc.Close()
	if _, exposes := pc.(interface{ Upstream() any }); exposes {
		t.Fatal("raw transport exposed")
	}
	domain.Revoke()
	if n, err := pc.WriteTo([]byte("late"), &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 9}); n != 0 || !errors.Is(err, ErrStale) {
		t.Fatalf("late datagram: %d %v", n, err)
	}
}

func TestTransportDomainPreservesConnectedDNSDatagrams(t *testing.T) {
	server, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	server.SetDeadline(time.Now().Add(time.Second * 3))
	done := make(chan error, 1)
	go func() {
		buffer := make([]byte, 4096)
		n, source, err := server.ReadFrom(buffer)
		if err == nil {
			var query dns.Msg
			err = query.Unpack(buffer[:n])
			if err == nil {
				reply := new(dns.Msg).SetReply(&query)
				var data []byte
				data, err = reply.Pack()
				if err == nil {
					_, err = server.WriteTo(data, source)
				}
			}
		}
		done <- err
	}()
	domain := NewTransportDomain()
	defer domain.Revoke()
	conn, err := domain.DialContext(t.Context(), "udp4", server.LocalAddr().String(), new(net.Dialer).DialContext)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	query := new(dns.Msg)
	query.SetQuestion("personal.test.", dns.TypeA)
	if _, _, err := (&dns.Client{Timeout: time.Second * 3}).ExchangeWithConnContext(t.Context(), query, &dns.Conn{Conn: conn}); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	domain.Revoke()
	if n, err := conn.(net.PacketConn).WriteTo([]byte("late"), server.LocalAddr()); n != 0 || !errors.Is(err, ErrStale) {
		t.Fatalf("retired datagram: %d %v", n, err)
	}
}

func TestTransportDomainRetainsLazyDialContextUntilClose(t *testing.T) {
	domain := NewTransportDomain()
	defer domain.Revoke()
	var captured context.Context
	raw := &queuedStream{entered: make(chan struct{}), release: make(chan struct{})}
	close(raw.release)
	conn, err := domain.DialContext(t.Context(), "tcp", "proxy.test:443", func(ctx context.Context, _, _ string) (net.Conn, error) { captured = ctx; return raw, nil })
	if err != nil {
		t.Fatal(err)
	}
	if err := captured.Err(); err != nil {
		t.Fatalf("lazy transport lost its dial context: %v", err)
	}
	if _, err := conn.Write([]byte("first write")); err != nil {
		t.Fatal(err)
	}
	domain.Revoke()
	if context.Cause(captured) != ErrStale {
		t.Fatalf("lazy context survived revocation: %v", context.Cause(captured))
	}
	if raw.writes.Load() != 1 {
		t.Fatal("wrong physical write count")
	}
}
