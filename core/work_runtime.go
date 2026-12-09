//go:build (linux && !android) || windows

package core

import (
	"context"
	"errors"
	"fmt"
	"maps"
	"sync"

	"core/workpolicy"

	"core/extensions"
	"github.com/metacubex/mihomo/component/resolver"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/dns"
	"github.com/metacubex/mihomo/listener"
	"github.com/metacubex/mihomo/tunnel"
	"net"
)

// DesktopWorkAuthority binds requests to precommitted application intent and registration.
// The public Helper journal remains the authority for recovery and host coverage.
type DesktopWorkAuthority interface {
	VerifyWork(context.Context, workpolicy.Plan) error
	RequireCommittedIntent(context.Context, workpolicy.Transition) error
}

type WorkProbe struct {
	URL    string
	Status int
}

type DesktopWorkController struct {
	mu          sync.Mutex
	coordinator *workpolicy.Coordinator
	runtime     *desktopWorkRuntime
	cancel      context.CancelFunc
	ctx         context.Context
}

type desktopWorkRuntime struct {
	authority DesktopWorkAuthority
	revision  uint64
	locks     *siteLockState
	probe     WorkProbe
	disabling bool
}

var desktopWorkOwner struct {
	sync.Mutex
	controller *DesktopWorkController
}

func NewDesktopWorkController(host workpolicy.Host, authority DesktopWorkAuthority) (*DesktopWorkController, error) {
	if host == nil || authority == nil {
		return nil, errors.New("work requires an authenticated Helper and device authority")
	}
	desktopWorkOwner.Lock()
	defer desktopWorkOwner.Unlock()
	if desktopWorkOwner.controller != nil {
		return nil, errors.New("desktop work controller already exists")
	}
	ctx, cancel := context.WithCancel(context.Background())
	runtime := &desktopWorkRuntime{authority: authority}
	owner := &DesktopWorkController{runtime: runtime, ctx: ctx, cancel: cancel}
	owner.coordinator = workpolicy.NewCoordinator(workBarrier, host, runtime)
	desktopWorkOwner.controller = owner
	return owner, nil
}

func (c *DesktopWorkController) Switch(ctx context.Context, plan workpolicy.Plan, probe WorkProbe) (*workpolicy.HostStatus, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.switchLocked(ctx, plan, probe)
}

func (c *DesktopWorkController) submit(ctx context.Context, plan workpolicy.Plan, probe WorkProbe, authority DesktopWorkAuthority) (*workpolicy.HostStatus, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.runtime.authority = authority
	return c.switchLocked(ctx, plan, probe)
}

func (c *DesktopWorkController) switchLocked(ctx context.Context, plan workpolicy.Plan, probe WorkProbe) (*workpolicy.HostStatus, error) {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	stop := context.AfterFunc(c.ctx, cancel)
	defer stop()
	if err := c.ctx.Err(); err != nil {
		return nil, err
	}
	plan = plan.Clone()
	c.runtime.probe = probe
	status, err := c.coordinator.Switch(ctx, plan)
	if status != nil {
		workHostStatus.Store(status)
	}
	report := c.coordinator.Status()
	workStatus.Store(&report)
	if err == nil && len(plan.Transition.B.Addresses)+len(plan.Transition.B.Suffixes) == 0 {
		extensionManager.PauseNetwork(false)
		recoveryStatus.Store(nil)
	}
	return status, err
}

func stopDesktopWork() {
	desktopWorkOwner.Lock()
	owner := desktopWorkOwner.controller
	if owner != nil {
		owner.cancel()
	}
	desktopWorkOwner.Unlock()
	if owner != nil {
		stopDesktopTransports()
	}
}

func (r *desktopWorkRuntime) Prepare(ctx context.Context, plan workpolicy.Plan) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if err := r.authority.VerifyWork(ctx, plan.Clone()); err != nil {
		return err
	}
	configMu.Lock()
	defer configMu.Unlock()
	r.disabling = len(plan.Transition.B.Addresses)+len(plan.Transition.B.Suffixes) == 0
	if !r.disabling && (currentConfig == nil || lastSetupParams == nil || !isRunning.Load() || onDemandPaused.Load()) {
		return errors.New("work requires an applied profile and a running personal TUN")
	}
	if !r.disabling {
		status := workBarrier.Status()
		resuming := status.Blocked && status.Generation == plan.Transition.Generation
		if err := validateDesktopWorkTun(plan.Transition, resuming); err != nil {
			return err
		}
	}
	if len(plan.Transition.B.Addresses)+len(plan.Transition.B.Suffixes) > 0 {
		if extensionManager.HasSubprocessHistory() {
			return errors.New("restart Core before enabling strict work protection after running extension code")
		}
		if r.probe.URL != "" {
			if err := plan.ValidateProbe(r.probe.URL, r.probe.Status); err != nil {
				return err
			}
		}
		for name, proxy := range tunnel.AllProxies() {
			if proxy.Type() == C.Extension {
				return fmt.Errorf("proxy %s: %s nodes require disabling strict work protection", name, extensions.TypeName)
			}
		}
	}
	if state := siteLocks.Load(); state != nil && !r.disabling {
		if problems := state.set.WorkCompatibility(); len(problems) > 0 {
			return fmt.Errorf("site lock %s: %s", problems[0].ID, problems[0].Message)
		}
	}
	r.revision, r.locks = configRevision, siteLocks.Load()
	return nil
}

