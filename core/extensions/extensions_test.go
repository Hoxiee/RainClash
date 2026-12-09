//go:build unix

package extensions

import (
	"archive/tar"
	"archive/zip"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/outbound"
	C "github.com/metacubex/mihomo/constant"
)

var fakeExecutable string

func TestMain(m *testing.M) {
	dir, err := os.MkdirTemp("", "fakeext-")
	if err != nil {
		panic(err)
	}
	fakeExecutable = filepath.Join(dir, "fakeext")
	build := exec.Command("go", "build", "-o", fakeExecutable, "./testdata/fakeext")
	build.Env = append(os.Environ(), "CGO_ENABLED=0")
	if output, err := build.CombinedOutput(); err != nil {
		panic(fmt.Sprintf("build fake extension: %v\n%s", err, output))
	}
	code := m.Run()
	_ = os.RemoveAll(dir)
	os.Exit(code)
}

type installOptions struct {
	version   string
	protocol  []int
	wrongHash bool
	noExe     bool
}

func install(t *testing.T, home string, opts installOptions) string {
	t.Helper()
	if opts.version == "" {
		opts.version = "1.0.0"
	}
	if opts.protocol == nil {
		opts.protocol = []int{1}
	}
	dir := filepath.Join(home, "extensions", "fake", opts.version)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(fakeExecutable)
	if err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(data)
	digest := hex.EncodeToString(sum[:])
	if opts.wrongHash {
		digest = strings.Repeat("0", 64)
	}
	if !opts.noExe {
		if err := os.WriteFile(filepath.Join(dir, "fakeext"), data, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	manifest, _ := json.Marshal(Manifest{
		ID: "fake", Name: "Fake", Version: opts.version, Protocol: opts.protocol,
		Schemes: []string{"fake"}, UDP: true, License: "MIT",
		Executable: "fakeext", SHA256: digest,
	})
	if err := os.WriteFile(filepath.Join(dir, manifestName), manifest, 0o644); err != nil {
		t.Fatal(err)
	}
	return dir
}

type logSink struct {
	mu    sync.Mutex
	lines []string
}

func (s *logSink) logf(_ Level, format string, args ...any) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.lines = append(s.lines, fmt.Sprintf(format, args...))
}

func (s *logSink) text() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return strings.Join(s.lines, "\n")
}

func newManager(t *testing.T, home string, tune func(*Config)) (*Manager, *logSink) {
	t.Helper()
	sink := &logSink{}
	cfg := Config{
		Home:         func() string { return home },
		Logf:         sink.logf,
		Privileged:   func() bool { return false },
		ReadyTimeout: 5 * time.Second,
		BackoffMin:   20 * time.Millisecond,
		BackoffMax:   80 * time.Millisecond,
		StopGrace:    300 * time.Millisecond,
		SweepDelay:   50 * time.Millisecond,
	}
	if tune != nil {
		tune(&cfg)
	}
	m := New(cfg)
	m.Register()
	t.Cleanup(m.StopAll)
	return m, sink
}

func parseNode(t *testing.T, mapping map[string]any) C.Proxy {
	t.Helper()
	full := map[string]any{"name": "node", "type": TypeName, "extension": "fake", "udp": true}
	for k, v := range mapping {
		full[k] = v
	}
	proxy, err := adapter.ParseProxy(full)
	if err != nil {
		t.Fatalf("parse: %v", err)
	}
	return proxy
}

func tcpMetadata(t *testing.T, address string) *C.Metadata {
	t.Helper()
	metadata := &C.Metadata{NetWork: C.TCP}
	if err := metadata.SetRemoteAddress(address); err != nil {
		t.Fatal(err)
	}
	return metadata
}

func echoTCP(t *testing.T) string {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { listener.Close() })
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			go func() {
				defer conn.Close()
				_, _ = io.Copy(conn, conn)
			}()
		}
	}()
	return listener.Addr().String()
}

func echoUDP(t *testing.T) *net.UDPAddr {
	t.Helper()
	conn, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	go func() {
		buf := make([]byte, 2048)
		for {
			n, from, err := conn.ReadFrom(buf)
			if err != nil {
				return
			}
			_, _ = conn.WriteTo(buf[:n], from)
		}
	}()
	return conn.LocalAddr().(*net.UDPAddr)
}

func dialEcho(t *testing.T, proxy C.Proxy, address string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	conn, err := proxy.DialContext(ctx, tcpMetadata(t, address))
	if err != nil {
		t.Fatalf("dial: %v", err)
	}
	defer conn.Close()
	expectEcho(t, conn)
}

func expectEcho(t *testing.T, conn net.Conn) {
	t.Helper()
	_ = conn.SetDeadline(time.Now().Add(5 * time.Second))
	if _, err := conn.Write([]byte("ping")); err != nil {
		t.Fatal(err)
	}
	reply := make([]byte, 4)
	if _, err := io.ReadFull(conn, reply); err != nil || string(reply) != "ping" {
		t.Fatalf("echo: %q %v", reply, err)
	}
}

func nodeOf(m *Manager, link string) *node {
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, n := range m.nodes {
		if n.link == link {
			return n
		}
	}
	return nil
}

func stateOf(m *Manager, link string) (nodeState, string) {
	n := nodeOf(m, link)
	if n == nil {
		return stateIdle, ""
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	return n.state, n.lastErr
}

func waitFor(t *testing.T, what string, timeout time.Duration, done func() bool) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for !done() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", what)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func readPid(t *testing.T, home, link string) int {
	t.Helper()
	var pid int
	waitFor(t, "pid file", 5*time.Second, func() bool {
		data, err := os.ReadFile(filepath.Join(dataDir(home, "fake", link), "pid"))
		if err != nil {
			return false
		}
		pid, err = strconv.Atoi(string(data))
		return err == nil
	})
	return pid
}

func processGone(pid int) bool {
	err := syscall.Kill(pid, 0)
	return errors.Is(err, syscall.ESRCH)
}

func liveCount(m *Manager) int {
	m.mu.Lock()
	defer m.mu.Unlock()
	count := 0
	for _, n := range m.nodes {
		if n.proc != nil {
			count++
		}
	}
	return count + len(m.dying)
}

