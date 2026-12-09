//go:build !with_gvisor && ((linux && !android) || windows)

package core

import "github.com/metacubex/sing-tun"

func workTunDevice(view *workTunView) tun.Tun { return workTunNativeDevice(view) }
