package workpolicy

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"slices"
	"strings"
	"testing"
)

var errInjected = errors.New("injected interruption")

type transitionHost struct {
	status    *HostStatus
	trace     *[]string
	lost      string
	fail      string
	readError bool
	inspect   func(string)
	commands  []HostCommand
}

func (h *transitionHost) Get(context.Context) (*HostStatus, error) {
	if h.readError {
		return nil, errInjected
	}
	if h.status == nil {
		return &HostStatus{}, nil
	}
	data, _ := json.Marshal(h.status)
	var copy HostStatus
	json.Unmarshal(data, &copy)
	return &copy, nil
}

func (h *transitionHost) Put(ctx context.Context, command HostCommand) (*HostStatus, error) {
	*h.trace = append(*h.trace, "host:"+command.Phase)
	h.commands = append(h.commands, command)
	if h.inspect != nil {
		h.inspect(command.Phase)
	}
	if h.fail == command.Phase {
		return nil, errInjected
	}
	if command.Phase == "prepared" {
		sum, err := transitionDigest(*command.Transition)
		if err != nil {
			return nil, err
		}
		h.status = &HostStatus{Journal: &Journal{Transition: *command.Transition, Digest: sum, Phase: "prepared"}, Persisted: true}
	} else {
		if !matchingJournal(h.status, command.Generation, command.Digest) {
			return nil, ErrStale
		}
		h.status.Journal.Phase, h.status.Address, h.status.DNS = command.Phase, true, true
	}
	if command.Phase == h.lost {
		h.lost = ""
		return nil, errInjected
	}
	return h.Get(ctx)
}

type transitionRuntime struct {
	trace   *[]string
	barrier *Barrier
	t       *testing.T
	fail    string
	inspect func(string)
}

func (r *transitionRuntime) call(step string) error {
	*r.trace = append(*r.trace, "core:"+step)
	if r.inspect != nil {
		r.inspect(step)
	}
	if r.fail == step {
		return errInjected
	}
	return nil
}

func (r *transitionRuntime) Prepare(context.Context, Plan) error { return r.call("prepare") }
func (r *transitionRuntime) RequireCommittedIntent(context.Context, Transition) error {
	return r.call("save")
}
func (r *transitionRuntime) Retire(context.Context) error      { return r.call("retire") }
func (r *transitionRuntime) Stage(context.Context, Plan) error { return r.call("stage") }
func (r *transitionRuntime) Probe(_ context.Context, exit *WorkExit) error {
	if exit == nil || r.barrier.Claim(Destination{Host: "db.work.test"}) != (Claim{ViaWorkExit, exit.generation}) {
		r.t.Fatal("probe bypassed the opened generation")
	}
	return r.call("probe")
}

func nativePlan(generation uint64, a, b PublicCoverage) Plan {
	plan := Plan{
		Transition: Transition{Generation: generation, Tun: "RainClash", InterfaceID: 9, Resolver: netip.MustParseAddr("198.19.0.2"), A: a, B: b},
		Peer: Peer{Endpoint: netip.MustParseAddrPort("127.0.0.1:51820"), Local4: netip.MustParsePrefix("198.18.0.2/32"),
			Resolver: netip.MustParseAddrPort("198.18.0.1:53"), Allowed: []netip.Prefix{netip.MustParsePrefix("198.18.0.0/24")},
			PrivateKey: [32]byte{17}, PublicKey: [32]byte{9}},
	}
	if b.nonempty() {
		plan.Transition.PeerDigest, _ = plan.Peer.PublicDigest()
	}
	return plan
}

func emptyPublicCoverage() PublicCoverage { return PublicCoverage{[]string{}, []string{}} }
func nativeWorkCoverage() PublicCoverage {
	return PublicCoverage{[]string{"198.18.0.1/32"}, []string{"work.test"}}
}