func TestReadyNodeCarriesTCPAndUDPThroughTheEgress(t *testing.T) {
	home := t.TempDir()
	install(t, home, installOptions{})
	m, sink := newManager(t, home, nil)
	proxy := parseNode(t, map[string]any{"link": "fake://ok"})
	if proxy.Type() != C.Extension {
		t.Fatalf("type %s", proxy.Type())
	}
	dialEcho(t, proxy, echoTCP(t))

	echo := echoUDP(t)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	metadata := &C.Metadata{NetWork: C.UDP, DstIP: netip.MustParseAddr("127.0.0.1"), DstPort: uint16(echo.Port)}
	pc, err := proxy.ListenPacketContext(ctx, metadata)
	if err != nil {
		t.Fatalf("listen packet: %v", err)
	}
	defer pc.Close()
	reply := make([]byte, 64)
	got := false
	for attempt := 0; attempt < 50 && !got; attempt++ {
		if _, err := pc.WriteTo([]byte("udp-ping"), echo); err != nil {
			t.Fatal(err)
		}
		_ = pc.SetReadDeadline(time.Now().Add(100 * time.Millisecond))
		n, _, err := pc.ReadFrom(reply)
		got = err == nil && string(reply[:n]) == "udp-ping"
	}
	if !got {
		t.Fatal("no UDP echo through the extension")
	}

	logs := sink.text()
	if !strings.Contains(logs, "starting <redacted> with egress <redacted>") || strings.Contains(logs, "fake://ok") {
		t.Fatalf("stderr not redacted:\n%s", logs)
	}
	list := m.List()
	if len(list) != 1 || list[0].ID != "fake" || list[0].Verified || list[0].Processes != 1 ||
		list[0].Version != "1.0.0" || list[0].Name != "Fake" || !list[0].UDP ||
		list[0].Readiness != "ready" || !slices.Equal(list[0].Schemes, []string{"fake"}) {
		t.Fatalf("list: %+v", list)
	}
}

func TestCrashesBackOffAndFiveCrashesFailUntilApply(t *testing.T) {
	home := t.TempDir()
	install(t, home, installOptions{})
	m, _ := newManager(t, home, nil)
	proxy := parseNode(t, map[string]any{"link": "fake://crash"})
	ctx := context.Background()
	_, err := proxy.DialContext(ctx, tcpMetadata(t, "127.0.0.1:1"))
	if err == nil || !strings.Contains(err.Error(), "extension fake unavailable") {
		t.Fatalf("dial: %v", err)
	}
	waitFor(t, "failed after five crashes", 5*time.Second, func() bool {
		state, _ := stateOf(m, "fake://crash")
		return state == stateFailed
	})
	_, reason := stateOf(m, "fake://crash")
	if !strings.Contains(reason, "crashed 5 times") {
		t.Fatalf("reason %q", reason)
	}
	if n := nodeOf(m, "fake://crash"); len(n.crashes) != 5 {
		t.Fatalf("crashes %d", len(n.crashes))
	}
	_, err = proxy.DialContext(ctx, tcpMetadata(t, "127.0.0.1:1"))
	if err == nil || !strings.Contains(err.Error(), "crashed 5 times") {
		t.Fatalf("failed node dialed: %v", err)
	}
	m.Applied()
	if state, _ := stateOf(m, "fake://crash"); state != stateIdle {
		t.Fatalf("apply left state %s", state)
	}
}

func TestDialDuringBackoffWaitsForTheRestart(t *testing.T) {
	home := t.TempDir()
	install(t, home, installOptions{})
	m, _ := newManager(t, home, func(c *Config) {
		c.BackoffMin = 300 * time.Millisecond
		c.BackoffMax = 300 * time.Millisecond
	})
	proxy := parseNode(t, map[string]any{"link": "fake://crash-once"})
	_, err := proxy.DialContext(context.Background(), tcpMetadata(t, "127.0.0.1:1"))
	if err == nil || !strings.Contains(err.Error(), "extension fake unavailable") {
		t.Fatalf("first dial: %v", err)
	}
	if state, _ := stateOf(m, "fake://crash-once"); state != stateBackoff {
		t.Fatalf("state %s", state)
	}
	short, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
	defer cancel()
	started := time.Now()
	if _, err := proxy.DialContext(short, tcpMetadata(t, "127.0.0.1:1")); err == nil {
		t.Fatal("dial with a deadline before the retry succeeded")
	}
	if time.Since(started) > 50*time.Millisecond {
		t.Fatal("dial with a deadline before the retry waited for it")
	}
	ctx, cancelLong := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancelLong()
	_, err = proxy.DialContext(ctx, tcpMetadata(t, "127.0.0.1:1"))
	if err != nil && strings.Contains(err.Error(), "unavailable") {
		t.Fatalf("dial during backoff: %v", err)
	}
	if state, _ := stateOf(m, "fake://crash-once"); state != stateReady {
		t.Fatalf("state after the restart %s", state)
	}
}

func TestFatalEventFailsWithoutRestart(t *testing.T) {
	home := t.TempDir()
	install(t, home, installOptions{})
	m, _ := newManager(t, home, nil)
	proxy := parseNode(t, map[string]any{"link": "fake://fatal"})
	_, err := proxy.DialContext(context.Background(), tcpMetadata(t, "127.0.0.1:1"))
	if err == nil || !strings.Contains(err.Error(), "link: unsupported mode") {
		t.Fatalf("dial: %v", err)
	}
	if state, _ := stateOf(m, "fake://fatal"); state != stateFailed {
		t.Fatalf("state %s", state)
	}
}

