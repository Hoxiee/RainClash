//go:build (linux && !android) || windows

package core

import (
	"bytes"
	"context"
	"crypto/ecdh"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"io"
	"math"
	"net"
	"net/netip"
	"reflect"
	"regexp"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode/utf8"

	"core/workpolicy"
	"github.com/metacubex/mihomo/component/resolver"
)

type workConfigSnapshot struct {
	Endpoint            string                    `json:"endpoint"`
	Resolver            string                    `json:"resolver"`
	PeerPublicKey       string                    `json:"peerPublicKey"`
	LocalAddresses      []string                  `json:"localAddresses"`
	AllowedIPs          []string                  `json:"allowedIPs"`
	Coverage            workpolicy.PublicCoverage `json:"coverage"`
	MTU                 int                       `json:"mtu"`
	PersistentKeepalive int                       `json:"persistentKeepalive"`
	ProbeURL            string                    `json:"probeUrl"`
	ProbeStatus         int                       `json:"probeStatus"`
}

type workNetworkSnapshot struct {
	ID       string             `json:"id"`
	Name     string             `json:"name"`
	Revision int64              `json:"revision"`
	Created  int64              `json:"createdAtMillis"`
	Config   workConfigSnapshot `json:"config"`
}

type workDeviceSnapshot struct {
	ID        string `json:"id"`
	NetworkID string `json:"networkId"`
	PublicKey string `json:"publicKey"`
	SecretRef string `json:"secretRef"`
	Created   int64  `json:"createdAtMillis"`
}

type workIntentSnapshot struct {
	Transition      workpolicy.Transition `json:"transition"`
	Endpoint        string                `json:"endpoint"`
	Requested       int64                 `json:"requestedAtMillis"`
	NetworkID       string                `json:"networkId"`
	DeviceID        string                `json:"deviceId"`
	NetworkRevision int64                 `json:"networkRevision"`
}

type workSecrets struct {
	PrivateKey   string `json:"privateKey"`
	PresharedKey string `json:"presharedKey"`
}

type workRequest struct {
	Network *workNetworkSnapshot `json:"network"`
	Device  *workDeviceSnapshot  `json:"device"`
	Secrets workSecrets          `json:"secrets"`
	Intent  *workIntentSnapshot  `json:"intent"`
	Resume  bool                 `json:"resume"`
}

type workPrepared struct {
	Transition workpolicy.Transition `json:"transition"`
	Endpoint   string                `json:"endpoint"`
}

type workReport struct {
	Host    *workpolicy.HostStatus `json:"host"`
	Core    workpolicy.Status      `json:"core"`
	Failure string                 `json:"failure,omitempty"`
}

var workCommands struct {
	sync.Mutex
	controller *DesktopWorkController
	prepared   string
}

var workCommandHost atomic.Pointer[workpolicy.HostClient]

func ConfigureDesktopWork(dial func(context.Context, string, string) (net.Conn, error)) {
	workCommands.Lock()
	defer workCommands.Unlock()
	workCommandHost.Store(workpolicy.NewHostClient(dial))
	workCommands.controller, workCommands.prepared = nil, ""
}

func workFailure(code string) error {
	return &MethodError{Code: code, Message: code}
}

func publicWorkSubmission(request workRequest, prepared workPrepared) string {
	data, _ := json.Marshal(struct {
		Network  *workNetworkSnapshot
		Device   *workDeviceSnapshot
		Prepared workPrepared
	}{request.Network, request.Device, prepared})
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

func decodeWorkRequest(call *MethodCall) (workRequest, error) {
	defer func() { clear(call.Arguments); call.Arguments = nil }()
	var request workRequest
	if len(call.Arguments) > 128<<10 {
		return request, workFailure("work_invalid")
	}
	decoder := json.NewDecoder(bytes.NewReader(call.Arguments))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&request); err != nil {
		return workRequest{}, workFailure("work_invalid")
	}
	if decoder.Decode(new(any)) != io.EOF {
		return workRequest{}, workFailure("work_invalid")
	}
	return request, nil
}

var workSecretReference = regexp.MustCompile(`^work\.[a-zA-Z0-9_-]{16,80}$`)

func workKey(value string) ([32]byte, error) {
	var result [32]byte
	decoded, err := base64.StdEncoding.DecodeString(value)
	if err != nil || len(decoded) != len(result) || base64.StdEncoding.EncodeToString(decoded) != value {
		return result, workFailure("work_invalid_key")
	}
	copy(result[:], decoded)
	clear(decoded)
	if result == [32]byte{} {
		return result, workFailure("work_invalid_key")
	}
	return result, nil
}

