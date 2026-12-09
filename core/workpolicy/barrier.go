package workpolicy

import (
	"context"
	"errors"
	"strconv"
	"sync"
)

var (
	ErrRefused = errors.New("work policy refused operation")
	ErrStale   = errors.New("work policy generation changed")
)

type Route uint8

const (
	Outside Route = iota
	Denied
	ViaWorkExit
)

type Claim struct {
	Route      Route
	Generation uint64
}

type Barrier struct {
	transition   sync.Mutex
	mu           sync.Mutex
	generation   uint64
	active, next *Coverage
	exit         *WorkExit
	closed       bool
	operations   map[*Operation]struct{}
	partition    string
}

func (b *Barrier) claim(dst Destination) Claim {
	if b.closed && (b.active.contains(dst) || b.next.contains(dst)) {
		return Claim{Denied, b.generation}
	}
	if b.active.contains(dst) {
		return Claim{ViaWorkExit, b.generation}
	}
	return Claim{Route: Outside}
}

func (b *Barrier) Claim(dst Destination) Claim {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.claim(dst)
}

func (b *Barrier) NeedsAddressResolution() bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.active != nil && b.active.hasAddresses || b.next != nil && b.next.hasAddresses
}

func (b *Barrier) Active() bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.active != nil || b.next != nil
}

func (b *Barrier) UDPPartition() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.active == nil && b.next == nil {
		return ""
	}
	return b.partition
}

type Operation struct {
	barrier *Barrier
	dst     Destination
	ctx     context.Context
	cancel  context.CancelCauseFunc
	running sync.WaitGroup
}

func (b *Barrier) Begin(ctx context.Context, dst Destination, expected Claim) (*Operation, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if actual := b.claim(dst); actual.Route == Denied || actual != expected {
		return nil, ErrRefused
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	ctx, cancel := context.WithCancelCause(ctx)
	op := &Operation{barrier: b, dst: dst, ctx: ctx, cancel: cancel}
	if b.operations == nil {
		b.operations = make(map[*Operation]struct{})
	}
	b.operations[op] = struct{}{}
	return op, nil
}

// Run brackets the actual write or publication, including a queued or retried effect.
// A blocking transport must interrupt its I/O when ctx is cancelled.
func (op *Operation) Run(effect func(ctx context.Context) error) error {
	b := op.barrier
	b.mu.Lock()
	if err := context.Cause(op.ctx); err != nil {
		b.mu.Unlock()
		return err
	}
	op.running.Add(1)
	b.mu.Unlock()
	defer op.running.Done()
	return effect(op.ctx)
}

func (op *Operation) Finish() {
	b := op.barrier
	b.mu.Lock()
	op.cancel(context.Canceled)
	b.mu.Unlock()
	op.running.Wait()
	b.mu.Lock()
	delete(b.operations, op)
	b.mu.Unlock()
}

// Seal denies the union before draining previously admitted operations, including
// personal sessions whose destinations enter work coverage for the first time.
func (b *Barrier) Seal(generation uint64, next *Coverage) error {
	b.transition.Lock()
	defer b.transition.Unlock()
	b.mu.Lock()
	if b.closed && generation == b.generation && b.next.equal(next) {
		b.mu.Unlock()
		return nil
	}
	if generation <= b.generation {
		b.mu.Unlock()
		return ErrStale
	}
	if b.closed {
		union, err := unionCoverage(b.active, b.next)
		if err != nil {
			b.mu.Unlock()
			return err
		}
		b.active = union
	}
	b.generation, b.next, b.closed = generation, next, true
	b.partition = strconv.FormatUint(generation, 10)
	old := b.exit
	b.exit = nil
	var revoked []*Operation
	for op := range b.operations {
		if b.claim(op.dst).Route == Denied {
			op.cancel(ErrRefused)
			revoked = append(revoked, op)
		}
	}
	b.mu.Unlock()
	for _, op := range revoked {
		op.running.Wait()
	}
	if old != nil {
		old.wg.Close()
	}
	b.mu.Lock()
	for _, op := range revoked {
		delete(b.operations, op)
	}
	b.mu.Unlock()
	return nil
}

// Open is the coordinator's release after the final host policy is acknowledged.
func (b *Barrier) Open(generation uint64) error {
	b.transition.Lock()
	defer b.transition.Unlock()
	b.mu.Lock()
	defer b.mu.Unlock()
	if generation == 0 || generation != b.generation {
		return ErrStale
	}
	if b.closed && b.next != nil && b.exit == nil {
		return ErrRefused
	}
	if b.closed {
		b.active, b.next, b.closed = b.next, nil, false
	}
	return nil
}
