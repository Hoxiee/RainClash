package workpolicy

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"sync"

	"go4.org/netipx"
)

type HostCommand struct {
	Phase      string      `json:"phase"`
	Transition *Transition `json:"transition,omitempty"`
	Generation uint64      `json:"generation,omitempty"`
	Digest     string      `json:"digest,omitempty"`
}

type Host interface {
	Get(context.Context) (*HostStatus, error)
	Put(context.Context, HostCommand) (*HostStatus, error)
}

type Plan struct {
	Transition Transition
	Peer       Peer
}

func (p Plan) Validate() error {
	_, _, err := p.validate()
	return err
}

func (p Plan) Clone() Plan {
	p.Transition.A.Addresses = slices.Clone(p.Transition.A.Addresses)
	p.Transition.A.Suffixes = slices.Clone(p.Transition.A.Suffixes)
	p.Transition.B.Addresses = slices.Clone(p.Transition.B.Addresses)
	p.Transition.B.Suffixes = slices.Clone(p.Transition.B.Suffixes)
	p.Peer.Allowed = slices.Clone(p.Peer.Allowed)
	return p
}

type Runtime interface {
	Prepare(context.Context, Plan) error
	RequireCommittedIntent(context.Context, Transition) error
	Retire(context.Context) error
	Stage(context.Context, Plan) error
	Probe(context.Context, *WorkExit) error
}

type Coordinator struct {
	mu      sync.Mutex
	barrier *Barrier
	host    Host
	runtime Runtime
	retired uint64
	staged  uint64
	exit    *WorkExit
	peerSum [sha256.Size]byte
	ready   bool
}

func NewCoordinator(barrier *Barrier, host Host, runtime Runtime) *Coordinator {
	return &Coordinator{barrier: barrier, host: host, runtime: runtime}
}

func transitionDigest(t Transition) (string, error) {
	data, err := json.Marshal(t)
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:]), nil
}

func (p Plan) validate() (*Coverage, string, error) {
	a, err := p.Transition.A.coverage()
	if err != nil {
		return nil, "", err
	}
	b, err := p.Transition.B.coverage()
	if err != nil {
		return nil, "", err
	}
	digest, err := transitionDigest(p.Transition)
	if err != nil {
		return nil, "", err
	}
	j := Journal{Transition: p.Transition, Phase: "prepared", Digest: digest}
	encoded, err := json.Marshal(HostStatus{Journal: &j, Persisted: true})
	if err != nil {
		return nil, "", err
	}
	if _, err := DecodeHostStatus(encoded); err != nil {
		return nil, "", err
	}
	if a.contains(Destination{IP: p.Transition.Resolver}) || b.contains(Destination{IP: p.Transition.Resolver}) {
		return nil, "", errors.New("Core work resolver belongs to work coverage")
	}
	if a == nil && b == nil {
		return nil, "", errors.New("empty work transition")
	}
	if b != nil {
		if _, err := p.Peer.option(); err != nil {
			return nil, "", err
		}
		binding, err := p.Peer.PublicDigest()
		if err != nil || binding != p.Transition.PeerDigest {
			return nil, "", ErrStale
		}
		if a.contains(Destination{IP: p.Peer.Endpoint.Addr()}) || b.contains(Destination{IP: p.Peer.Endpoint.Addr()}) {
			return nil, "", errors.New("work peer endpoint belongs to work coverage")
		}
		var allowed netipx.IPSetBuilder
		for _, prefix := range p.Peer.Allowed {
			allowed.AddPrefix(prefix)
		}
		set, err := allowed.IPSet()
		if err != nil {
			return nil, "", err
		}
		for _, prefix := range b.ips.Prefixes() {
			if !set.ContainsPrefix(prefix) {
				return nil, "", errors.New("work coverage is outside peer allowed IPs")
			}
		}
	}
	return b, digest, nil
}

func matchingJournal(status *HostStatus, generation uint64, digest string) bool {
	if status == nil || status.Journal == nil || !status.Persisted || status.Journal.Generation != generation || status.Journal.Digest != digest {
		return false
	}
	sum, err := transitionDigest(status.Journal.Transition)
	return err == nil && sum == digest
}

func (c *Coordinator) step(ctx context.Context, command HostCommand) (*HostStatus, error) {
	generation, digest := command.Generation, command.Digest
	if command.Transition != nil {
		generation = command.Transition.Generation
		var err error
		digest, err = transitionDigest(*command.Transition)
		if err != nil {
			return nil, err
		}
	}
	for range 2 {
		status, err := c.host.Put(ctx, command)
		if err != nil {
			status, err = c.host.Get(ctx)
		}
		if err != nil {
			return nil, fmt.Errorf("unknown work %s result: %w", command.Phase, err)
		}
		if !matchingJournal(status, generation, digest) {
			return nil, ErrStale
		}
		if status.Journal.Phase != command.Phase {
			continue
		}
		if command.Phase != "prepared" && (!status.Address || !status.DNS) {
			return nil, errors.New("work host readback is incomplete")
		}
		return status, nil
	}
	return nil, fmt.Errorf("work %s was not confirmed", command.Phase)
}