func TestReadyTimeoutKillsTheProcess(t *testing.T) {
	home := t.TempDir()
	install(t, home, installOptions{})
	m, _ := newManager(t, home, func(c *Config) {
		c.ReadyTimeout = 300 * time.Millisecond
		c.BackoffMin = time.Hour
		c.BackoffMax = time.Hour
	})
	proxy := parseNode(t, map[string]any{"link": "fake://slow-ready"})
	started := time.Now()
	_, err := proxy.DialContext(context.Background(), tcpMetadata(t, "127.0.0.1:1"))
	if err == nil || !strings.Contains(err.Error(), "not ready within 300ms") {
		t.Fatalf("dial: %v", err)
	}
	if time.Since(started) > 3*time.Second {
		t.Fatal("ready timeout not applied")
	}
	pid := readPid(t, home, "fake://slow-ready")
	waitFor(t, "killed process", 3*time.Second, func() bool { return processGone(pid) })
	if state, _ := stateOf(m, "fake://slow-ready"); state != stateBackoff {
		t.Fatalf("state %s", state)
	}
}

func TestIdleProcessStops(t *testing.T) {
	home := t.TempDir()
	install(t, home, installOptions{})
	m, _ := newManager(t, home, func(c *Config) { c.IdleTimeout = 200 * time.Millisecond })
	proxy := parseNode(t, map[string]any{"link": "fake://ok"})
	address := echoTCP(t)
	ctx := context.Background()
	conn, err := proxy.DialContext(ctx, tcpMetadata(t, address))
	if err != nil {
		t.Fatal(err)
	}
	expectEcho(t, conn)
	time.Sleep(400 * time.Millisecond)
	if state, _ := stateOf(m, "fake://ok"); state != stateReady {
		t.Fatalf("stopped with an open connection: %s", state)
	}
	conn.Close()
	pid := readPid(t, home, "fake://ok")
	waitFor(t, "idle stop", 3*time.Second, func() bool {
		state, _ := stateOf(m, "fake://ok")
		return state == stateIdle && liveCount(m) == 0
	})
	if !processGone(pid) {
		t.Fatal("idle process still alive")
	}
	dialEcho(t, proxy, address)
}