func nativeCoordinator(t *testing.T) (*Coordinator, *transitionHost, *transitionRuntime, *[]string) {
	t.Helper()
	var trace []string
	var b Barrier
	h := &transitionHost{trace: &trace}
	r := &transitionRuntime{trace: &trace, barrier: &b, t: t}
	c := NewCoordinator(&b, h, r)
	t.Cleanup(func() {
		b.mu.Lock()
		exit := b.exit
		b.mu.Unlock()
		if exit != nil {
			exit.wg.Close()
		}
	})
	return c, h, r, &trace
}

func TestCoordinatorOrdersActivationAndDeactivation(t *testing.T) {
	c, h, r, trace := nativeCoordinator(t)
	plan := nativePlan(1, emptyPublicCoverage(), nativeWorkCoverage())
	dst := Destination{Host: "db.work.test"}
	r.inspect = func(step string) {
		if step == "retire" || step == "stage" {
			if claim := c.barrier.Claim(dst); claim != (Claim{Denied, 1}) {
				t.Fatalf("%s: premature work admission %+v", step, claim)
			}
		}
	}
	h.inspect = func(phase string) {
		if phase == "armed" || phase == "final" {
			if c.barrier.Claim(dst).Route != Denied {
				t.Fatalf("Core was open during %s", phase)
			}
		}
	}
	status, err := c.Switch(t.Context(), plan)
	if err != nil || !c.ready || status.Journal.Phase != "open" {
		t.Fatalf("activation: %+v %v", status, err)
	}
	want := []string{"core:prepare", "core:save", "host:prepared", "host:covered", "core:retire", "host:armed", "core:stage", "host:final", "host:open", "core:probe"}
	if !slices.Equal(*trace, want) {
		t.Fatalf("transition order: %v", *trace)
	}
	for _, command := range h.commands {
		data, _ := json.Marshal(command)
		if strings.Contains(string(data), "Key") || strings.Contains(string(data), "Peer") || strings.Contains(string(data), "Endpoint") {
			t.Fatal("private peer data escaped into the host journal protocol")
		}
	}
	r.inspect, h.inspect = nil, nil
	*trace = nil
	plan = nativePlan(2, nativeWorkCoverage(), emptyPublicCoverage())
	if _, err := c.Switch(t.Context(), plan); err != nil {
		t.Fatal(err)
	}
	if c.barrier.Claim(dst).Route != Outside || !c.ready || slices.Contains(*trace, "core:probe") {
		t.Fatalf("deactivation did not release work: %v", *trace)
	}
}

func TestCoordinatorReconcilesLostHostAcknowledgements(t *testing.T) {
	for _, lost := range []string{"prepared", "covered", "armed", "final", "open"} {
		t.Run(lost, func(t *testing.T) {
			c, h, _, trace := nativeCoordinator(t)
			h.lost = lost
			if _, err := c.Switch(t.Context(), nativePlan(1, emptyPublicCoverage(), nativeWorkCoverage())); err != nil {
				t.Fatal(err)
			}
			count := 0
			for _, step := range *trace {
				if step == "host:"+lost {
					count++
				}
			}
			if !c.ready || count != 1 {
				t.Fatalf("lost ACK was not reconciled: %v", *trace)
			}
		})
	}
}

func TestCoordinatorKeepsUnionClosedOnStageFailureAndRetries(t *testing.T) {
	for _, fail := range []string{"retire", "stage"} {
		t.Run(fail, func(t *testing.T) {
			c, h, r, _ := nativeCoordinator(t)
			r.fail = fail
			plan := nativePlan(1, emptyPublicCoverage(), nativeWorkCoverage())
			if _, err := c.Switch(t.Context(), plan); !errors.Is(err, errInjected) {
				t.Fatal(err)
			}
			if c.barrier.Claim(Destination{Host: "db.work.test"}) != (Claim{Denied, 1}) || c.ready {
				t.Fatal("failure opened work admission")
			}
			if h.status.Journal.Phase != "covered" && h.status.Journal.Phase != "armed" {
				t.Fatal("host released the old guard before staging")
			}
			r.fail = ""
			if _, err := c.Switch(t.Context(), plan); err != nil {
				t.Fatal(err)
			}
			if !c.ready {
				t.Fatal("retry never reached ready")
			}
		})
	}
}

