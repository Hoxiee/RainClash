//go:build linux && !android

package core

import (
	"context"
	"io"
	"net"

	"github.com/metacubex/mihomo/component/egress"
	"github.com/metacubex/sing-tun"
)

type linuxWorkTun struct {
	*workTunView
	native tun.LinuxTUN
}

func (v *linuxWorkTun) FrontHeadroom() int      { return v.native.FrontHeadroom() }
func (v *linuxWorkTun) BatchSize() int          { return v.native.BatchSize() }
func (v *linuxWorkTun) TXChecksumOffload() bool { return v.native.TXChecksumOffload() }

func (v *linuxWorkTun) BatchRead(buffers [][]byte, offset int, sizes []int) (int, error) {
	if len(buffers) == 0 || len(sizes) < len(buffers) || offset < 0 || offset > len(buffers[0]) {
		return 0, io.ErrShortBuffer
	}
	n, err := v.Read(buffers[0][offset:])
	sizes[0] = n
	if err != nil {
		return 0, err
	}
	return 1, nil
}

func (v *linuxWorkTun) BatchWrite(buffers [][]byte, offset int) (n int, err error) {
	err = egress.Run(v.domain, func(context.Context) error {
		if v.ctx.Err() != nil {
			return net.ErrClosed
		}
		n, err = v.native.BatchWrite(buffers, offset)
		return err
	})
	return
}

func workTunNativeDevice(view *workTunView) tun.Tun {
	if native, ok := view.owner.raw.(tun.LinuxTUN); ok {
		return &linuxWorkTun{view, native}
	}
	return view
}

func workTunReader(device tun.Tun, mtu int) func() ([][]byte, error) {
	if mtu <= 0 {
		mtu = 65535
	}
	if native, ok := device.(tun.LinuxTUN); ok && native.FrontHeadroom() > 0 {
		offset := native.FrontHeadroom()
		count := native.BatchSize()
		buffers := make([][]byte, count)
		for i := range buffers {
			buffers[i] = make([]byte, mtu+offset)
		}
		sizes := make([]int, count)
		return func() ([][]byte, error) {
			n, err := native.BatchRead(buffers, offset, sizes)
			packets := make([][]byte, n)
			for i := range packets {
				packets[i] = append([]byte(nil), buffers[i][offset:offset+sizes[i]]...)
			}
			return packets, err
		}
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

func workTunIdentity(name string) (uint64, error) {
	device, err := net.InterfaceByName(name)
	if err != nil {
		return 0, err
	}
	return uint64(device.Index), nil
}