func TestStopSupersedesAPendingStart(t *testing.T) {
	home := t.TempDir()
	install(t, home, installOptions{})
	m, _ := newManager(t, home, func(c *Config) { c.ReadyTimeout = time.Minute })
	proxy := parseNode(t, map[string]any{"link": "fake://slow-ready"})
	result := make(chan error, 1)
	go func() {
		_, err := proxy.DialContext(context.Background(), tcpMetadata(t, "127.0.0.1:1"))
		result <- err
	}()
	pid := readPid(t, home, "fake://slow-ready")
	m.StopAll()
	select {
	case err := <-result:
		if err == nil || !strings.Contains(err.Error(), "stopped") {
			t.Fatalf("dial: %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("waiting dial not released by the stop")
	}
	waitFor(t, "stopped process", 3*time.Second, func() bool { return processGone(pid) })
	if n := nodeOf(m, "fake://slow-ready"); n != nil {
		t.Fatalf("stop restarted the node: %s", n.state)
	}
}

func TestStopKillsAProcessIgnoringStdin(t *testing.T) {
	home := t.TempDir()
	install(t, home, installOptions{})
	m, _ := newManager(t, home, nil)
	proxy := parseNode(t, map[string]any{"link": "fake://stubborn"})
	dialEcho(t, proxy, echoTCP(t))
	pid := readPid(t, home, "fake://stubborn")
	started := time.Now()
	m.StopAll()
	if !processGone(pid) {
		t.Fatal("process outlived StopAll")
	}
	if elapsed := time.Since(started); elapsed < 250*time.Millisecond {
		t.Fatalf("killed before the grace period: %s", elapsed)
	}
}

func TestSweepStopsNodesNoLongerInTheConfig(t *testing.T) {
	home := t.TempDir()
	install(t, home, installOptions{})
	var present atomic.Pointer[map[string]C.Proxy]
	m, _ := newManager(t, home, func(c *Config) {
		c.Proxies = func() map[string]C.Proxy { return *present.Load() }
	})
	kept := parseNode(t, map[string]any{"name": "kept", "link": "fake://ok/kept"})
	dropped := parseNode(t, map[string]any{"name": "dropped", "link": "fake://ok/dropped"})
	address := echoTCP(t)
	dialEcho(t, kept, address)
	dialEcho(t, dropped, address)
	m.mu.Lock()
	clear(m.seen)
	m.mu.Unlock()
	present.Store(&map[string]C.Proxy{"kept": kept})
	m.Applied()
	waitFor(t, "sweep", 3*time.Second, func() bool { return nodeOf(m, "fake://ok/dropped") == nil })
	if state, _ := stateOf(m, "fake://ok/kept"); state != stateReady {
		t.Fatalf("kept node %s", state)
	}
}

func TestLeastRecentlyUsedIdleProcessIsEvicted(t *testing.T) {
	home := t.TempDir()
	install(t, home, installOptions{})
	m, _ := newManager(t, home, func(c *Config) { c.MaxLive = 1 })
	first := parseNode(t, map[string]any{"name": "a", "link": "fake://ok/a"})
	second := parseNode(t, map[string]any{"name": "b", "link": "fake://ok/b"})
	address := echoTCP(t)
	conn, err := first.DialContext(context.Background(), tcpMetadata(t, address))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := second.DialContext(context.Background(), tcpMetadata(t, address)); err == nil ||
		!strings.Contains(err.Error(), "already in use") {
		t.Fatalf("busy process evicted: %v", err)
	}
	go func() {
		time.Sleep(200 * time.Millisecond)
		conn.Close()
	}()
	bounded, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	queued, err := second.DialContext(bounded, tcpMetadata(t, address))
	if err != nil {
		t.Fatalf("dial queued for a slot: %v", err)
	}
	queued.Close()
	if state, _ := stateOf(m, "fake://ok/a"); state != stateIdle {
		t.Fatalf("first node %s", state)
	}
}

func TestCrashLimitedNodeRecoversAfterTheWindow(t *testing.T) {
	home := t.TempDir()
	install(t, home, installOptions{})
	m, _ := newManager(t, home, func(c *Config) { c.CrashWindow = 500 * time.Millisecond })
	proxy := parseNode(t, map[string]any{"link": "fake://crash"})
	_, _ = proxy.DialContext(context.Background(), tcpMetadata(t, "127.0.0.1:1"))
	waitFor(t, "failed after five crashes", 5*time.Second, func() bool {
		state, _ := stateOf(m, "fake://crash")
		return state == stateFailed
	})
	time.Sleep(600 * time.Millisecond)
	_, _ = proxy.DialContext(context.Background(), tcpMetadata(t, "127.0.0.1:1"))
	if n := nodeOf(m, "fake://crash"); len(n.crashes) == 5 {
		t.Fatal("a crash-limited node stayed failed after the window")
	}
}

func TestUnavailableExtensionStillParses(t *testing.T) {
	cases := []struct {
		name    string
		prepare func(home string)
		want    string
	}{
		{"not installed", func(string) {}, "not installed"},
		{"missing executable", func(home string) { install(t, home, installOptions{noExe: true}) }, "executable fakeext is missing"},
		{"hash mismatch", func(home string) { install(t, home, installOptions{wrongHash: true}) }, "executable fakeext does not match its manifest hash"},
		{"incompatible", func(home string) { install(t, home, installOptions{protocol: []int{2}}) }, "installed version speaks protocol [2]"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			home := t.TempDir()
			tc.prepare(home)
			m, _ := newManager(t, home, nil)
			proxy := parseNode(t, map[string]any{"link": "fake://ok"})
			_, err := proxy.DialContext(context.Background(), tcpMetadata(t, "127.0.0.1:1"))
			if err == nil || !strings.Contains(err.Error(), "extension fake unavailable: "+tc.want) {
				t.Fatalf("dial: %v", err)
			}
			if tc.name != "not installed" {
				if list := m.List(); len(list) != 1 || list[0].Verified || !strings.Contains(list[0].LastError, tc.want) {
					t.Fatalf("list: %+v", list)
				}
			}
		})
	}
}

func TestIDOfNamesTheServingExtension(t *testing.T) {
	newManager(t, t.TempDir(), nil)
	if got := IDOf(parseNode(t, map[string]any{"link": "fake://ok"})); got != "fake" {
		t.Fatalf("IDOf(extension node) = %q", got)
	}
	if got := IDOf(nil); got != "" {
		t.Fatalf("IDOf(nil) = %q", got)
	}
}

func TestPrivilegedCoreRefuses(t *testing.T) {
	home := t.TempDir()
	install(t, home, installOptions{})
	newManager(t, home, func(c *Config) { c.Privileged = func() bool { return true } })
	proxy := parseNode(t, map[string]any{"link": "fake://ok"})
	_, err := proxy.DialContext(context.Background(), tcpMetadata(t, "127.0.0.1:1"))
	if err == nil || !strings.Contains(err.Error(), "requires an unprivileged Core") {
		t.Fatalf("dial: %v", err)
	}
}

func TestHighestCompatibleVersionIsPicked(t *testing.T) {
	home := t.TempDir()
	install(t, home, installOptions{version: "1.2.0"})
	install(t, home, installOptions{version: "1.10.0"})
	install(t, home, installOptions{version: "2.0.0", protocol: []int{2}})
	inst, err := findInstallation(home, "fake")
	if err != nil || inst.Version != "1.10.0" {
		t.Fatalf("picked %+v %v", inst.Manifest, err)
	}
}

type countingProxy struct {
	*outbound.Base
	dials atomic.Int32
}

func (p *countingProxy) DialContext(ctx context.Context, metadata *C.Metadata) (C.Conn, error) {
	p.dials.Add(1)
	var d net.Dialer
	conn, err := d.DialContext(ctx, "tcp", metadata.RemoteAddress())
	if err != nil {
		return nil, err
	}
	return outbound.NewConn(conn, p), nil
}

func newCountingProxy(name string) (*countingProxy, C.Proxy) {
	p := &countingProxy{Base: outbound.NewBase(outbound.BaseOption{Name: name, Type: C.Socks5})}
	return p, adapter.NewProxy(p)
}

func TestDialerProxyIsResolvedAtDialTime(t *testing.T) {
	home := t.TempDir()
	install(t, home, installOptions{})
	firstCounter, first := newCountingProxy("hop")
	secondCounter, second := newCountingProxy("hop")
	var current atomic.Pointer[C.Proxy]
	current.Store(&first)
	newManager(t, home, func(c *Config) {
		c.Lookup = func(name string) C.Proxy {
			if name != "hop" {
				return nil
			}
			return *current.Load()
		}
	})
	proxy := parseNode(t, map[string]any{"link": "fake://ok", "dialer-proxy": "hop"})
	if proxy.ProxyInfo().DialerProxy != "hop" {
		t.Fatal("dialer-proxy not reported")
	}
	address := echoTCP(t)
	dialEcho(t, proxy, address)
	current.Store(&second)
	dialEcho(t, proxy, address)
	if firstCounter.dials.Load() != 1 || secondCounter.dials.Load() != 1 {
		t.Fatalf("dials %d/%d", firstCounter.dials.Load(), secondCounter.dials.Load())
	}
}

func TestEgressMapsFakeIPBackToTheHost(t *testing.T) {
	home := t.TempDir()
	install(t, home, installOptions{})
	fake := netip.MustParseAddr("198.18.0.7")
	newManager(t, home, func(c *Config) {
		c.HostByFakeIP = func(ip netip.Addr) (string, bool) {
			if ip == fake {
				return "127.0.0.1", true
			}
			return "", false
		}
	})
	proxy := parseNode(t, map[string]any{"link": "fake://ok"})
	_, port, _ := net.SplitHostPort(echoTCP(t))
	dialEcho(t, proxy, net.JoinHostPort(fake.String(), port))
}

func TestEgressRejectsUnknownCredentials(t *testing.T) {
	m, _ := newManager(t, t.TempDir(), nil)
	m.mu.Lock()
	egress, err := m.egressLocked()
	m.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	granted := egress.add(&egressIdentity{key: "k"})
	conn, err := net.Dial("tcp", egress.addr())
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	user := granted.Username
	request := append([]byte{5, 1, 2, 1, byte(len(user))}, user...)
	request = append(request, 5)
	request = append(request, "wrong"...)
	_, _ = conn.Write(request)
	reply := make([]byte, 4)
	_ = conn.SetReadDeadline(time.Now().Add(2 * time.Second))
	if _, err := io.ReadFull(conn, reply); err != nil || !bytes.Equal(reply, []byte{5, 2, 1, 1}) {
		t.Fatalf("reply %v %v", reply, err)
	}
}

func TestRedactorHidesLinkAndCredentials(t *testing.T) {
	r := newRedactor(RunRequest{Link: "openflux://v1/SECRETBODY", Egress: Egress{Username: "e-user", Password: "pw-123456"}})
	r.add("front-pass")
	got := r.apply("link openflux://v1/SECRETBODY body v1/SECRETBODY e-user pw-123456 front-pass")
	if strings.Contains(got, "SECRET") || strings.Contains(got, "pw-") || strings.Contains(got, "front-pass") || strings.Contains(got, "e-user") {
		t.Fatalf("leaked: %s", got)
	}
}

func udpMetadata(t *testing.T, echo *net.UDPAddr) *C.Metadata {
	t.Helper()
	return &C.Metadata{NetWork: C.UDP, DstIP: netip.MustParseAddr("127.0.0.1"), DstPort: uint16(echo.Port)}
}

func listenUDP(t *testing.T, proxy C.Proxy, echo *net.UDPAddr) C.PacketConn {
	t.Helper()
	pc, err := proxy.ListenPacketContext(context.Background(), udpMetadata(t, echo))
	if err != nil {
		t.Fatalf("listen packet: %v", err)
	}
	return pc
}

func TestUDPAssociationPreventsIdleStop(t *testing.T) {
	home := t.TempDir()
	install(t, home, installOptions{})
	m, _ := newManager(t, home, func(c *Config) { c.IdleTimeout = 200 * time.Millisecond })
	proxy := parseNode(t, map[string]any{"link": "fake://ok/udp-idle"})
	pc := listenUDP(t, proxy, echoUDP(t))
	pid := readPid(t, home, "fake://ok/udp-idle")
	time.Sleep(400 * time.Millisecond)
	if state, _ := stateOf(m, "fake://ok/udp-idle"); state != stateReady {
		t.Fatalf("stopped with an open UDP association: %s", state)
	}
	if processGone(pid) {
		t.Fatal("UDP process died before its association closed")
	}
	pc.Close()
	waitFor(t, "idle stop after UDP close", 3*time.Second, func() bool {
		state, _ := stateOf(m, "fake://ok/udp-idle")
		return state == stateIdle && liveCount(m) == 0
	})
	if !processGone(pid) {
		t.Fatal("idle process still alive after UDP close")
	}
}

func TestActiveUDPPreventsEviction(t *testing.T) {
	home := t.TempDir()
	install(t, home, installOptions{})
	m, _ := newManager(t, home, func(c *Config) { c.MaxLive = 1 })
	first := parseNode(t, map[string]any{"name": "first", "link": "fake://ok/udp-first"})
	second := parseNode(t, map[string]any{"name": "second", "link": "fake://ok/udp-second"})
	echo := echoUDP(t)
	pc := listenUDP(t, first, echo)
	if _, err := second.ListenPacketContext(context.Background(), udpMetadata(t, echo)); err == nil ||
		!strings.Contains(err.Error(), "already in use") {
		t.Fatalf("active UDP process evicted: %v", err)
	}
	pc.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	pc2, err := second.ListenPacketContext(ctx, udpMetadata(t, echo))
	if err != nil {
		t.Fatalf("dial queued for the evicted UDP slot: %v", err)
	}
	pc2.Close()
	if state, _ := stateOf(m, "fake://ok/udp-first"); state != stateIdle {
		t.Fatalf("first node %s", state)
	}
}

func TestCorruptNewestVersionFallsBackToTheHighestValidOne(t *testing.T) {
	home := t.TempDir()
	install(t, home, installOptions{version: "1.2.0"})
	install(t, home, installOptions{version: "1.10.0", wrongHash: true})
	install(t, home, installOptions{version: "2.0.0", protocol: []int{2}})
	inst, err := findInstallation(home, "fake")
	if err != nil || inst.Version != "1.2.0" {
		t.Fatalf("picked %+v %v", inst.Manifest, err)
	}
	m, _ := newManager(t, home, nil)
	list := m.List()
	if len(list) != 1 || list[0].Version != "1.2.0" || list[0].Verified {
		t.Fatalf("list: %+v", list)
	}
}

func TestFatalEventKillsAHangingProcess(t *testing.T) {
	home := t.TempDir()
	install(t, home, installOptions{})
	m, _ := newManager(t, home, func(c *Config) { c.StopGrace = 200 * time.Millisecond })
	proxy := parseNode(t, map[string]any{"link": "fake://fatal-hang"})
	started := time.Now()
	_, _ = proxy.DialContext(context.Background(), tcpMetadata(t, "127.0.0.1:1"))
	pid := readPid(t, home, "fake://fatal-hang")
	waitFor(t, "fatal process exit", 3*time.Second, func() bool {
		state, _ := stateOf(m, "fake://fatal-hang")
		return state == stateFailed
	})
	if !processGone(pid) {
		t.Fatal("process that emitted fatal outlived its grace period")
	}
	if elapsed := time.Since(started); elapsed > 3*time.Second {
		t.Fatalf("fatal kill took %s", elapsed)
	}
	if _, reason := stateOf(m, "fake://fatal-hang"); !strings.Contains(reason, "fatal after ready") {
		t.Fatalf("reason %q", reason)
	}
}

func TestStopAllFencesNewStartsAndEgress(t *testing.T) {
	home := t.TempDir()
	install(t, home, installOptions{})
	m, _ := newManager(t, home, nil)
	proxy := parseNode(t, map[string]any{"link": "fake://ok/after-stop"})
	m.StopAll()
	_, err := proxy.DialContext(context.Background(), tcpMetadata(t, "127.0.0.1:1"))
	if err == nil || !strings.Contains(err.Error(), "stopped") {
		t.Fatalf("dial after StopAll: %v", err)
	}
	m.mu.Lock()
	egress := m.egress
	m.mu.Unlock()
	if egress != nil {
		t.Fatal("egress was recreated after StopAll")
	}
}

func TestConcurrentStopAllWaitsForInFlightStart(t *testing.T) {
	home := t.TempDir()
	install(t, home, installOptions{})
	m, _ := newManager(t, home, func(c *Config) { c.ReadyTimeout = time.Minute })
	proxy := parseNode(t, map[string]any{"link": "fake://slow-ready/stop-race"})
	done := make(chan error, 1)
	go func() {
		_, err := proxy.DialContext(context.Background(), tcpMetadata(t, "127.0.0.1:1"))
		done <- err
	}()
	pid := readPid(t, home, "fake://slow-ready/stop-race")
	var stops sync.WaitGroup
	for range 4 {
		stops.Add(1)
		go func() {
			defer stops.Done()
			m.StopAll()
		}()
	}
	stops.Wait()
	select {
	case err := <-done:
		if err == nil || !strings.Contains(err.Error(), "stopped") {
			t.Fatalf("dial: %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("waiting dial was not released by StopAll")
	}
	if !processGone(pid) {
		t.Fatal("process outlived concurrent StopAll")
	}
}

func TestCatalogMergesAvailableEntriesWithInstalledState(t *testing.T) {
	home := t.TempDir()
	install(t, home, installOptions{})
	catalog, _ := json.Marshal(catalogFile{Entries: []CatalogEntry{{
		ID: "newproto", Name: "New Protocol", Version: "0.1.0", Protocol: []int{1},
		Schemes: []string{"newproto"}, UDP: true, License: "MIT", Upstream: "https://example.invalid",
		Maturity: "beta", Artifacts: []Artifact{{Target: "linux-amd64", URL: "https://example.invalid/a", Size: 7}},
	}}})
	if err := os.WriteFile(filepath.Join(home, "extensions", catalogName), catalog, 0o644); err != nil {
		t.Fatal(err)
	}
	m, _ := newManager(t, home, nil)
	got := m.Catalog()
	if len(got.Available) != 1 || got.Available[0].ID != "newproto" || got.Available[0].Name != "New Protocol" ||
		!got.Available[0].UDP || len(got.Available[0].Artifacts) != 1 {
		t.Fatalf("available: %+v", got.Available)
	}
	if len(got.Installed) != 1 || got.Installed[0].ID != "fake" || got.Installed[0].Verified {
		t.Fatalf("installed: %+v", got.Installed)
	}
}

func TestDescribeUsesTheInstalledExtension(t *testing.T) {
	home := t.TempDir()
	install(t, home, installOptions{})
	m, _ := newManager(t, home, nil)
	links := []string{"fake://ok", "unknown://value"}
	got := m.Describe(links)
	if len(got) != 2 || got[0].Extension != "fake" || got[0].Name != "fake://ok" || !got[0].UDP ||
		got[0].Server != "127.0.0.1" || got[0].Error != "" {
		t.Fatalf("describe fake: %+v", got)
	}
	if got[1].Extension != "" || !strings.Contains(got[1].Error, "no extension serves scheme") {
		t.Fatalf("describe unknown: %+v", got[1])
	}
}

func TestDescribeReportsAnAvailableButUninstalledExtension(t *testing.T) {
	home := t.TempDir()
	catalog, _ := json.Marshal(catalogFile{Entries: []CatalogEntry{{
		ID: "newproto", Name: "New Protocol", Version: "0.1.0", Protocol: []int{1}, Schemes: []string{"newproto"},
	}}})
	if err := os.MkdirAll(filepath.Join(home, "extensions"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(home, "extensions", catalogName), catalog, 0o644); err != nil {
		t.Fatal(err)
	}
	m, _ := newManager(t, home, nil)
	got := m.Describe([]string{"newproto://value"})
	if len(got) != 1 || got[0].Extension != "newproto" || !strings.Contains(got[0].Error, "not installed") {
		t.Fatalf("describe: %+v", got)
	}
}

func TestVersionCommandRejectsAnIncompatibleExtension(t *testing.T) {
	home := t.TempDir()
	dir := filepath.Join(home, "extensions", "fake", "1.0.0")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	executable := "#!/bin/sh\nprintf '%s\\n' '{\"id\":\"fake\",\"version\":\"1.0.0\",\"protocol\":[2]}'\n"
	if err := os.WriteFile(filepath.Join(dir, "fakeext"), []byte(executable), 0o755); err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256([]byte(executable))
	manifest, _ := json.Marshal(Manifest{
		ID: "fake", Version: "1.0.0", Protocol: []int{1}, Schemes: []string{"fake"},
		Executable: "fakeext", SHA256: hex.EncodeToString(sum[:]),
	})
	if err := os.WriteFile(filepath.Join(dir, manifestName), manifest, 0o644); err != nil {
		t.Fatal(err)
	}
	m, _ := newManager(t, home, nil)
	inst, err := findInstallation(home, "fake")
	if err != nil {
		t.Fatal(err)
	}
	if err := m.checkVersion(inst); err == nil || !strings.Contains(err.Error(), "protocol [2]") {
		t.Fatalf("version: %v", err)
	}
}

func extensionArchive(t *testing.T, manifest Manifest) []byte {
	t.Helper()
	if manifest.SHA256 == "" {
		data, err := os.ReadFile(fakeExecutable)
		if err != nil {
			t.Fatal(err)
		}
		sum := sha256.Sum256(data)
		manifest.SHA256 = hex.EncodeToString(sum[:])
	}
	if manifest.Executable == "" {
		manifest.Executable = "fakeext"
	}
	var buffer bytes.Buffer
	writer := zip.NewWriter(&buffer)
	manifestJSON, _ := json.Marshal(manifest)
	for name, data := range map[string][]byte{
		manifestName: manifestJSON,
		manifest.Executable: func() []byte {
			data, err := os.ReadFile(fakeExecutable)
			if err != nil {
				t.Fatal(err)
			}
			return data
		}(),
	} {
		entry, err := writer.Create(name)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := entry.Write(data); err != nil {
			t.Fatal(err)
		}
	}
	if err := writer.Close(); err != nil {
		t.Fatal(err)
	}
	return buffer.Bytes()
}

func catalogServer(t *testing.T, entries []CatalogEntry, files map[string][]byte) (*httptest.Server, ed25519.PublicKey) {
	t.Helper()
	public, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	data, err := json.Marshal(catalogFile{Entries: entries})
	if err != nil {
		t.Fatal(err)
	}
	files[catalogName] = data
	files[catalogSignatureName] = []byte(base64.StdEncoding.EncodeToString(ed25519.Sign(private, data)))
	server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		if body, ok := files[strings.TrimPrefix(request.URL.Path, "/")]; ok {
			_, _ = writer.Write(body)
			return
		}
		writer.WriteHeader(http.StatusNotFound)
	}))
	t.Cleanup(server.Close)
	return server, public
}

func installManager(t *testing.T, home string, server *httptest.Server, key ed25519.PublicKey) *Manager {
	t.Helper()
	m, _ := newManager(t, home, func(c *Config) {
		c.CatalogURL = server.URL
		c.CatalogKey = key
		c.HTTPClient = server.Client()
	})
	return m
}

func signedCatalogEntry(archive []byte, version string) CatalogEntry {
	sum := sha256.Sum256(archive)
	return CatalogEntry{
		ID: "fake", Name: "Fake", Version: version, Protocol: []int{1}, Schemes: []string{"fake"}, UDP: true,
		Artifacts: []Artifact{{
			Target: runtime.GOOS + "-" + runtime.GOARCH,
			URL:    "fake-" + version + ".zip",
			SHA256: hex.EncodeToString(sum[:]),
			Size:   int64(len(archive)),
		}},
	}
}

func TestSignedCatalogInstallMarksVerified(t *testing.T) {
	home := t.TempDir()
	archive := extensionArchive(t, Manifest{ID: "fake", Name: "Fake", Version: "2.0.0", Protocol: []int{1}, Schemes: []string{"fake"}})
	entry := signedCatalogEntry(archive, "2.0.0")
	server, key := catalogServer(t, []CatalogEntry{entry}, map[string][]byte{"fake-2.0.0.zip": archive})
	m := installManager(t, home, server, key)
	if err := m.RefreshCatalog(); err != nil {
		t.Fatal(err)
	}
	if catalog := m.Catalog(); !catalog.Verified {
		t.Fatalf("catalog: %+v", catalog)
	}
	installed, err := m.Install("fake")
	if err != nil {
		t.Fatal(err)
	}
	if installed.Version != "2.0.0" || !installed.Verified {
		t.Fatalf("installed: %+v", installed)
	}
	if list := m.List(); len(list) != 1 || !list[0].Verified {
		t.Fatalf("list: %+v", list)
	}
	inst, err := findInstallation(home, "fake")
	if err != nil {
		t.Fatal(err)
	}
	if info, err := os.Stat(inst.executable()); err != nil || info.Mode().Perm() != 0o700 {
		t.Fatalf("executable mode: %v %v", info, err)
	}
	if info, err := os.Stat(filepath.Join(inst.dir, manifestName)); err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("manifest mode: %v %v", info, err)
	}
}

