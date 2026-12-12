package core

import (
	"runtime"
	"runtime/debug"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/metacubex/mihomo/adapter/inbound"
	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/mihomo/component/updater"
	"github.com/metacubex/mihomo/config"
	"github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/constant/features"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/listener"
	LC "github.com/metacubex/mihomo/listener/config"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

var (
	isInit           atomic.Bool
	isRunning        atomic.Bool
	onDemandPaused   atomic.Bool
	onDemandFullStop atomic.Bool
	sdkVersion       atomic.Int32
	desktopTunError  string
)

func handleInitClash(params *InitParams) bool {
	configMu.Lock()
	defer configMu.Unlock()
	if !permittedDesktopHome(params.HomeDir) {
		return false
	}
	sdkVersion.Store(int32(params.Version))
	constant.SetHomeDir(params.HomeDir)
	initOwnership(params.HomeDir)
	clearSpilledResponses()
	isInit.Store(true)
	return true
}

func handleGetIsInit() bool {
	return isInit.Load()
}

func handleStartListener() bool {
	configMu.Lock()
	defer configMu.Unlock()
	isRunning.Store(true)
	signalListenersStarted()
	updateListeners(currentConfig)
	resolver.ResetConnection()
	resetTelegramProxyConnections()
	// A probe already out left before the TUN routes and over the DNS
	// connections just dropped, so its answer must not stand for this route.
	bumpRouteEpoch()
	if e := rcxReady(); e != nil {
		e.SetRunning(true)
	}
	return true
}

func handleStopListener() bool {
	configMu.Lock()
	defer configMu.Unlock()
	isRunning.Store(false)
	onDemandPaused.Store(false)
	desktopTunError = ""
	listener.StopListener()
	resolver.ResetConnection()
	if e := rcxIfReady(); e != nil {
		e.SetRunning(false)
	}
	return true
}

func stopListenersAfterTunClose() {
	if isRunning.Load() && !onDemandPaused.Load() {
		handleStopListener()
	}
}

func updateListeners(cfg *config.Config) {
	desktopTunError = ""
	if cfg == nil || !isRunning.Load() {
		return
	}
	if onDemandPaused.Load() && onDemandFullStop.Load() {
		if !features.Android {
			tunConf := cfg.General.Tun
			tunConf.Enable = false
			listener.ReCreateTun(tunConf, tunnel.Tunnel)
		}
		listener.PatchInboundListeners(nil, tunnel.Tunnel, true)
		listener.StopListener()
		return
	}
	general := cfg.General
	listener.PatchInboundListeners(cfg.Listeners, tunnel.Tunnel, true)

	listener.SetAllowLan(general.AllowLan)
	inbound.SetSkipAuthPrefixes(general.SkipAuthPrefixes)
	inbound.SetAllowedIPs(general.LanAllowedIPs)
	inbound.SetDisAllowedIPs(general.LanDisAllowedIPs)

	listener.SetBindAddress(general.BindAddress)
	listener.ReCreateHTTP(general.Port, tunnel.Tunnel)
	listener.ReCreateSocks(general.SocksPort, tunnel.Tunnel)
	listener.ReCreateRedir(general.RedirPort, tunnel.Tunnel)
	listener.ReCreateTProxy(general.TProxyPort, tunnel.Tunnel)
	listener.ReCreateMixed(general.MixedPort, tunnel.Tunnel)
	listener.ReCreateShadowSocks(general.ShadowSocksConfig, tunnel.Tunnel)
	listener.ReCreateVmess(general.VmessConfig, tunnel.Tunnel)
	listener.ReCreateTuic(general.TuicServer, tunnel.Tunnel)
	if !features.Android {
		tunConf := general.Tun
		if onDemandPaused.Load() {
			tunConf.Enable = false
		}
		desktopTunError = recreateDesktopTun(tunConf)
	}
}

func recreateDesktopTun(cfg LC.Tun) (failure string) {
	if !cfg.Enable {
		listener.ReCreateTun(cfg, tunnel.Tunnel)
		return ""
	}
	sub := log.Subscribe()
	result := make(chan string, 1)
	go func() {
		var message string
		for event := range sub {
			detail, matches := strings.CutPrefix(event.Payload, "Start TUN listening error: ")
			if matches && event.LogLevel == log.ERROR {
				message = detail
			}
		}
		result <- message
	}()
	failed := false
	defer func() {
		log.UnSubscribe(sub)
		if captured := <-result; failed {
			failure = captured
		}
	}()

	listener.ReCreateTun(cfg, tunnel.Tunnel)
	failed = !listener.GetTunConf().Enable
	if failed {
		// ReCreateTun only logs its error. A second send to mihomo's unbuffered
		// source waits for the first event to reach subscribers before we detach.
		log.Debugln("Desktop TUN listener unavailable after setup")
	}
	return ""
}

func handleShutdown() bool {
	stopDesktopWork()
	handleStopLog()
	stopRouteWatch()

	configMu.Lock()
	isRunning.Store(false)
	onDemandPaused.Store(false)
	desktopTunError = ""
	listener.StopListener()
	updater.StopGeoUpdater()
	executor.Shutdown()
	currentConfig = nil
	isInit.Store(false)
	configMu.Unlock()

	handleForceGC()
	return true
}

func handleForceGC() {
	tunnel.InvalidateAllProxies()
	debug.FreeOSMemory()
}

// mihomo loads providers without waiting for them, so its own GC misses their decode buffers.
var (
	loadReleaseDelay  = 2 * time.Second
	releaseLoadMemory = debug.FreeOSMemory

	loadReleaseMu    sync.Mutex
	loadReleaseTimer *time.Timer
)

func scheduleLoadMemoryRelease() {
	loadReleaseMu.Lock()
	defer loadReleaseMu.Unlock()
	if loadReleaseTimer == nil {
		loadReleaseTimer = time.AfterFunc(loadReleaseDelay, func() { releaseLoadMemory() })
		return
	}
	loadReleaseTimer.Reset(loadReleaseDelay)
}

// HeapIdle still counts spans the runtime has already handed back to the OS,
// so the retained-but-unused figure subtracts HeapReleased.
func handleGetMemoryStats() MemoryStats {
	var stats runtime.MemStats
	runtime.ReadMemStats(&stats)
	return MemoryStats{
		Rss:          statistic.DefaultManager.Memory(),
		HeapInuse:    stats.HeapInuse,
		HeapIdle:     stats.HeapIdle - stats.HeapReleased,
		StackInuse:   stats.StackInuse,
		RuntimeOther: stats.MSpanInuse + stats.MCacheInuse + stats.BuckHashSys + stats.GCSys + stats.OtherSys,
	}
}

type OnDemandPauseParams struct {
	Paused   bool `json:"paused"`
	FullStop bool `json:"fullStop"`
}

func handleSetOnDemandPaused(params *OnDemandPauseParams) bool {
	configMu.Lock()
	defer configMu.Unlock()
	if !isRunning.Load() {
		return true
	}
	onDemandFullStop.Store(params.FullStop)
	onDemandPaused.Store(params.Paused)
	updateListeners(currentConfig)
	resolver.ResetConnection()
	resetTelegramProxyConnections()
	bumpRouteEpoch()
	return true
}
