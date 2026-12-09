package workpolicy

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/component/egress"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel"
	"github.com/miekg/dns"
)

func labKey(t *testing.T, dir, name string) (key [32]byte) {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join(dir, name))
	if err != nil {
		t.Fatal(err)
	}
	data, err := base64.StdEncoding.DecodeString(strings.TrimSpace(string(raw)))
	if err != nil || len(data) != len(key) {
		t.Fatalf("invalid fixture key in %s", name)
	}
	copy(key[:], data)
	return
}

func TestWireGuardLab(t *testing.T) {
	dir := os.Getenv("STRICT_WORK_LAB")
	if dir == "" {
		t.Skip("requires the strict work peer lab")
	}
	var barrier Barrier
	previousFactory := egress.Capture
	var transports atomic.Pointer[TransportDomain]
	transports.Store(NewTransportDomain())
	egress.Capture = func() egress.Domain { return transports.Load() }
	t.Cleanup(func() { transports.Load().Revoke(); egress.Capture = previousFactory })
	work := coverage(t, "198.18.0.1/32", "work.test")
	dst := Destination{IP: netip.MustParseAddr("198.18.0.1")}
	ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
	defer cancel()
	expected := make(map[string]string)
	newID := func(receiver string) string {
		var id [16]byte
		rand.Read(id[:])
		token := hex.EncodeToString(id[:])
		expected[token] = receiver
		return token
	}
	stageExit := func(name, endpoint string, generation uint64) *WorkExit {
		t.Helper()
		if err := barrier.Seal(generation, work); err != nil {
			t.Fatal(err)
		}
		transports.Load().Revoke()
		transports.Store(NewTransportDomain())
		peer := Peer{Endpoint: netip.MustParseAddrPort(endpoint), Local4: netip.MustParsePrefix("198.18.0.2/32"),
			Resolver: netip.MustParseAddrPort("198.18.0.1:53"), Allowed: []netip.Prefix{netip.MustParsePrefix("198.18.0.1/32")},
			PrivateKey: labKey(t, dir, name+".client"), PublicKey: labKey(t, dir, name+".pub")}
		e, err := barrier.Stage(generation, peer)
		if err != nil {
			t.Fatal(err)
		}
		return e
	}
	checkDial := func(e *WorkExit) {
		t.Helper()
		if _, err := e.Dial(ctx, "tcp", dst, 18080); !errors.Is(err, ErrRefused) {
			t.Fatalf("closed dial: %v", err)
		}
	}
	query := func(receiver string) *dns.Msg {
		id := newID(receiver)
		q := new(dns.Msg)
		q.SetQuestion(id+".work.test.", dns.TypeA)
		value, err := strconv.ParseUint(id[:4], 16, 16)
		if err != nil {
			t.Fatal(err)
		}
		q.Id = uint16(value)
		return q
	}
	probe := func(name string, e *WorkExit) []net.Conn {
		t.Helper()
		var streams []net.Conn
		for _, network := range []string{"tcp", "udp"} {
			conn, err := e.Dial(ctx, network, dst, 18080)
			if err != nil {
				t.Fatalf("%s %s dial: %v", name, network, err)
			}
			t.Cleanup(func() { conn.Close() })
			conn.SetDeadline(time.Now().Add(5 * time.Second))
			id := newID(name)
			payload := []byte(id)
			if network == "tcp" {
				payload = append(payload, '\n')
			}
			if _, err := conn.Write(payload); err != nil {
				t.Fatal(err)
			}
			got := make([]byte, len(payload))
			if _, err := io.ReadFull(conn, got); err != nil || !bytes.Equal(got, payload) {
				t.Fatalf("%s %s echo: %q, %v", name, network, got, err)
			}
			streams = append(streams, conn)
		}
		proxy := e.Proxy()
		for _, personal := range tunnel.AllProxies() {
			if personal == proxy {
				t.Fatal("private work exit entered AllProxies")
			}
		}
		m := &C.Metadata{DstIP: dst.IP, DstPort: 18080, NetWork: C.TCP}
		stream, err := proxy.DialContext(ctx, m)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { stream.Close() })
		id := newID(name)
		if _, err := stream.Write([]byte(id + "\n")); err != nil {
			t.Fatal(err)
		}
		got := make([]byte, len(id)+1)
		if _, err := io.ReadFull(stream, got); err != nil || string(got) != id+"\n" {
			t.Fatalf("private adapter echo: %q %v", got, err)
		}
		streams = append(streams, stream)
		m.NetWork = C.UDP
		packets, err := proxy.ListenPacketContext(ctx, m)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { packets.Close() })
		if !e.OwnsConnection(packets) {
			t.Fatal("private UDP ownership was lost through wrappers")
		}
		id = newID(name)
		if _, err := packets.WriteTo([]byte(id), net.UDPAddrFromAddrPort(netip.AddrPortFrom(dst.IP, 18080))); err != nil {
			t.Fatal(err)
		}
		var reply [32]byte
		n, _, err := packets.ReadFrom(reply[:])
		if err != nil || string(reply[:n]) != id {
			t.Fatalf("private UDP adapter echo: %q %v", reply[:n], err)
		}
		err = e.Exchange(ctx, query(name), func(m *dns.Msg) error {
			if len(m.Answer) != 1 || m.Answer[0].(*dns.A).A.String() != dst.IP.String() {
				return errors.New("wrong corporate DNS answer")
			}
			return nil
		})
		if err != nil {
			t.Fatal(err)
		}
		original := Destination{Host: "rewritten.personal.invalid", OriginalHost: newID(name) + ".work.test", IP: netip.MustParseAddr("203.0.113.1")}
		if ip, err := e.Resolve(ctx, original); err != nil || ip != dst.IP {
			t.Fatalf("original work name was lost after hosts mapping: %s %v", ip, err)
		}
		original.OriginalHost, original.OriginalIP = "", dst.IP
		if ip, err := e.Resolve(ctx, original); err != nil || ip != dst.IP {
			t.Fatalf("original work address was lost after mapping: %s %v", ip, err)
		}
		dnsID, httpID := newID(name), newID(name)
		if err := e.Probe(ctx, "http://"+dnsID+".work.test:18081/probe/"+httpID, 204); err != nil {
			t.Fatalf("private work probe: %v", err)
		}
		return streams
	}
	a := stageExit("A", "192.0.2.6:51820", 1)
	checkDial(a)
	if err := barrier.Open(1); err != nil {
		t.Fatal(err)
	}
	old := probe("A", a)
	b := stageExit("B", "192.0.2.10:51820", 2)
	checkDial(a)
	checkDial(b)
	checkOldWrites := func() {
		t.Helper()
		for i, c := range old {
			payload := newID("")
			if i != 1 {
				payload += "\n"
			}
			if n, err := c.Write([]byte(payload)); n != 0 || !errors.Is(err, ErrRefused) {
				t.Fatalf("stale write: %d %v", n, err)
			}
		}
	}
	checkOldWrites()
	if err := b.Exchange(ctx, query(""), func(*dns.Msg) error { return errors.New("premature DNS publication") }); !errors.Is(err, ErrRefused) {
		t.Fatal(err)
	}
	if err := barrier.Open(2); err != nil {
		t.Fatal(err)
	}
	probe("B", b)
	checkOldWrites()
	checkDial(a)
	if err := barrier.Seal(3, nil); err != nil {
		t.Fatal(err)
	}
	if err := barrier.Open(3); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"A", "B", "personal"} {
		log, err := os.Open(filepath.Join(dir, name+".jsonl"))
		if err != nil {
			t.Fatal(err)
		}
		scanner := bufio.NewScanner(log)
		for scanner.Scan() {
			var record struct {
				ID       string
				Receiver string
			}
			if err := json.Unmarshal(scanner.Bytes(), &record); err != nil {
				t.Fatal(err)
			}
			if want, ours := expected[record.ID]; ours {
				if want != name || record.Receiver != name {
					t.Fatalf("probe %s reached %s, expected %q", record.ID, name, want)
				}
				expected[record.ID] = "" // a duplicate at any receiver now fails
			}
		}
		log.Close()
		if err := scanner.Err(); err != nil {
			t.Fatal(err)
		}
	}
	for id, missing := range expected {
		if missing != "" {
			t.Fatalf("missing probe %s at %s", id, missing)
		}
	}
}
