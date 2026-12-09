package extensions

import (
	"crypto/ed25519"
	"fmt"
	"net/http"
	"net/netip"
	"sort"
	"sync"
	"sync/atomic"
	"time"

	"github.com/metacubex/mihomo/adapter/outbound"
	"github.com/metacubex/mihomo/component/resolver"
	C "github.com/metacubex/mihomo/constant"
)

// TypeName is the mihomo proxy type of an extension node.
const TypeName = "extension"

// StopGrace is how long a process has to exit after its stdin closes before its process group is killed.
const StopGrace = 3 * time.Second

const (
	DefaultReadyTimeout = 15 * time.Second
	DefaultIdleTimeout  = 10 * time.Minute
	DefaultBackoffMin   = time.Second
	DefaultBackoffMax   = time.Minute
	DefaultCrashWindow  = 5 * time.Minute
	DefaultCrashLimit   = 5
	DefaultMaxLive      = 16
	// Providers parse their nodes after the config apply returns, so the sweep for removed nodes waits for them.
	DefaultSweepDelay = 30 * time.Second
)

type Level int

const (
	LevelDebug Level = iota
	LevelInfo
	LevelWarning
	LevelError
)

// Config carries everything the package needs from its host. Zero durations take the defaults.
type Config struct {
	// Home is the Core home directory; empty while the Core is not initialised.
	Home func() string
	// Spawn runs every goroutine of the package; the Core passes its recovering safeGo.
	Spawn func(name string, run func())
	Logf  func(level Level, format string, args ...any)
	// Lookup resolves a dialer-proxy by name at dial time.
	Lookup func(name string) C.Proxy
	// Proxies lists the proxies of the applied config, consulted by the sweep that stops removed nodes.
	Proxies func() map[string]C.Proxy
	// HostByFakeIP maps a fake-ip address back to its host; nil uses mihomo's resolver mapping.
	HostByFakeIP func(netip.Addr) (string, bool)
	// LogLevel is passed to every started process.
	LogLevel func() string
	// Privileged reports a Core that must not start extensions; nil uses the platform check.
	Privileged func() bool
	// CatalogURL is the release directory holding catalog.json and catalog.json.sig.
	CatalogURL string
	// CatalogKey is the pinned Ed25519 key; nil disables signed catalog operations.
	CatalogKey ed25519.PublicKey
	HTTPClient *http.Client

	ReadyTimeout time.Duration
	IdleTimeout  time.Duration
	BackoffMin   time.Duration
	BackoffMax   time.Duration
	CrashWindow  time.Duration
	CrashLimit   int
	MaxLive      int
	StopGrace    time.Duration
	SweepDelay   time.Duration
}

func (c *Config) applyDefaults() {
	setDefault(&c.ReadyTimeout, DefaultReadyTimeout)
	setDefault(&c.IdleTimeout, DefaultIdleTimeout)
	setDefault(&c.BackoffMin, DefaultBackoffMin)
	setDefault(&c.BackoffMax, DefaultBackoffMax)
	setDefault(&c.CrashWindow, DefaultCrashWindow)
	setDefault(&c.StopGrace, StopGrace)
	setDefault(&c.SweepDelay, DefaultSweepDelay)
	setDefault(&c.CrashLimit, DefaultCrashLimit)
	setDefault(&c.MaxLive, DefaultMaxLive)
	if c.Spawn == nil {
		c.Spawn = func(_ string, run func()) { go run() }
	}
	if c.Home == nil {
		c.Home = func() string { return "" }
	}
	if c.Privileged == nil {
		c.Privileged = privileged
	}
	if c.LogLevel == nil {
		c.LogLevel = func() string { return "info" }
	}
	if c.HTTPClient == nil {
		c.HTTPClient = &http.Client{Timeout: 2 * time.Minute}
	}
}

func setDefault[T comparable](value *T, fallback T) {
	var zero T
	if *value == zero {
		*value = fallback
	}
}

// Manager owns the extension processes of one Core: their state lives here and nowhere else.
type Manager struct {
	cfg Config

	mu      sync.Mutex
	nodes   map[string]*node
	dying   map[*process]struct{}
	egress  *egressServer
	seen    map[string]struct{}
	sweep   *time.Timer
	busy    map[string]bool
	closing bool
	stopped chan struct{}
	starts  sync.WaitGroup

	operationMu       sync.Mutex
	networkMu         sync.RWMutex
	networkPauseMu    sync.Mutex
	networkPaused     atomic.Bool
	subprocessHistory atomic.Bool
}

func New(cfg Config) *Manager {
	cfg.applyDefaults()
	return &Manager{
		cfg:   cfg,
		nodes: map[string]*node{},
		dying: map[*process]struct{}{},
		seen:  map[string]struct{}{},
		busy:  map[string]bool{},
	}
}

// Register makes TypeName parse into this manager's adapters. A later Register replaces the earlier one.
func (m *Manager) Register() {
	outbound.RegisterExternal(TypeName, m.parse)
}

