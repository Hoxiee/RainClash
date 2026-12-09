//go:build (linux && !android) || windows

package core

import (
	"context"
	"errors"
	"net"
	"sync"
	"testing"

	"core/workpolicy"

	"github.com/metacubex/sing-tun"
)

type controlledTun struct {
	input   chan []byte
	reads   chan struct{}
	closed  chan struct{}
	once    sync.Once
	mu      sync.Mutex
	written []string
}

func (t *controlledTun) Read(p []byte) (int, error) {
	t.reads <- struct{}{}
	select {
	case <-t.closed:
		return 0, net.ErrClosed
	case packet := <-t.input:
		return copy(p, packet), nil
	}
}
func (t *controlledTun) Write(p []byte) (int, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.written = append(t.written, string(p))
	return len(p), nil
}
func (t *controlledTun) Close() error { t.once.Do(func() { close(t.closed) }); return nil }

type idleTunStack struct{}

func (idleTunStack) Start() error { return nil }
func (idleTunStack) Close() error { return nil }

func TestWorkTunRetiresQueuesWithoutReplacingSystemInterface(t *testing.T) {
	previous := nativeTunStack
	nativeTunStack = func(string, tun.StackOptions) (tun.Stack, error) { return idleTunStack{}, nil }
	t.Cleanup(func() { nativeTunStack = previous })
	raw := &controlledTun{input: make(chan []byte), reads: make(chan struct{}, 16), closed: make(chan struct{})}
	owner := &workTun{raw: raw, name: "mips", options: tun.StackOptions{Context: context.Background(), TunOptions: tun.Options{MTU: 1500}}, done: make(chan struct{})}
	oldDomain, newDomain := workpolicy.NewTransportDomain(), workpolicy.NewTransportDomain()
	t.Cleanup(func() { owner.Close(); raw.Close(); <-owner.done; oldDomain.Revoke(); newDomain.Revoke() })
	if err := owner.stage(oldDomain); err != nil {
		t.Fatal(err)
	}
	if err := owner.Start(); err != nil {
		t.Fatal(err)
	}
	old := owner.view
	<-raw.reads
	if _, err := old.Write([]byte("before T0")); err != nil {
		t.Fatal(err)
	}
	oldDomain.Revoke()
	if err := owner.retire(); err != nil {
		t.Fatal(err)
	}
	if err := owner.stage(newDomain); err != nil {
		t.Fatal(err)
	}
	if owner.raw != raw {
		t.Fatal("replaced the host interface")
	}
	select {
	case <-raw.closed:
		t.Fatal("closed the host interface")
	default:
	}
	if n, err := old.Write([]byte("after T0")); n != 0 || !errors.Is(err, workpolicy.ErrStale) {
		t.Fatalf("old stack write: %d %v", n, err)
	}
	raw.input <- []byte("old generation read")
	<-raw.reads
	raw.input <- []byte("new generation read")
	var result [1500]byte
	n, err := owner.view.Read(result[:])
	if err != nil || string(result[:n]) != "new generation read" {
		t.Fatalf("old read migrated to new stack: %q %v", result[:n], err)
	}
	if _, err := owner.view.Write([]byte("new generation write")); err != nil {
		t.Fatal(err)
	}
	if n, err := old.Read(result[:]); n != 0 || !errors.Is(err, net.ErrClosed) {
		t.Fatalf("old stack read: %d %v", n, err)
	}
	raw.mu.Lock()
	defer raw.mu.Unlock()
	if len(raw.written) != 2 || raw.written[0] != "before T0" || raw.written[1] != "new generation write" {
		t.Fatalf("OS handoffs: %v", raw.written)
	}
}