func requestPeer(request workRequest, endpoint string) (workpolicy.Peer, error) {
	var peer workpolicy.Peer
	network, device := request.Network, request.Device
	if network == nil || device == nil || network.ID == "" || device.ID == "" ||
		device.NetworkID != network.ID || network.Revision < 1 || utf8.RuneCountInString(network.Name) > 256 || strings.TrimSpace(network.Name) == "" || !workSecretReference.MatchString(device.SecretRef) {
		return peer, workFailure("work_invalid_registration")
	}
	cfg := network.Config
	if len(cfg.LocalAddresses) == 0 || len(cfg.LocalAddresses) > 2 || len(cfg.AllowedIPs) > 4096 ||
		len(cfg.Coverage.Addresses)+len(cfg.Coverage.Suffixes) == 0 || len(cfg.Coverage.Addresses)+len(cfg.Coverage.Suffixes) > 1024 ||
		cfg.MTU < 1280 || cfg.MTU > 9000 || cfg.PersistentKeepalive < 0 || cfg.PersistentKeepalive > 65535 {
		return peer, workFailure("work_invalid")
	}
	var err error
	peer.Endpoint, err = netip.ParseAddrPort(endpoint)
	if err != nil || peer.Endpoint.Port() == 0 || peer.Endpoint.Addr().Zone() != "" || peer.Endpoint.Addr().Is4In6() || peer.Endpoint.Addr().IsUnspecified() || peer.Endpoint.Addr().IsMulticast() {
		return peer, workFailure("work_invalid_endpoint")
	}
	address, err := netip.ParseAddr(cfg.Resolver)
	if err != nil || address.Zone() != "" || address.Is4In6() || address.IsUnspecified() || address.IsMulticast() {
		return peer, workFailure("work_invalid_resolver")
	}
	peer.Resolver = netip.AddrPortFrom(address, 53)
	for _, local := range cfg.LocalAddresses {
		prefix, err := netip.ParsePrefix(local)
		if err != nil || prefix.Addr().Is4In6() || prefix.Addr().IsUnspecified() || prefix.Addr().IsMulticast() {
			return peer, workFailure("work_invalid")
		}
		if prefix.Addr().Is4() && !peer.Local4.IsValid() {
			peer.Local4 = prefix
		} else if prefix.Addr().Is6() && !peer.Local6.IsValid() {
			peer.Local6 = prefix
		} else {
			return peer, workFailure("work_invalid")
		}
	}
	for _, value := range cfg.AllowedIPs {
		prefix, err := netip.ParsePrefix(value)
		if err != nil || prefix.Addr().Is4In6() {
			return peer, workFailure("work_invalid")
		}
		peer.Allowed = append(peer.Allowed, prefix)
	}
	if address.Is4() && !peer.Local4.IsValid() || address.Is6() && !peer.Local6.IsValid() {
		return peer, workFailure("work_invalid_resolver")
	}
	for _, value := range cfg.Coverage.Addresses {
		prefix, err := netip.ParsePrefix(value)
		if err != nil || prefix.Addr().Is4() && !peer.Local4.IsValid() || prefix.Addr().Is6() && !peer.Local6.IsValid() {
			return peer, workFailure("work_invalid")
		}
	}
	peer.PrivateKey, err = workKey(request.Secrets.PrivateKey)
	if err != nil {
		return peer, err
	}
	peer.PublicKey, err = workKey(cfg.PeerPublicKey)
	if err != nil {
		return peer, err
	}
	if request.Secrets.PresharedKey != "" {
		peer.PresharedKey, err = workKey(request.Secrets.PresharedKey)
		if err != nil {
			return peer, err
		}
	}
	key, _ := ecdh.X25519().NewPrivateKey(peer.PrivateKey[:])
	if base64.StdEncoding.EncodeToString(key.PublicKey().Bytes()) != device.PublicKey {
		return peer, workFailure("work_device_mismatch")
	}
	public, err := json.Marshal(struct {
		Network *workNetworkSnapshot
		Device  *workDeviceSnapshot
	}{network, device})
	if err != nil {
		return peer, workFailure("work_invalid")
	}
	sum := sha256.Sum256(public)
	peer.Registration = hex.EncodeToString(sum[:])
	peer.MTU, peer.PersistentKeepalive = cfg.MTU, cfg.PersistentKeepalive
	return peer, nil
}

func workFrom(status *workpolicy.HostStatus) workpolicy.PublicCoverage {
	if status == nil || status.Journal == nil {
		return workpolicy.PublicCoverage{Addresses: []string{}, Suffixes: []string{}}
	}
	j := status.Journal
	if j.Phase == "open" {
		return j.B
	}
	return j.A.Union(j.B)
}