func TestCoordinatorRestartsEveryPublicPhase(t *testing.T) {
	for _, phase := range []string{"prepared", "covering", "covered", "armed", "committing", "final", "open"} {
		t.Run(phase, func(t *testing.T) {
			c, h, _, _ := nativeCoordinator(t)
			plan := nativePlan(2, nativeWorkCoverage(), nativeWorkCoverage())
			sum, _ := transitionDigest(plan.Transition)
			h.status = &HostStatus{Journal: &Journal{Transition: plan.Transition, Phase: phase, Digest: sum}, Address: phase != "prepared", DNS: phase != "prepared", Persisted: true}
			if err := c.barrier.Restore(*h.status.Journal); err != nil {
				t.Fatal(err)
			}
			if _, err := c.Switch(t.Context(), plan); err != nil {
				t.Fatal(err)
			}
			if c.barrier.Claim(Destination{Host: "db.work.test"}) != (Claim{ViaWorkExit, 2}) || !c.ready {
				t.Fatal("restarted transition failed")
			}
		})
	}
}

func TestCoordinatorProbeFailureRetainsWorkOwnership(t *testing.T) {
	c, _, r, _ := nativeCoordinator(t)
	r.fail = "probe"
	plan := nativePlan(1, emptyPublicCoverage(), nativeWorkCoverage())
	status, err := c.Switch(t.Context(), plan)
	if !errors.Is(err, errInjected) || status.Journal.Phase != "open" || c.ready {
		t.Fatalf("probe failure: %+v %v", status, err)
	}
	if c.barrier.Claim(Destination{Host: "db.work.test"}) != (Claim{ViaWorkExit, 1}) {
		t.Fatal("unreachable peer fell back to personal routing")
	}
	r.fail = ""
	if _, err := c.Switch(t.Context(), plan); err != nil || !c.ready {
		t.Fatalf("probe retry: %v", err)
	}
}

func TestCoordinatorPrepareFailureLeavesAWorking(t *testing.T) {
	c, h, r, _ := nativeCoordinator(t)
	if _, err := c.Switch(t.Context(), nativePlan(1, emptyPublicCoverage(), nativeWorkCoverage())); err != nil {
		t.Fatal(err)
	}
	r.fail = "prepare"
	if _, err := c.Switch(t.Context(), nativePlan(2, nativeWorkCoverage(), emptyPublicCoverage())); !errors.Is(err, errInjected) {
		t.Fatal(err)
	}
	if h.status.Journal.Generation != 1 || c.barrier.Claim(Destination{Host: "db.work.test"}) != (Claim{ViaWorkExit, 1}) {
		t.Fatal("failed prepare revoked A")
	}
}

func TestCoordinatorCanDeactivateInterruptedActivationWithoutPeerKeys(t *testing.T) {
	for _, phase := range []string{"prepared", "covering", "covered", "armed", "committing", "final", "open"} {
		t.Run(phase, func(t *testing.T) {
			c, h, _, trace := nativeCoordinator(t)
			previous := nativePlan(1, emptyPublicCoverage(), nativeWorkCoverage()).Transition
			sum, _ := transitionDigest(previous)
			h.status = &HostStatus{Journal: &Journal{Transition: previous, Phase: phase, Digest: sum}, Persisted: true, Address: phase != "prepared", DNS: phase != "prepared"}
			if err := c.barrier.Restore(*h.status.Journal); err != nil {
				t.Fatal(err)
			}
			from := previous.A.Union(previous.B)
			if phase == "open" {
				from = previous.B
			}
			off := nativePlan(2, from, emptyPublicCoverage())
			off.Peer = Peer{}
			if _, err := c.Switch(t.Context(), off); err != nil {
				t.Fatal(err)
			}
			if !c.ready || c.barrier.Claim(Destination{Host: "db.work.test"}).Route != Outside || slices.Contains(*trace, "core:probe") {
				t.Fatalf("interrupted deactivation: %v", *trace)
			}
		})
	}
}