func (c *Coordinator) Switch(ctx context.Context, plan Plan) (*HostStatus, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	plan = plan.Clone()
	next, digest, err := plan.validate()
	if err != nil {
		return nil, err
	}
	if err := c.runtime.Prepare(ctx, plan); err != nil {
		return nil, err
	}
	status, err := c.host.Get(ctx)
	if err != nil {
		return nil, err
	}
	if status != nil && status.Journal != nil && !status.Persisted {
		return nil, errors.New("work journal was not saved")
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	generation := plan.Transition.Generation
	if c.exit != nil && c.exit.generation == generation {
		encoded, err := json.Marshal(plan.Peer)
		if err != nil {
			return nil, err
		}
		sum := sha256.Sum256(encoded)
		clear(encoded)
		if sum != c.peerSum {
			return nil, ErrStale
		}
	}
	if !matchingJournal(status, generation, digest) {
		if status != nil && status.Journal != nil {
			previous := status.Journal
			expected := previous.B
			if previous.Phase != "open" {
				expected = previous.A.Union(previous.B)
			}
			if generation <= previous.Generation || !samePublicCoverage(plan.Transition.A, expected) {
				return nil, ErrStale
			}
		} else if a, _ := plan.Transition.A.coverage(); a != nil {
			return nil, ErrStale
		}
		if err := c.runtime.RequireCommittedIntent(ctx, plan.Transition); err != nil {
			return nil, err
		}
		status, err = c.step(ctx, HostCommand{Phase: "prepared", Transition: &plan.Transition})
		if err != nil {
			return nil, err
		}
	}
	phase := status.Journal.Phase
	if phase == "prepared" || phase == "covering" {
		status, err = c.step(ctx, HostCommand{Phase: "covered", Generation: generation, Digest: digest})
		if err != nil {
			return nil, err
		}
		phase = status.Journal.Phase
	}
	if phase != "covered" && phase != "armed" && phase != "committing" && phase != "final" && phase != "open" {
		return nil, errors.New("unknown work phase")
	}
	if !status.Address || !status.DNS {
		return nil, errors.New("work host readback is incomplete")
	}
	if c.retired != generation {
		c.barrier.mu.Lock()
		fresh := c.barrier.generation == 0
		c.barrier.mu.Unlock()
		if fresh && plan.Transition.A.nonempty() {
			if err := c.barrier.Restore(*status.Journal); err != nil {
				return nil, err
			}
		}
		if err := c.barrier.Seal(generation, next); err != nil {
			return nil, err
		}
		if err := c.runtime.Retire(ctx); err != nil {
			return nil, err
		}
		c.retired, c.ready = generation, false
	}
	if phase == "covered" {
		status, err = c.step(ctx, HostCommand{Phase: "armed", Generation: generation, Digest: digest})
		if err != nil {
			return nil, err
		}
		phase = status.Journal.Phase
	}
	if c.staged != generation {
		if next != nil {
			encoded, err := json.Marshal(plan.Peer)
			if err != nil {
				return nil, err
			}
			sum := sha256.Sum256(encoded)
			clear(encoded)
			if c.exit != nil && c.exit.generation == generation {
				if sum != c.peerSum {
					return nil, ErrStale
				}
			} else {
				c.exit, err = c.barrier.Stage(generation, plan.Peer)
				if err != nil {
					return nil, err
				}
				c.peerSum = sum
			}
		} else {
			c.exit = nil
		}
		if err := c.runtime.Stage(ctx, plan); err != nil {
			return nil, err
		}
		c.staged = generation
	}
	if phase == "armed" || phase == "committing" {
		status, err = c.step(ctx, HostCommand{Phase: "final", Generation: generation, Digest: digest})
		if err != nil {
			return nil, err
		}
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if err := c.barrier.Open(generation); err != nil {
		return nil, err
	}
	if phase != "open" {
		status, err = c.step(ctx, HostCommand{Phase: "open", Generation: generation, Digest: digest})
		if err != nil {
			return nil, err
		}
	}
	if next != nil {
		c.ready = false
		if err := c.runtime.Probe(ctx, c.exit); err != nil {
			return status, err
		}
	}
	c.ready = true
	return status, nil
}

func (p PublicCoverage) nonempty() bool { return len(p.Addresses)+len(p.Suffixes) != 0 }

func samePublicCoverage(a, b PublicCoverage) bool {
	left, err := a.coverage()
	if err != nil {
		return false
	}
	right, err := b.coverage()
	return err == nil && left.equal(right)
}
