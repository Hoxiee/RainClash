package core

import (
	"core/extensions"
	"os"
	"runtime"
	"time"

	"github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/constant/features"
	"github.com/metacubex/mihomo/listener"
)

type CoreInfo struct {
	Version           string     `json:"version"`
	RainCoreVersion   string     `json:"rainCoreVersion"`
	MihomoVersion     string     `json:"mihomoVersion"`
	GoVersion         string     `json:"goVersion"`
	Platform          string     `json:"platform"`
	Architecture      string     `json:"architecture"`
	BuildTime         *time.Time `json:"buildTime"`
	Tags              []string   `json:"tags"`
	WorkingDirectory  string     `json:"workingDirectory"`
	ExecutablePath    string     `json:"executablePath"`
	TunActive         bool       `json:"tunActive"`
	TunDevice         string     `json:"tunDevice,omitempty"`
	TunError          string     `json:"tunError,omitempty"`
	FakeIPRanges      *[]string  `json:"fakeIpRanges,omitempty"`
	ExtensionProtocol []int      `json:"extensionProtocol"`
}

func handleGetCoreInfo() CoreInfo {
	info := CoreInfo{
		Version:           constant.Version,
		RainCoreVersion:   rainCoreVersion,
		MihomoVersion:     mihomoVersion,
		GoVersion:         runtime.Version(),
		Platform:          runtime.GOOS,
		Architecture:      runtime.GOARCH,
		BuildTime:         coreBuildTime(constant.BuildTime),
		Tags:              append([]string{}, features.Tags()...),
		ExtensionProtocol: append([]int{}, extensions.SupportedProtocols...),
	}
	if !features.Android {
		info.ExecutablePath, _ = os.Executable()
	}
	configMu.Lock()
	defer configMu.Unlock()
	if cfg := currentConfig; cfg != nil {
		ranges := maskedPrefixes(configuredFakeIPRanges(cfg))
		info.FakeIPRanges = &ranges
		// GetTunConf can return the last listener settings after it has closed.
		if !features.Android && isRunning.Load() && !onDemandPaused.Load() && cfg.General != nil && cfg.General.Tun.Enable {
			if tun := listener.GetTunConf(); tun.Enable {
				info.TunActive = true
				info.TunDevice = tun.Device
			} else {
				info.TunError = desktopTunError
			}
		}
	}
	if isInit.Load() {
		info.WorkingDirectory = constant.Path.HomeDir()
	}
	return info
}

func coreBuildTime(value string) *time.Time {
	parsed, err := time.Parse(time.RFC3339Nano, value)
	if err != nil {
		return nil
	}
	utc := parsed.UTC()
	return &utc
}