func TestLocalInstallMarksUnverified(t *testing.T) {
	home := t.TempDir()
	archive := extensionArchive(t, Manifest{ID: "fake", Name: "Fake", Version: "1.0.0", Protocol: []int{1}, Schemes: []string{"fake"}})
	path := filepath.Join(t.TempDir(), "fake.zip")
	if err := os.WriteFile(path, archive, 0o600); err != nil {
		t.Fatal(err)
	}
	m, _ := newManager(t, home, nil)
	installed, err := m.InstallLocal(path)
	if err != nil {
		t.Fatal(err)
	}
	if installed.Verified {
		t.Fatalf("local install marked verified: %+v", installed)
	}
	if list := m.List(); len(list) != 1 || list[0].Verified {
		t.Fatalf("list: %+v", list)
	}
}

func TestTamperedArtifactKeepsThePreviousVersion(t *testing.T) {
	home := t.TempDir()
	oldArchive := extensionArchive(t, Manifest{ID: "fake", Name: "Fake", Version: "1.0.0", Protocol: []int{1}, Schemes: []string{"fake"}})
	oldPath := filepath.Join(t.TempDir(), "old.zip")
	if err := os.WriteFile(oldPath, oldArchive, 0o600); err != nil {
		t.Fatal(err)
	}
	m, _ := newManager(t, home, nil)
	if _, err := m.InstallLocal(oldPath); err != nil {
		t.Fatal(err)
	}
	archive := extensionArchive(t, Manifest{ID: "fake", Name: "Fake", Version: "2.0.0", Protocol: []int{1}, Schemes: []string{"fake"}})
	entry := signedCatalogEntry(archive, "2.0.0")
	tampered := append([]byte(nil), archive...)
	tampered[len(tampered)/2] ^= 0xff
	server, key := catalogServer(t, []CatalogEntry{entry}, map[string][]byte{"fake-2.0.0.zip": tampered})
	m2 := installManager(t, home, server, key)
	if err := m2.RefreshCatalog(); err != nil {
		t.Fatal(err)
	}
	if _, err := m2.Install("fake"); err == nil {
		t.Fatal("tampered artifact installed")
	}
	inst, err := findInstallation(home, "fake")
	if err != nil || inst.Version != "1.0.0" {
		t.Fatalf("previous version lost: %+v %v", inst.Manifest, err)
	}
}

