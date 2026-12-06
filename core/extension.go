package core

import (
	"core/extensions"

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
	return extensionManager.Describe(args.Links)
}

func handleInstallExtension(args extensions.InstallArgs) (extensions.Installed, error) {
	return extensionManager.Install(args.ID)
}

func handleInstallLocalExtension(args extensions.LocalInstallArgs) (extensions.Installed, error) {
	return extensionManager.InstallLocal(args.Path)
}

func handleRemoveExtension(args extensions.ExtensionIDArgs) (bool, error) {
	return true, extensionManager.Remove(args.ID)
}

func handleRetryExtension(args extensions.ExtensionIDArgs) bool {
	extensionManager.Retry(args.ID)
	return true
}

func refreshExtensionCatalog() (extensions.Catalog, error) {
	if err := extensionManager.RefreshCatalog(); err != nil {
		return extensions.Catalog{}, err
	}
	return extensionManager.Catalog(), nil
}