func workTunTransition(generation uint64, from, to workpolicy.PublicCoverage) (workpolicy.Transition, error) {
	tun := desktopWorkTun.Load()
	if tun == nil {
		return workpolicy.Transition{}, workFailure("work_tun_required")
	}
	tun.mu.Lock()
	defer tun.mu.Unlock()
	if tun.closed || !tun.started || len(tun.options.TunOptions.Inet4Address) == 0 {
		return workpolicy.Transition{}, workFailure("work_tun_required")
	}
	return workpolicy.Transition{Generation: generation, Tun: tun.options.TunOptions.Name, InterfaceID: tun.identity,
		Resolver: tun.options.TunOptions.Inet4Address[0].Addr().Next(), A: from, B: to}, nil
}

func resolveWorkEndpoint(ctx context.Context, original string, from, to workpolicy.PublicCoverage) (string, error) {
	host, port, err := net.SplitHostPort(original)
	if err != nil {
		return "", workFailure("work_invalid_endpoint")
	}
	if from.Contains(workpolicy.Destination{Host: host}) || to.Contains(workpolicy.Destination{Host: host}) {
		return "", workFailure("work_invalid_endpoint")
	}
	var ips []netip.Addr
	if ip, err := netip.ParseAddr(host); err == nil {
		ips = []netip.Addr{ip}
	} else {
		ips, err = resolver.LookupIP(ctx, host)
		if err != nil || len(ips) == 0 {
			return "", workFailure("work_endpoint_unavailable")
		}
	}
	for _, ip := range ips {
		if !ip.IsValid() || ip.Is4In6() || ip.Zone() != "" || from.Contains(workpolicy.Destination{IP: ip}) || to.Contains(workpolicy.Destination{IP: ip}) {
			return "", workFailure("work_invalid_endpoint")
		}
	}
	return net.JoinHostPort(ips[0].String(), port), nil
}

type committedWorkAuthority struct{ plan workpolicy.Plan }

func (a *committedWorkAuthority) VerifyWork(ctx context.Context, plan workpolicy.Plan) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if !reflect.DeepEqual(a.plan, plan) {
		return workpolicy.ErrStale
	}
	return nil
}

func (a *committedWorkAuthority) RequireCommittedIntent(ctx context.Context, transition workpolicy.Transition) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if !reflect.DeepEqual(a.plan.Transition, transition) {
		return workpolicy.ErrStale
	}
	return nil
}

func currentWorkReport(ctx context.Context) workReport {
	status := workBarrier.Status()
	if saved := workStatus.Load(); saved != nil && saved.Generation == status.Generation && !status.Blocked {
		status.Ready, status.Reason = saved.Ready, saved.Reason
	}
	report := workReport{Core: status}
	hostClient := workCommandHost.Load()
	if hostClient == nil {
		report.Failure = "work_helper_required"
		return report
	}
	host, err := hostClient.Get(ctx)
	if err != nil {
		report.Failure = "work_helper_required"
		return report
	}
	report.Host = host
	workHostStatus.Store(host)
	return report
}

func prepareWorkRequest(ctx context.Context, request workRequest) (*workPrepared, error) {
	hostClient := workCommandHost.Load()
	if hostClient == nil {
		return nil, workFailure("work_helper_required")
	}
	status, err := hostClient.Get(ctx)
	if err != nil {
		return nil, workFailure("work_helper_required")
	}
	from := workFrom(status)
	generation := uint64(1)
	if status.Journal != nil {
		if status.Journal.Generation >= math.MaxInt64 {
			return nil, workFailure("work_generation_exhausted")
		}
		generation = status.Journal.Generation + 1
	}
	if request.Intent != nil && request.Intent.Transition.Generation >= generation {
		if request.Intent.Transition.Generation >= math.MaxInt64 {
			return nil, workFailure("work_generation_exhausted")
		}
		generation = request.Intent.Transition.Generation + 1
	}
	to := workpolicy.PublicCoverage{Addresses: []string{}, Suffixes: []string{}}
	if request.Network != nil {
		to = request.Network.Config.Coverage
	}
	var transition workpolicy.Transition
	if request.Network == nil {
		if status.Journal == nil || len(from.Addresses)+len(from.Suffixes) == 0 {
			return nil, workFailure("work_already_off")
		}
		transition = status.Journal.Transition
		transition.Generation, transition.A, transition.B, transition.PeerDigest = generation, from, to, ""
	} else {
		transition, err = workTunTransition(generation, from, to)
		if err != nil {
			return nil, err
		}
	}
	endpoint := ""
	plan := workpolicy.Plan{Transition: transition}
	probe := WorkProbe{}
	if request.Network != nil {
		if request.Resume && request.Intent != nil && status.Journal != nil && reflect.DeepEqual(request.Intent.Transition, status.Journal.Transition) {
			endpoint = request.Intent.Endpoint
		} else {
			endpoint, err = resolveWorkEndpoint(ctx, request.Network.Config.Endpoint, from, to)
			if err != nil {
				return nil, err
			}
		}
		plan.Peer, err = requestPeer(request, endpoint)
		if err != nil {
			return nil, err
		}
		binding, err := plan.Peer.PublicDigest()
		if err != nil {
			return nil, workFailure("work_invalid")
		}
		if request.Resume && request.Intent != nil && status.Journal != nil {
			if request.Intent.Transition.PeerDigest != binding {
				return nil, workFailure("work_registration_changed")
			}
			old := status.Journal.Transition
			if reflect.DeepEqual(old, request.Intent.Transition) && old.Tun == transition.Tun && old.InterfaceID == transition.InterfaceID && old.Resolver == transition.Resolver {
				plan.Transition = old
			}
		}
		plan.Transition.PeerDigest = binding
		probe = WorkProbe{request.Network.Config.ProbeURL, request.Network.Config.ProbeStatus}
	}
	if err := plan.Validate(); err != nil {
		return nil, workFailure("work_invalid")
	}
	authority := &committedWorkAuthority{plan: plan.Clone()}
	runtime := desktopWorkRuntime{authority: authority, probe: probe}
	if err := runtime.Prepare(ctx, plan); err != nil {
		if strings.HasPrefix(err.Error(), "site lock ") {
			if locks := siteLocks.Load(); locks != nil {
				return nil, &MethodError{Code: "work_incompatible_lock", Message: "work_incompatible_lock", Details: locks.set.WorkCompatibility()}
			}
		}
		return nil, &MethodError{Code: "work_preparation_failed", Message: err.Error()}
	}
	if err := hostClient.Check(ctx, plan.Transition); err != nil {
		return nil, workFailure("work_helper_required")
	}
	prepared := workPrepared{plan.Transition, endpoint}
	workCommands.prepared = publicWorkSubmission(request, prepared)
	return &prepared, nil
}

