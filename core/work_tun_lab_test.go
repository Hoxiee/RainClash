//go:build linux && !android && with_gvisor

package core

import (
	"context"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"strings"
	"testing"
	"time"

	"core/workpolicy"
	"github.com/metacubex/mihomo/log"

	"github.com/metacubex/sing-tun"
	"github.com/metacubex/sing/common/buf"
	M "github.com/metacubex/sing/common/metadata"
	"github.com/metacubex/sing/common/network"
)

type echoWorkTunHandler struct{}

func (echoWorkTunHandler) PrepareConnection(string, M.Socksaddr, M.Socksaddr, tun.DirectRouteContext, time.Duration) (tun.DirectRouteDestination, error) {
	return nil, nil
}
func (echoWorkTunHandler) NewConnection(_ context.Context, conn net.Conn, _ M.Metadata) error {
	defer conn.Close()
	_, err := io.Copy(conn, conn)
	return err
}
func (echoWorkTunHandler) NewPacket(_ context.Context, _ netip.AddrPort, packet *buf.Buffer, metadata M.Metadata, init func(network.PacketConn) network.PacketWriter) {
	if err := init(nil).WritePacket(packet, metadata.Destination); err != nil {
		packet.Release()
	}
}
func (echoWorkTunHandler) NewError(context.Context, error) {}

func TestWorkTunNativeLab(t *testing.T) {
	if os.Getenv("STRICT_WORK_LAB") == "" {
		t.Skip("requires the isolated strict work lab")
	}
	mapping, err := os.ReadFile("/proc/self/uid_map")
	fields := strings.Fields(string(mapping))
	if err != nil || len(fields) != 3 || fields[0] != "0" || fields[2] != "1" {
		t.Fatal("native work tests require the isolated user/network namespace")
	}
	for _, stackName := range []string{"mips", "system", "gvisor", "mixed"} {
		t.Run(stackName, func(t *testing.T) {
			options := tun.Options{Name: "rc-work-test", MTU: 1500, Inet4Address: []netip.Prefix{netip.MustParsePrefix("198.19.0.1/30")}, DNSMode: tun.DNSModeDisabled, Logger: log.SingLogger}
			raw, err := tun.New(options)
			if err != nil {
				t.Fatal(err)
			}
			identity, err := net.InterfaceByName(options.Name)
			if err != nil {
				raw.Close()
				t.Fatal(err)
			}
			owner := &workTun{raw: raw, name: stackName, options: tun.StackOptions{Context: context.Background(), TunOptions: options, Handler: echoWorkTunHandler{}, UDPTimeout: time.Minute, Logger: log.SingLogger}, done: make(chan struct{})}
			domains := []*workpolicy.TransportDomain{workpolicy.NewTransportDomain(), workpolicy.NewTransportDomain()}
			t.Cleanup(func() {
				owner.Close()
				raw.Close()
				if owner.started {
					<-owner.done
				}
				for _, domain := range domains {
					domain.Revoke()
				}
			})
			if err := owner.stage(domains[0]); err != nil {
				t.Fatal(err)
			}
			if err := owner.Start(); err != nil {
				t.Fatal(err)
			}
			old := owner.view
			probe := func(generation int) {
				t.Helper()
				for _, protocol := range []string{"udp", "tcp"} {
					conn, err := net.DialTimeout(protocol, "198.19.0.2:18080", time.Second*3)
					if err != nil {
						t.Fatalf("%s: %v", protocol, err)
					}
					conn.SetDeadline(time.Now().Add(time.Second * 3))
					payload := fmt.Sprintf("%s-%s-generation-%d", stackName, protocol, generation)
					answer := make([]byte, len(payload))
					attempts := 1
					if protocol == "udp" {
						attempts = 3
					}
					for range attempts {
						if _, err = conn.Write([]byte(payload)); err != nil {
							break
						}
						if protocol == "udp" {
							conn.SetReadDeadline(time.Now().Add(time.Second / 4))
						}
						_, err = io.ReadFull(conn, answer)
						if timeout, ok := err.(net.Error); !ok || !timeout.Timeout() {
							break
						}
					}
					conn.Close()
					if err != nil || string(answer) != payload {
						t.Fatalf("%s generation %d echo: %q %v", protocol, generation, answer, err)
					}
				}
			}
			probe(1)
			domains[0].Revoke()
			if err := owner.retire(); err != nil {
				t.Fatal(err)
			}
			if n, err := old.Write([]byte("revoked generation")); n != 0 || err != workpolicy.ErrStale {
				t.Fatalf("old TUN output: %d %v", n, err)
			}
			if err := owner.stage(domains[1]); err != nil {
				t.Fatal(err)
			}
			current, err := net.InterfaceByName(options.Name)
			if err != nil || current.Index != identity.Index {
				t.Fatalf("TUN identity changed: %v %v", current, err)
			}
			probe(2)
		})
	}
}
