//go:build (linux && !android) || windows

package core

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/netip"
	"slices"
	"testing"

	"core/workpolicy"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/hub/route"
	"github.com/metacubex/mihomo/tunnel"
)

type workRuntimeHost struct {
	status  *workpolicy.HostStatus
	trace   []string
	inspect func(string)
}

func (h *workRuntimeHost) Get(context.Context) (*workpolicy.HostStatus, error) { return h.status, nil }
func (h *workRuntimeHost) Put(_ context.Context, command workpolicy.HostCommand) (*workpolicy.HostStatus, error) {
	h.trace = append(h.trace, command.Phase)
	if h.inspect != nil {
		h.inspect(command.Phase)
	}
	if command.Transition != nil {
		data, _ := json.Marshal(command.Transition)
		digest := sha256.Sum256(data)
		h.status = &workpolicy.HostStatus{Journal: &workpolicy.Journal{Transition: *command.Transition, Digest: hex.EncodeToString(digest[:])}, Persisted: true}
	}
	h.status.Journal.Phase = command.Phase
	h.status.Address, h.status.DNS = command.Phase != "prepared", command.Phase != "prepared"
	return h.status, nil
}

type workRuntimeAuthority struct {
	saved   []workpolicy.Transition
	failure error
	save    func(workpolicy.Transition) error
}

func (a *workRuntimeAuthority) VerifyWork(context.Context, workpolicy.Plan) error { return a.failure }
func (a *workRuntimeAuthority) RequireCommittedIntent(_ context.Context, transition workpolicy.Transition) error {
	if a.save != nil {
		if err := a.save(transition); err != nil {
			return err
		}
	}
	a.saved = append(a.saved, transition)
	return nil
}

func TestWorkRuntimeDisablesRecoveredCoverageWithoutAnInterfaceOrProfile(t *testing.T) {
	previousBarrier, previousConfig, previousParams := workBarrier, currentConfig, lastSetupParams
	previousOwner, previousTransport, previousStopped := desktopWorkOwner.controller, desktopTransports.Load(), desktopTransportsStopped
	previousRecovery, previousStatus, previousHost := recoveryStatus.Load(), workStatus.Load(), workHostStatus.Load()
	old := workpolicy.NewTransportDomain()
	workBarrier, currentConfig, lastSetupParams = &workpolicy.Barrier{}, nil, nil
	desktopWorkOwner.controller = nil
	desktopTransports.Store(old)
	desktopTransportsStopped = false
	t.Cleanup(func() {
		stopDesktopWork()
		workBarrier, currentConfig, lastSetupParams = previousBarrier, previousConfig, previousParams
		desktopWorkOwner.controller = previousOwner
		desktopTransports.Store(previousTransport)
		desktopTransportsStopped = previousStopped
		recoveryStatus.Store(previousRecovery)
		workStatus.Store(previousStatus)
		workHostStatus.Store(previousHost)
		extensionManager.PauseNetwork(false)
	})
	empty := workpolicy.PublicCoverage{Addresses: []string{}, Suffixes: []string{}}
	covered := workpolicy.PublicCoverage{Addresses: []string{"198.18.0.1/32"}, Suffixes: []string{"work.test"}}
	oldTransition := workpolicy.Transition{Generation: 8, Tun: "removed-tun", InterfaceID: 451, Resolver: netip.MustParseAddr("198.19.0.2"), A: empty, B: covered}
	oldTransition.PeerDigest = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	data, _ := json.Marshal(oldTransition)
	digest := sha256.Sum256(data)
	host := &workRuntimeHost{status: &workpolicy.HostStatus{Journal: &workpolicy.Journal{Transition: oldTransition, Phase: "armed", Digest: hex.EncodeToString(digest[:])}, Persisted: true, Address: true, DNS: true}}
	if err := RestoreDesktopWork(host.status); err != nil {
		t.Fatal(err)
	}
	if err := route.MutationPolicyHook(); err == nil {
		t.Fatal("REST mutation accepted during mandatory recovery")
	}
	authority := &workRuntimeAuthority{}
	owner, err := NewDesktopWorkController(host, authority)
	if err != nil {
		t.Fatal(err)
	}
	host.inspect = func(phase string) {
		if phase == "armed" || phase == "final" {
			if workBarrier.Claim(workpolicy.Destination{Host: "db.work.test"}).Route != workpolicy.Denied {
				t.Fatal("recovery coverage opened before Helper final")
			}
			if err := old.Run(func(context.Context) error { return nil }); !errors.Is(err, workpolicy.ErrStale) {
				t.Fatal("old transport survived armed")
			}
		}
	}
	next := oldTransition
	next.Generation, next.A, next.B = 9, covered, empty
	next.PeerDigest = ""
	if _, err := owner.Switch(t.Context(), workpolicy.Plan{Transition: next}, WorkProbe{}); err != nil {
		t.Fatal(err)
	}
	if workBarrier.Active() || !workRecoveryAllows(setupConfigMethod) {
		t.Fatal("confirmed disable did not release recovery")
	}
	if err := route.MutationPolicyHook(); err != nil {
		t.Fatalf("confirmed off retained the REST guard: %v", err)
	}
	if !slices.Equal(host.trace, []string{"prepared", "covered", "armed", "final", "open"}) || len(authority.saved) != 1 {
		t.Fatalf("transition trace %v, saved %d", host.trace, len(authority.saved))
	}
	if _, err := NewDesktopWorkController(host, authority); err == nil {
		t.Fatal("a second native owner was accepted")
	}
	stopDesktopWork()
	if _, err := owner.Switch(t.Context(), workpolicy.Plan{Transition: next}, WorkProbe{}); !errors.Is(err, context.Canceled) {
		t.Fatalf("transition after shutdown: %v", err)
	}
	if err := retireDesktopTransports(); !errors.Is(err, workpolicy.ErrStale) {
		t.Fatalf("shutdown allowed a fresh transport generation: %v", err)
	}
}

func TestWorkReplayPreservesSelectionsMadeDuringRebuild(t *testing.T) {
	previous := tunnel.AllProxies()
	t.Cleanup(func() { tunnel.UpdateProxies(previous, nil); workSelectionReplay = nil })
	old := selectorGroup(t, "group", "a", "b", "c")
	tunnel.UpdateProxies(map[string]C.Proxy{"group": old}, nil)
	workSelectionReplay = map[string]string{"group": "a"}
	if result := changeProxy(&ChangeProxyParams{GroupName: "group", ProxyName: "b"}); result.Message != "" {
		t.Fatal(result.Message)
	}
	rebuilt := selectorGroup(t, "group", "a", "b", "c")
	tunnel.UpdateProxies(map[string]C.Proxy{"group": rebuilt}, nil)
	if result := changeProxy(&ChangeProxyParams{GroupName: "group", ProxyName: "c"}); result.Message != "" {
		t.Fatal(result.Message)
	}
	patchSelectGroup(map[string]string{"group": "a"})
	if got := groupNow(t, rebuilt); got != "c" {
		t.Fatalf("replay overwrote the latest pick: %s", got)
	}
}