func submitWorkRequest(ctx context.Context, request workRequest) (workReport, error) {
	intent := request.Intent
	if intent == nil || intent.Requested <= 0 {
		return workReport{}, workFailure("work_invalid_intent")
	}
	if workCommands.prepared == "" || workCommands.prepared != publicWorkSubmission(request, workPrepared{intent.Transition, intent.Endpoint}) {
		return workReport{}, workFailure("work_prepare_required")
	}
	plan := workpolicy.Plan{Transition: intent.Transition}
	probe := WorkProbe{}
	if request.Network != nil {
		if request.Device == nil || intent.NetworkID != request.Network.ID || intent.DeviceID != request.Device.ID || intent.NetworkRevision != request.Network.Revision ||
			!reflect.DeepEqual(intent.Transition.B, request.Network.Config.Coverage) {
			return workReport{}, workFailure("work_invalid_intent")
		}
		var err error
		plan.Peer, err = requestPeer(request, intent.Endpoint)
		if err != nil {
			return workReport{}, err
		}
		probe = WorkProbe{request.Network.Config.ProbeURL, request.Network.Config.ProbeStatus}
	} else if request.Device != nil || intent.NetworkID != "" || intent.DeviceID != "" || intent.NetworkRevision != 0 || intent.Endpoint != "" || len(intent.Transition.B.Addresses)+len(intent.Transition.B.Suffixes) != 0 {
		return workReport{}, workFailure("work_invalid_intent")
	}
	if err := plan.Validate(); err != nil {
		return workReport{}, workFailure("work_invalid_intent")
	}
	hostClient := workCommandHost.Load()
	if hostClient == nil {
		return workReport{}, workFailure("work_helper_required")
	}
	if err := hostClient.Check(ctx, plan.Transition); err != nil {
		return workReport{}, workFailure("work_helper_required")
	}
	authority := &committedWorkAuthority{plan: plan.Clone()}
	if workCommands.controller == nil {
		owner, err := NewDesktopWorkController(hostClient, authority)
		if err != nil {
			return workReport{}, workFailure("work_unavailable")
		}
		workCommands.controller = owner
	}
	_, err := workCommands.controller.submit(ctx, plan, probe, authority)
	report := currentWorkReport(ctx)
	if err != nil {
		report.Failure = "work_transition_failed"
		report.Core.Reason = err.Error()
	}
	return report, nil
}

func init() {
	registerMethod("workPolicyPrepare", func(call *MethodCall) (any, error) {
		request, err := decodeWorkRequest(call)
		if err != nil {
			return nil, err
		}
		workCommands.Lock()
		defer workCommands.Unlock()
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		return prepareWorkRequest(ctx, request)
	})
	registerMethod("workPolicySubmit", func(call *MethodCall) (any, error) {
		request, err := decodeWorkRequest(call)
		if err != nil {
			return nil, err
		}
		workCommands.Lock()
		defer workCommands.Unlock()
		ctx, cancel := context.WithTimeout(context.Background(), 90*time.Second)
		defer cancel()
		return submitWorkRequest(ctx, request)
	})
}
