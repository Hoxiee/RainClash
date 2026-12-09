package workpolicy

import (
	"net"
	"net/netip"
	"testing"

	"github.com/metacubex/mihomo/component/egress"
	C "github.com/metacubex/mihomo/constant"
)

type sourcePacket struct{}

func (sourcePacket) Data() []byte                                { return nil }
func (sourcePacket) WriteBack(p []byte, _ net.Addr) (int, error) { return len(p), nil }
func (sourcePacket) Drop()                                       {}
func (sourcePacket) LocalAddr() net.Addr {
	return &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 47115}
}

func TestWorkUDPSeparatesDestinationsAndGenerations(t *testing.T) {
	var b Barrier
	previous := egress.UDPPartition
	egress.UDPPartition = b.UDPPartition
	t.Cleanup(func() { egress.UDPPartition = previous })
	key := func(address string) string {
		return C.NewPacketAdapter(sourcePacket{}, &C.Metadata{NetWork: C.UDP, DstIP: netip.MustParseAddr(address), DstPort: 443}).Key()
	}
	ordinary := key("203.0.113.1")
	if key("198.18.0.1") != ordinary {
		t.Fatal("ordinary UDP session semantics changed")
	}
	policy := coverage(t, "198.18.0.0/24", "work.test")
	if err := b.Seal(1, policy); err != nil {
		t.Fatal(err)
	}
	first := key("198.18.0.1")
	if first == key("203.0.113.1") || first == key("198.18.0.2") || first == ordinary {
		t.Fatal("different destinations share a work UDP session")
	}
	stage(t, &b, 1)
	if err := b.Open(1); err != nil {
		t.Fatal(err)
	}
	if err := b.Seal(2, policy); err != nil {
		t.Fatal(err)
	}
	if first == key("198.18.0.1") {
		t.Fatal("a new generation reused the old NAT entry")
	}
	if err := b.Seal(3, nil); err != nil {
		t.Fatal(err)
	}
	if err := b.Open(3); err != nil {
		t.Fatal(err)
	}
	if key("198.18.0.1") != ordinary {
		t.Fatal("disabled work retained a UDP partition")
	}
}