func TestRemoveStopsProcessesAndDeletesTheExtension(t *testing.T) {
	home := t.TempDir()
	archive := extensionArchive(t, Manifest{ID: "fake", Name: "Fake", Version: "1.0.0", Protocol: []int{1}, Schemes: []string{"fake"}})
	path := filepath.Join(t.TempDir(), "fake.zip")
	if err := os.WriteFile(path, archive, 0o600); err != nil {
		t.Fatal(err)
	}
	m, _ := newManager(t, home, nil)
	if _, err := m.InstallLocal(path); err != nil {
		t.Fatal(err)
	}
	proxy := parseNode(t, map[string]any{"link": "fake://ok"})
	dialEcho(t, proxy, echoTCP(t))
	pid := readPid(t, home, "fake://ok")
	if err := m.Remove("fake"); err != nil {
		t.Fatal(err)
	}
	if !processGone(pid) {
		t.Fatal("remove left the process running")
	}
	if _, err := os.Stat(filepath.Join(home, "extensions", "fake")); !os.IsNotExist(err) {
		t.Fatalf("extension directory remains: %v", err)
	}
}

func TestArchiveRejectsEscapingEntriesAndSymlinks(t *testing.T) {
	for name, add := range map[string]func(*zip.Writer){
		"escape": func(writer *zip.Writer) {
			entry, _ := writer.Create("../escape")
			_, _ = entry.Write([]byte("bad"))
		},
		"symlink": func(writer *zip.Writer) {
			header := &zip.FileHeader{Name: "link"}
			header.SetMode(os.ModeSymlink | 0o777)
			entry, _ := writer.CreateHeader(header)
			_, _ = entry.Write([]byte("manifest.json"))
		},
	} {
		t.Run(name, func(t *testing.T) {
			var buffer bytes.Buffer
			writer := zip.NewWriter(&buffer)
			add(writer)
			if err := writer.Close(); err != nil {
				t.Fatal(err)
			}
			path := filepath.Join(t.TempDir(), "bad.zip")
			if err := os.WriteFile(path, buffer.Bytes(), 0o600); err != nil {
				t.Fatal(err)
			}
			if err := extractArchive(path, t.TempDir()); err == nil {
				t.Fatal("unsafe archive accepted")
			}
		})
	}
}

