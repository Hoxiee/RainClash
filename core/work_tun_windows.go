package core

import (
	"github.com/metacubex/sing-tun"
	"golang.org/x/sys/windows"
	"syscall"
	"unsafe"
)

var convertWorkInterfaceAlias = windows.NewLazySystemDLL("iphlpapi.dll").NewProc("ConvertInterfaceAliasToLuid")

func workTunIdentity(name string) (uint64, error) {
	alias, err := windows.UTF16PtrFromString(name)
	if err != nil {
		return 0, err
	}
	var luid uint64
	status, _, _ := convertWorkInterfaceAlias.Call(uintptr(unsafe.Pointer(alias)), uintptr(unsafe.Pointer(&luid)))
	if status != 0 {
		return 0, syscall.Errno(status)
	}
	return luid, nil
}

type windowsWorkTun struct{ *workTunView }

func (v *windowsWorkTun) ReadPacket() ([]byte, func(), error) {
	buffer := make([]byte, 65535)
	n, err := v.Read(buffer)
	return buffer[:n], func() {}, err
}

func workTunNativeDevice(view *workTunView) tun.Tun { return &windowsWorkTun{view} }

func workTunReader(device tun.Tun, mtu int) func() ([][]byte, error) {
	if native, ok := device.(tun.WinTun); ok {
		return func() ([][]byte, error) {
			packet, release, err := native.ReadPacket()
			copy := append([]byte(nil), packet...)
			if release != nil {
				release()
			}
			if len(copy) == 0 {
				return nil, err
			}
			return [][]byte{copy}, err
		}
	}
	if mtu <= 0 {
		mtu = 65535
	}
	buffer := make([]byte, mtu)
	return func() ([][]byte, error) {
		n, err := device.Read(buffer)
		if n == 0 {
			return nil, err
		}
		return [][]byte{append([]byte(nil), buffer[:n]...)}, err
	}
}
