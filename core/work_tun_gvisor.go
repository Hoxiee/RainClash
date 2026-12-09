//go:build with_gvisor && ((linux && !android) || windows)

package core

import (
	"context"
	"io"
	"net"

	"github.com/metacubex/gvisor/pkg/buffer"
	"github.com/metacubex/gvisor/pkg/tcpip"
	"github.com/metacubex/gvisor/pkg/tcpip/header"
	"github.com/metacubex/gvisor/pkg/tcpip/link/channel"
	"github.com/metacubex/gvisor/pkg/tcpip/stack"
	"github.com/metacubex/mihomo/component/egress"
	"github.com/metacubex/sing-tun"
)

type gvisorWorkTun struct{ *workTunView }
type workLinkEndpoint struct{ *channel.Endpoint }

func (v *gvisorWorkTun) Write(packet []byte) (int, error) { return v.writePacket(packet) }

func (e *workLinkEndpoint) Capabilities() stack.LinkEndpointCapabilities {
	return e.Endpoint.Capabilities() | stack.CapabilityRXChecksumOffload
}

func workTunDevice(view *workTunView) tun.Tun {
	if view.owner.name == "gvisor" || view.owner.name == "mixed" {
		return &gvisorWorkTun{view}
	}
	return workTunNativeDevice(view)
}

func (v *gvisorWorkTun) writePacket(packet []byte) (n int, err error) {
	if device, ok := v.owner.raw.(tun.LinuxTUN); ok && device.FrontHeadroom() > 0 {
		offset := device.FrontHeadroom()
		frame := make([]byte, offset+len(packet))
		copy(frame[offset:], packet)
		err = egress.Run(v.domain, func(context.Context) error {
			if v.ctx.Err() != nil {
				return net.ErrClosed
			}
			_, err := device.BatchWrite([][]byte{frame}, offset)
			return err
		})
		if err == nil {
			n = len(packet)
		}
		return
	}
	return v.workTunView.Write(packet)
}

func (v *gvisorWorkTun) WritePacket(packet *stack.PacketBuffer) (int, error) {
	view := packet.ToView()
	defer view.Release()
	return v.writePacket(view.AsSlice())
}

func (v *gvisorWorkTun) NewEndpoint() (stack.LinkEndpoint, stack.NICOptions, error) {
	endpoint := &workLinkEndpoint{channel.New(64, v.owner.options.TunOptions.MTU, "")}
	safeGo("work TUN output", func() {
		defer func() { endpoint.Close(); endpoint.Drain() }()
		for {
			packet := endpoint.ReadContext(v.ctx)
			if packet == nil {
				return
			}
			_, err := v.WritePacket(packet)
			packet.DecRef()
			if err != nil {
				return
			}
		}
	})
	safeGo("work TUN gVisor input", func() {
		data := make([]byte, 65535)
		for {
			n, err := v.Read(data)
			if err != nil {
				return
			}
			if n == 0 {
				continue
			}
			var protocol tcpip.NetworkProtocolNumber
			switch data[0] >> 4 {
			case 4:
				protocol = header.IPv4ProtocolNumber
			case 6:
				protocol = header.IPv6ProtocolNumber
			default:
				continue
			}
			packet := stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: buffer.MakeWithData(append([]byte(nil), data[:n]...))})
			endpoint.InjectInbound(protocol, packet)
			packet.DecRef()
		}
	})
	return endpoint, stack.NICOptions{}, nil
}

var _ io.ReadWriter = (*gvisorWorkTun)(nil)