func TestCoordinatorRejectsPeerChangeWithinAnOpenedGeneration(t *testing.T) {
	c, _, _, _ := nativeCoordinator(t)
	plan := nativePlan(1, emptyPublicCoverage(), nativeWorkCoverage())
	if _, err := c.Switch(t.Context(), plan); err != nil {
		t.Fatal(err)
	}
	plan.Peer.PrivateKey[0]++
	if _, err := c.Switch(t.Context(), plan); !errors.Is(err, ErrStale) {
		t.Fatalf("changed peer reused generation: %v", err)
	}
}

func TestCoordinatorRejectsPeerSubstitutionAfterRecovery(t *testing.T) {
	for _, phase := range []string{"prepared", "covered", "armed", "final", "open"} {
		for _, rebound := range []bool{false, true} {
			t.Run(phase+fmt.Sprint(rebound), func(t *testing.T) {
				c, host, _, _ := nativeCoordinator(t)
				plan := nativePlan(7, emptyPublicCoverage(), nativeWorkCoverage())
				digest, _ := transitionDigest(plan.Transition)
				host.status = &HostStatus{Journal: &Journal{Transition: plan.Transition, Phase: phase, Digest: digest}, Address: true, DNS: true, Persisted: true}
				if err := c.barrier.Restore(*host.status.Journal); err != nil {
					t.Fatal(err)
				}
				substitution := plan.Clone()
				substitution.Peer.PublicKey[0]++
				if rebound {
					substitution.Transition.PeerDigest, _ = substitution.Peer.PublicDigest()
				}
				if _, err := c.Switch(t.Context(), substitution); !errors.Is(err, ErrStale) {
					t.Fatalf("recovered generation accepted another peer: %v", err)
				}
				if len(host.commands) != 0 || c.barrier.Claim(Destination{Host: "db.work.test"}).Route != Denied {
					t.Fatal("rejected peer changed host coverage or admission")
				}
				if _, err := c.Switch(t.Context(), plan); err != nil {
					t.Fatalf("unchanged peer did not resume: %v", err)
				}
			})
		}
	}
}

func TestCoordinatorResumesWithANewTunIdentityWithoutReleasingTheOldUnion(t *testing.T) {
	for _, phase := range []string{"prepared", "covering", "covered", "armed", "committing", "final"} {
		t.Run(phase, func(t *testing.T) {
			c, h, r, _ := nativeCoordinator(t)
			oldA := PublicCoverage{Addresses: []string{"192.0.2.0/24"}, Suffixes: []string{"old.work.test"}}
			previous := nativePlan(7, oldA, nativeWorkCoverage()).Transition
			digest, _ := transitionDigest(previous)
			h.status = &HostStatus{Journal: &Journal{Transition: previous, Phase: phase, Digest: digest}, Persisted: true}
			if err := c.barrier.Restore(*h.status.Journal); err != nil {
				t.Fatal(err)
			}
			plan := nativePlan(8, previous.B, nativeWorkCoverage())
			plan.Transition.InterfaceID++
			if _, err := c.Switch(t.Context(), plan); !errors.Is(err, ErrStale) {
				t.Fatalf("resume discarded old A: %v", err)
			}
			plan.Transition.A = previous.A.Union(previous.B)
			r.inspect = func(step string) {
				if step == "retire" || step == "stage" {
					for _, destination := range []Destination{{IP: netip.MustParseAddr("192.0.2.1")}, {Host: "db.work.test"}} {
						if claim := c.barrier.Claim(destination); claim != (Claim{Denied, 8}) {
							t.Fatalf("resume released coverage during %s: %+v", step, claim)
						}
					}
				}
			}
			if status, err := c.Switch(t.Context(), plan); err != nil || status.Journal.Generation != 8 || !c.ready {
				t.Fatalf("resume with replacement TUN: %+v %v", status, err)
			}
			if c.barrier.Claim(Destination{IP: netip.MustParseAddr("192.0.2.1")}).Route != Outside {
				t.Fatal("old-only addresses were not released by the confirmed final boundary")
			}
		})
	}
}