func TestRefreshCatalogRejectsAnInvalidSignature(t *testing.T) {
	home := t.TempDir()
	archive := extensionArchive(t, Manifest{ID: "fake", Version: "1.0.0", Protocol: []int{1}, Schemes: []string{"fake"}})
	entry := signedCatalogEntry(archive, "1.0.0")
	files := map[string][]byte{"fake-1.0.0.zip": archive}
	server, key := catalogServer(t, []CatalogEntry{entry}, files)
	files[catalogSignatureName] = []byte(base64.StdEncoding.EncodeToString(make([]byte, ed25519.SignatureSize)))
	m := installManager(t, home, server, key)
	if err := m.RefreshCatalog(); err == nil {
		t.Fatal("invalid catalog signature accepted")
	}
	if catalog := m.Catalog(); catalog.Verified {
		t.Fatalf("catalog marked verified: %+v", catalog)
	}
}

func TestInstallRequiresAPinnedCatalogKey(t *testing.T) {
	home := t.TempDir()
	m, _ := newManager(t, home, nil)
	if _, err := m.Install("fake"); err == nil || !strings.Contains(err.Error(), "key is not configured") {
		t.Fatalf("install without a key: %v", err)
	}
}

func extensionTarball(t *testing.T, manifest Manifest) []byte {
	t.Helper()
	executable, err := os.ReadFile(fakeExecutable)
	if err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(executable)
	manifest.SHA256 = hex.EncodeToString(sum[:])
	if manifest.Executable == "" {
		manifest.Executable = "fakeext"
	}
	manifestData, _ := json.Marshal(manifest)
	var buffer bytes.Buffer
	gzipWriter := gzip.NewWriter(&buffer)
	tarWriter := tar.NewWriter(gzipWriter)
	for _, item := range []struct {
		name string
		mode int64
		data []byte
	}{
		{manifestName, 0o600, manifestData},
		{manifest.Executable, 0o700, executable},
	} {
		if err := tarWriter.WriteHeader(&tar.Header{Name: item.name, Mode: item.mode, Size: int64(len(item.data))}); err != nil {
			t.Fatal(err)
		}
		if _, err := tarWriter.Write(item.data); err != nil {
			t.Fatal(err)
		}
	}
	if err := tarWriter.Close(); err != nil {
		t.Fatal(err)
	}
	if err := gzipWriter.Close(); err != nil {
		t.Fatal(err)
	}
	return buffer.Bytes()
}