func (r *desktopWorkRuntime) RequireCommittedIntent(ctx context.Context, transition workpolicy.Transition) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	return r.authority.RequireCommittedIntent(ctx, workpolicy.Plan{Transition: transition}.Clone().Transition)
}

func (r *desktopWorkRuntime) current(ctx context.Context) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if r.revision != configRevision || r.locks != siteLocks.Load() {
		return errors.New("personal configuration or site locks changed during the work transition")
	}
	if !r.disabling && (!isRunning.Load() || onDemandPaused.Load() || currentConfig == nil || lastSetupParams == nil) {
		return errors.New("personal TUN stopped during the work transition")
	}
	return nil
}

func (r *desktopWorkRuntime) Retire(ctx context.Context) error {
	configMu.Lock()
	err := r.current(ctx)
	configMu.Unlock()
	if err != nil {
		return err
	}
	// Callbacks completing a revoked update can acquire configMu.
	extensionManager.PauseNetwork(true)
	if !r.disabling && extensionManager.HasSubprocessHistory() {
		return errors.New("extension code ran during preparation; restart Core to recover strict work protection")
	}
	retireTelegramTransport()
	stopGeoUpdater()
	if err := retireDesktopTransports(); err != nil {
		return err
	}
	configMu.Lock()
	defer configMu.Unlock()
	if err := r.current(ctx); err != nil {
		return err
	}
	listener.StopProxyListeners()
	listener.PatchInboundListeners(nil, tunnel.Tunnel, true)
	listener.PatchTunnel(nil, tunnel.Tunnel)
	dns.ReCreateServer("", nil, nil)
	resolver.DefaultHostMapper = nil
	return nil
}

func (r *desktopWorkRuntime) Stage(ctx context.Context, plan workpolicy.Plan) error {
	configMu.Lock()
	defer configMu.Unlock()
	if err := r.current(ctx); err != nil {
		return err
	}
	if r.disabling && (currentConfig == nil || lastSetupParams == nil || !isRunning.Load() || onDemandPaused.Load() || desktopWorkTun.Load() == nil) {
		return nil
	}
	if !r.disabling {
		if err := validateDesktopWorkTun(plan.Transition, true); err != nil {
			return err
		}
	}
	params := cloneSetupParams(lastSetupParams)
	if params == nil {
		return errors.New("cannot rebuild the applied profile")
	}
	params.TestURL, params.SkipCertVerify = currentTestURL(), skipCertVerify.Load()
	selectMu.Lock()
	params.SelectedMap = make(map[string]string)
	for name, proxy := range tunnel.AllProxies() {
		if group, ok := adapterAs[pickableGroup](proxy); ok {
			params.SelectedMap[name] = group.Now()
		}
	}
	workSelectionReplay = maps.Clone(params.SelectedMap)
	selectMu.Unlock()
	defer func() { selectMu.Lock(); workSelectionReplay = nil; selectMu.Unlock() }()
	if err := applyConfigLocked(params, true); err != nil {
		return err
	}
	r.revision, r.locks = configRevision, siteLocks.Load()
	if err := stageDesktopTransports(); err != nil {
		return err
	}
	if !r.disabling {
		if err := validateDesktopWorkTun(plan.Transition, false); err != nil {
			return err
		}
	}
	if err := stageTelegramTransport(); err != nil {
		return err
	}
	return ctx.Err()
}

func (r *desktopWorkRuntime) Probe(ctx context.Context, exit *workpolicy.WorkExit) error {
	if r.probe.URL == "" {
		return exit.ProbeDNS(ctx)
	}
	return exit.Probe(ctx, r.probe.URL, r.probe.Status)
}

func validateDesktopWorkTun(transition workpolicy.Transition, retired bool) error {
	tun := desktopWorkTun.Load()
	if tun == nil {
		return errors.New("enable the personal TUN before strict work protection")
	}
	tun.mu.Lock()
	defer tun.mu.Unlock()
	if tun.closed || !tun.started || !retired && (tun.stack == nil || tun.view == nil) {
		return net.ErrClosed
	}
	select {
	case <-tun.done:
		return net.ErrClosed
	default:
	}
	if tun.options.TunOptions.Name != transition.Tun || tun.identity == 0 || tun.identity != transition.InterfaceID {
		return errors.New("work TUN identity does not match the running interface")
	}
	identity, err := workTunIdentity(transition.Tun)
	if err != nil || identity != tun.identity {
		return errors.New("work TUN was replaced or removed")
	}
	for _, prefix := range tun.options.TunOptions.Inet4Address {
		if prefix.Addr().Next() == transition.Resolver {
			return nil
		}
	}
	return errors.New("work resolver is outside the running TUN DNS interception")
}
