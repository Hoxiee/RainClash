//go:build android || (!linux && !windows)

package core

import (
	"core/sitelock"
	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	LC "github.com/metacubex/mihomo/listener/config"
)

func checkWorkDial(*adapter.Proxy, *C.Metadata) (bool, error) { return false, nil }

func workLockProblems(*sitelock.Set) []sitelock.Problem { return nil }

func validateWorkConfig(*config.Config) error    { return nil }
func validateWorkTunChange(LC.Tun, LC.Tun) error { return nil }