func TestSignedCatalogInstallsATarball(t *testing.T) {
	home := t.TempDir()
	archive := extensionTarball(t, Manifest{ID: "fake", Version: "3.0.0", Protocol: []int{1}, Schemes: []string{"fake"}})
	entry := signedCatalogEntry(archive, "3.0.0")
	server, key := catalogServer(t, []CatalogEntry{entry}, map[string][]byte{"fake-3.0.0.zip": archive})
	m := installManager(t, home, server, key)
	if err := m.RefreshCatalog(); err != nil {
		t.Fatal(err)
	}
	installed, err := m.Install("fake")
	if err != nil {
		t.Fatal(err)
	}
	if installed.Version != "3.0.0" || !installed.Verified {
		t.Fatalf("installed: %+v", installed)
	}
}

func TestWorkPauseRetiresProcessesAndCommandsUntilConfirmedDisable(t *testing.T) {
	home := t.TempDir()
	install(t, home, installOptions{})
	m, _ := newManager(t, home, func(c *Config) { c.ReadyTimeout = time.Minute })
	proxy := parseNode(t, map[string]any{"link": "fake://slow-ready/work-pause"})
	done := make(chan error, 1)
	go func() { _, err := proxy.DialContext(context.Background(), tcpMetadata(t, "127.0.0.1:1")); done <- err }()
	pid := readPid(t, home, "fake://slow-ready/work-pause")
	m.PauseNetwork(true)
	if !processGone(pid) {
		t.Fatal("subprocess outlived the work barrier")
	}
	select {
	case <-done:
	case <-time.After(3 * time.Second):
		t.Fatal("waiting extension dial was not released")
	}
	if _, err := proxy.DialContext(context.Background(), tcpMetadata(t, "127.0.0.1:1")); err == nil || !strings.Contains(err.Error(), errWorkProtection.Error()) {
		t.Fatalf("paused dial: %v", err)
	}
	inst, err := findInstallation(home, "fake")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := m.command(inst, CommandVersion, nil); !errors.Is(err, errWorkProtection) {
		t.Fatalf("paused command: %v", err)
	}
	m.PauseNetwork(false)
	if err := m.checkVersion(inst); err != nil {
		t.Fatalf("command after work disable: %v", err)
	}
}