func (m *Manager) logf(level Level, format string, args ...any) {
	if m.cfg.Logf != nil {
		m.cfg.Logf(level, "[Extension] "+format, args...)
	}
}

func (m *Manager) hostByFakeIP(ip netip.Addr) (string, bool) {
	if m.cfg.HostByFakeIP != nil {
		return m.cfg.HostByFakeIP(ip)
	}
	if !resolver.IsFakeIP(ip) {
		return "", false
	}
	return resolver.FindHostByIP(ip)
}

// Applied is called after every config apply: failed nodes get another chance, and nodes no config refers to any
// more are stopped once providers had time to load.
func (m *Manager) Applied() {
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, n := range m.nodes {
		if n.state == stateFailed {
			m.resetLocked(n)
		}
	}
	if m.sweep != nil {
		m.sweep.Stop()
	}
	m.sweep = time.AfterFunc(m.cfg.SweepDelay, func() {
		m.cfg.Spawn("extension sweep", m.sweepRemoved)
	})
}

// Retry clears the failed state of every node of id, as a new apply would.
func (m *Manager) Retry(id string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, n := range m.nodes {
		if n.id == id && n.state == stateFailed {
			m.resetLocked(n)
		}
	}
}

func (m *Manager) sweepRemoved() {
	present := map[string]struct{}{}
	if m.cfg.Proxies != nil {
		for _, proxy := range m.cfg.Proxies() {
			if a, ok := unwrapAdapter(proxy); ok {
				present[a.key] = struct{}{}
			}
		}
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	for key := range m.seen {
		present[key] = struct{}{}
	}
	clear(m.seen)
	for key, n := range m.nodes {
		if _, ok := present[key]; !ok {
			m.stopLocked(n, "removed from the config")
			m.removeLocked(n)
		}
	}
}

// StopAll is terminal: it waits for starts in flight and fences every later start.
func (m *Manager) StopAll() {
	m.mu.Lock()
	if m.closing {
		stopped := m.stopped
		m.mu.Unlock()
		<-stopped
		return
	}
	m.closing = true
	m.stopped = make(chan struct{})
	defer close(m.stopped)
	if m.sweep != nil {
		m.sweep.Stop()
		m.sweep = nil
	}
	for _, n := range m.nodes {
		m.stopLocked(n, "Core shutdown")
		m.removeLocked(n)
	}
	egress := m.egress
	m.egress = nil
	m.mu.Unlock()

	m.starts.Wait()
	if egress != nil {
		egress.close()
	}
}

// Installed is one entry of the getExtensions answer.
type Installed struct {
	ID        string   `json:"id"`
	Name      string   `json:"name,omitempty"`
	Version   string   `json:"version"`
	Protocol  []int    `json:"protocol,omitempty"`
	Schemes   []string `json:"schemes,omitempty"`
	UDP       bool     `json:"udp,omitempty"`
	License   string   `json:"license,omitempty"`
	Upstream  string   `json:"upstream,omitempty"`
	Maturity  string   `json:"maturity,omitempty"`
	Verified  bool     `json:"verified"`
	Processes int      `json:"processes"`
	Readiness string   `json:"readiness"`
	LastError string   `json:"lastError"`
}

func (m *Manager) List() []Installed {
	home := m.cfg.Home()
	if home == "" {
		return []Installed{}
	}
	result := []Installed{}
	for _, id := range installedIDs(home) {
		entry := Installed{ID: id, Readiness: "idle"}
		inst, err := findInstallation(home, id)
		if err == nil {
			entry.Name = inst.Name
			entry.Version = inst.Version
			entry.Protocol = inst.Protocol
			entry.Schemes = inst.Schemes
			entry.UDP = inst.UDP
			entry.License = inst.License
			entry.Upstream = inst.Upstream
			entry.Maturity = inst.Maturity
			entry.Verified = inst.verified
		}
		if err != nil {
			entry.LastError = err.Error()
		}
		result = append(result, entry)
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	for i := range result {
		var latest time.Time
		installErr := result[i].LastError != ""
		for _, n := range m.nodes {
			if n.id != result[i].ID {
				continue
			}
			if n.proc != nil {
				result[i].Processes++
			}
			result[i].Readiness = mergeReadiness(result[i].Readiness, n.state)
			if !installErr && n.lastErr != "" && n.errAt.After(latest) {
				latest = n.errAt
				result[i].LastError = n.lastErr
			}
		}
	}
	sort.Slice(result, func(i, j int) bool { return result[i].ID < result[j].ID })
	return result
}

func mergeReadiness(current string, state nodeState) string {
	rank := func(value string) int {
		switch value {
		case "failed":
			return 3
		case "backoff":
			return 2
		case "starting":
			return 1
		case "ready":
			return 0
		default:
			return -1
		}
	}
	if rank(state.String()) > rank(current) {
		return state.String()
	}
	return current
}

func unavailable(id, reason string) error {
	return fmt.Errorf("extension %s unavailable: %s", id, reason)
}
