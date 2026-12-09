package core

import (
	"core/extensions"
	"net/http"
	"time"

	"github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel"
)

const extensionCatalogURL = "https://github.com/Hoxiee/rainclash-extensions/releases/latest/download"

var extensionManager = extensions.New(extensions.Config{
	Home: func() string {
		if !isInit.Load() {
			return ""
		}
		return constant.Path.HomeDir()
	},
	Spawn:      safeGo,
	Logf:       logExtension,
	Lookup:     lookupProxy,
	Proxies:    tunnel.AllProxies,
	LogLevel:   func() string { return log.Level().String() },
	CatalogURL: extensionCatalogURL,
	CatalogKey: extensions.PinnedCatalogKey(),
	HTTPClient: &http.Client{Transport: coreHTTPTransport{}, Timeout: 2 * time.Minute},
})

func init() {
	extensionManager.Register()
}

func logExtension(level extensions.Level, format string, args ...any) {
	switch level {
	case extensions.LevelDebug:
		log.Debugln(format, args...)
	case extensions.LevelInfo:
		log.Infoln(format, args...)
	case extensions.LevelWarning:
		log.Warnln(format, args...)
	default:
		log.Errorln(format, args...)
	}
}

func handleGetExtensions() extensions.Catalog {
	return extensionManager.Catalog()
}

func handleDescribeExtensions(args extensions.DescribeArgs) []extensions.Description {
	result, err := networkEffect(func() ([]extensions.Description, error) { return extensionManager.Describe(args.Links), nil })
	if err != nil {
		result = make([]extensions.Description, len(args.Links))
		for i, link := range args.Links {
			result[i] = extensions.Description{Link: link, Error: err.Error()}
		}
	}
	return result
}

func handleInstallExtension(args extensions.InstallArgs) (extensions.Installed, error) {
	return networkEffect(func() (extensions.Installed, error) { return extensionManager.Install(args.ID) })
}

func handleInstallLocalExtension(args extensions.LocalInstallArgs) (extensions.Installed, error) {
	return networkEffect(func() (extensions.Installed, error) { return extensionManager.InstallLocal(args.Path) })
}

func handleRemoveExtension(args extensions.ExtensionIDArgs) (bool, error) {
	return true, extensionManager.Remove(args.ID)
}

func handleRetryExtension(args extensions.ExtensionIDArgs) bool {
	extensionManager.Retry(args.ID)
	return true
}

func refreshExtensionCatalog() (extensions.Catalog, error) {
	if _, err := networkEffect(func() (bool, error) { return true, extensionManager.RefreshCatalog() }); err != nil {
		return extensions.Catalog{}, err
	}
	return extensionManager.Catalog(), nil
}
