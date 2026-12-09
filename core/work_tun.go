//go:build (linux && !android) || windows

package core

import (
	"context"
	"io"
	"net"
	"sync"
	"sync/atomic"

	"github.com/metacubex/mihomo/component/egress"
	"github.com/metacubex/mihomo/listener/sing_tun"
	"github.com/metacubex/sing-tun"
)

var desktopWorkTun atomic.Pointer[workTun]
var nativeTunStack = sing_tun.NewStack

func init() {
	sing_tun.NewStack = func(name string, options tun.StackOptions) (tun.Stack, error) {
		identity, _ := workTunIdentity(options.TunOptions.Name)
		owner := &workTun{identity: identity, raw: options.Tun, options: options, name: name, done: make(chan struct{})}
		if err := owner.stage(egress.Snapshot()); err != nil {
			return nil, err
		}
		desktopWorkTun.Store(owner)
		return owner, nil
	}
}

type workTun struct {
	mu              sync.Mutex
	identity        uint64
	raw             tun.Tun
	options         tun.StackOptions
	name            string
	stack           tun.Stack
	view            *workTunView
	closed, started bool
	done            chan struct{}
}

type workTunView struct {
	owner   *workTun
	domain  egress.Domain
	ctx     context.Context
	cancel  context.CancelFunc
	packets chan []byte
}

func (v *workTunView) Close() error { v.cancel(); return nil }

func (v *workTunView) Read(p []byte) (int, error) {
	if v.ctx.Err() != nil {
		return 0, net.ErrClosed
	}
	select {
	case <-v.ctx.Done():
		return 0, net.ErrClosed
	case packet := <-v.packets:
		if v.ctx.Err() != nil {
			return 0, net.ErrClosed
		}
		if len(packet) > len(p) {
			return 0, io.ErrShortBuffer
		}
		return copy(p, packet), nil
	}
}

func (v *workTunView) Write(p []byte) (n int, err error) {
	err = egress.Run(v.domain, func(context.Context) error {
		if v.ctx.Err() != nil {
			return net.ErrClosed
		}
		n, err = v.owner.raw.Write(p)
		return err
	})
	return
}

func (t *workTun) Start() error {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.closed {
		return net.ErrClosed
	}
	if t.started {
		return nil
	}
	if err := t.stack.Start(); err != nil {
		return err
	}
	t.started = true
	safeGo("work TUN input", t.pump)
	return nil
}

func (t *workTun) stage(domain egress.Domain) error {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.closed {
		return net.ErrClosed
	}
	if t.stack != nil {
		if t.view != nil && t.view.domain == domain && t.view.ctx.Err() == nil {
			return nil
		}
		return net.ErrClosed
	}
	ctx, cancel := context.WithCancel(t.options.Context)
	view := &workTunView{owner: t, domain: domain, ctx: ctx, cancel: cancel, packets: make(chan []byte, 64)}
	options := t.options
	options.Context = egress.WithDomain(ctx, domain)
	options.Tun = workTunDevice(view)
	stack, err := nativeTunStack(t.name, options)
	if err != nil {
		cancel()
		return err
	}
	if t.started {
		if err := stack.Start(); err != nil {
			cancel()
			stack.Close()
			return err
		}
	}
	t.stack, t.view = stack, view
	return nil
}

func (t *workTun) retire() error {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.closed {
		return net.ErrClosed
	}
	if t.view != nil {
		t.view.Close()
		t.view = nil
	}
	if t.stack == nil {
		return nil
	}
	err := t.stack.Close()
	t.stack = nil
	return err
}

func (t *workTun) Close() error {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.closed {
		return nil
	}
	t.closed = true
	desktopWorkTun.CompareAndSwap(t, nil)
	if t.view != nil {
		t.view.Close()
	}
	if t.stack != nil {
		return t.stack.Close()
	}
	return nil
}

func (t *workTun) pump() {
	defer func() {
		t.mu.Lock()
		if t.view != nil {
			t.view.Close()
		}
		t.mu.Unlock()
		close(t.done)
	}()
	read := workTunReader(t.raw, int(t.options.TunOptions.MTU))
	for {
		t.mu.Lock()
		view, closed := t.view, t.closed
		t.mu.Unlock()
		if closed {
			return
		}
		packets, err := read()
		if err != nil {
			return
		}
		if view == nil {
			continue
		}
		for _, packet := range packets {
			select {
			case <-view.ctx.Done():
			case view.packets <- packet:
			default:
			}
		}
	}
}
