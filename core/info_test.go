package core

import (
	"core/extensions"
	"encoding/json"
	"net/netip"
	"os"
	"reflect"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/metacubex/mihomo/config"
	"github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/constant/features"
	"github.com/metacubex/mihomo/listener"
	"github.com/metacubex/mihomo/log"
)

func TestCoreInfoUsesRunningBinaryMetadata(t *testing.T) {
	info := handleGetCoreInfo()
	if info.Version != constant.Version || info.GoVersion != runtime.Version() {
		t.Fatalf("unexpected versions: %+v", info)
	}
	if info.RainCoreVersion != rainCoreVersion || info.MihomoVersion != mihomoVersion {
		t.Fatalf("unexpected core versions: %+v", info)
	}
	if info.Platform != runtime.GOOS || info.Architecture != runtime.GOARCH {
		t.Fatalf("unexpected target: %+v", info)
	}
	if !reflect.DeepEqual(info.Tags, append([]string{}, features.Tags()...)) {
		t.Fatalf("unexpected build tags: %v", info.Tags)
	}
	if !features.Android && info.ExecutablePath == "" {
		t.Fatal("desktop Core must identify its executable")
	}
	if features.Android && info.ExecutablePath != "" {
		t.Fatal("Android must not report the host process as the Core executable")
	}
	if !reflect.DeepEqual(info.ExtensionProtocol, extensions.SupportedProtocols) {
		t.Fatalf("unexpected extension protocols: %v", info.ExtensionProtocol)
	}
	if methodHandlers[getCoreInfoMethod] == nil {
		t.Fatal("getCoreInfo is not registered")
	}
}

func TestCoreInfoSharedWireFixture(t *testing.T) {
	data, err := os.ReadFile("../test/fixtures/core_info.json")
	if err != nil {
		t.Fatal(err)
	}
	var fixture map[string]any
	if err := json.Unmarshal(data, &fixture); err != nil {
		t.Fatal(err)
	}
	encoded, err := json.Marshal(fixture)
	if err != nil {
		t.Fatal(err)
	}
	var info CoreInfo
	if err := json.Unmarshal(encoded, &info); err != nil {
		t.Fatal(err)
	}
	result, err := json.Marshal(info)
	if err != nil {
		t.Fatal(err)
	}
	var actual map[string]any
	if err := json.Unmarshal(result, &actual); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(actual, fixture) {
		t.Fatalf("CoreInfo wire fields changed: %s", result)
	}
}

func TestCoreInfoReportsAppliedFakeIPRanges(t *testing.T) {
	for _, tc := range []struct {
		name string
		cfg  *config.Config
		want string
	}{
		{name: "no applied profile"},
		{name: "no configured ranges", cfg: &config.Config{DNS: &config.DNS{}}, want: `[]`},
		{name: "default IPv4", cfg: &config.Config{DNS: &config.DNS{
			FakeIPRange: netip.MustParsePrefix(config.DefaultRawConfig().DNS.FakeIPRange),
		}}, want: `["198.18.0.0/16"]`},
		{name: "custom IPv4 and IPv6", cfg: &config.Config{DNS: &config.DNS{
			FakeIPRange:  netip.MustParsePrefix("198.19.64.1/20"),
			FakeIPRange6: netip.MustParsePrefix("fd12:3456::1/48"),
		}}, want: `["198.19.64.0/20","fd12:3456::/48"]`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			configMu.Lock()
			previous := currentConfig
			currentConfig = tc.cfg
			configMu.Unlock()
			t.Cleanup(func() {
				configMu.Lock()
				currentConfig = previous
				configMu.Unlock()
			})
			data, err := json.Marshal(handleGetCoreInfo())
			if err != nil {
				t.Fatal(err)
			}
			var fields map[string]json.RawMessage
			if err := json.Unmarshal(data, &fields); err != nil {
				t.Fatal(err)
			}
			if got := string(fields["fakeIpRanges"]); got != tc.want {
				t.Errorf("fakeIpRanges = %q, want %q", got, tc.want)
			}
		})
	}
}

func TestCoreInfoIgnoresStaleTunConfigWithoutAnAppliedProfile(t *testing.T) {
	configMu.Lock()
	previousConfig, previousTun := currentConfig, listener.LastTunConf
	previousRunning := isRunning.Swap(true)
	currentConfig = nil
	listener.LastTunConf.Enable = true
	configMu.Unlock()
	t.Cleanup(func() {
		configMu.Lock()
		defer configMu.Unlock()
		currentConfig = previousConfig
		listener.LastTunConf = previousTun
		isRunning.Store(previousRunning)
	})
	if info := handleGetCoreInfo(); info.TunActive {
		t.Fatal("an absent listener must not inherit the previous TUN status")
	}
}

func TestCoreInfoReportsTheCurrentTunStartFailure(t *testing.T) {
	if features.Android {
		t.Skip("desktop TUN is not used on Android")
	}
	configMu.Lock()
	previousConfig, previousTun := currentConfig, listener.LastTunConf
	previousRunning, previousPaused := isRunning.Load(), onDemandPaused.Swap(false)
	cfg := &config.Config{General: &config.General{}}
	cfg.General.Tun.Enable = true
	cfg.General.Tun.DNSHijack = []string{"first-invalid-dns-hijack"}
	currentConfig = cfg
	configMu.Unlock()
	previousLevel := log.Level()
	log.SetLevel(log.SILENT)
	t.Cleanup(func() {
		handleStopListener()
		configMu.Lock()
		defer configMu.Unlock()
		currentConfig = previousConfig
		listener.LastTunConf = previousTun
		isRunning.Store(previousRunning)
		onDemandPaused.Store(previousPaused)
		log.SetLevel(previousLevel)
	})

	check := func(wantFailure bool) {
		t.Helper()
		info := handleGetCoreInfo()
		if info.TunActive {
			t.Fatal("an invalid adapter config must not start a TUN")
		}
		if !wantFailure {
			if info.TunError != "" {
				t.Errorf("tunError = %q, want empty", info.TunError)
			}
			return
		}
		if !strings.HasPrefix(info.TunError, "parse dns-hijack url error:") {
			t.Errorf("tunError = %q, want a dns-hijack error", info.TunError)
		}
	}

	if !handleStartListener() {
		t.Fatal("the listener RPC must remain compatible")
	}
	check(true)
	handleSetOnDemandPaused(&OnDemandPauseParams{Paused: true})
	check(false)
	configMu.Lock()
	cfg.General.Tun.DNSHijack = []string{"second-invalid-dns-hijack"}
	configMu.Unlock()
	handleSetOnDemandPaused(&OnDemandPauseParams{})
	check(true)
	handleStopListener()
	check(false)
}

func TestCoreBuildTime(t *testing.T) {
	for _, value := range []string{"", "unknown time", "not a timestamp"} {
		if coreBuildTime(value) != nil {
			t.Fatalf("invented a build time for %q", value)
		}
	}
	parsed := coreBuildTime("2026-10-02T11:05:06.123+03:00")
	want := time.Date(2026, 10, 2, 8, 5, 6, 123000000, time.UTC)
	if parsed == nil || !parsed.Equal(want) || parsed.Location() != time.UTC {
		t.Fatalf("expected UTC timestamp, got %v", parsed)
	}
}
