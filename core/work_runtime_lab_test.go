//go:build linux && !android && with_gvisor

package core

import (
	"bufio"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	D "github.com/miekg/dns"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"core/sitelock"
	"core/workpolicy"
	"errors"

	"github.com/metacubex/mihomo/tunnel"
)

func TestWorkRuntimeNativeLab(t *testing.T) {
	directory := os.Getenv("STRICT_WORK_LAB")
	if directory == "" {
		t.Skip("requires the isolated strict work lab")
	}
	mapping, err := os.ReadFile("/proc/self/uid_map")
	fields := strings.Fields(string(mapping))
	if err != nil || len(fields) != 3 || fields[0] != "0" || fields[2] != "1" {
		t.Fatal("native work tests require the isolated user/network namespace")
	}
	home := t.TempDir()
	if !handleInitClash(&InitParams{HomeDir: home}) {
		t.Fatal("native Core initialization failed")
	}
	dnsAddress := net.JoinHostPort("127.0.0.1", strconv.Itoa(freeTelegramPort(t)))
	controllerAddress := net.JoinHostPort("127.0.0.1", strconv.Itoa(freeTelegramPort(t)))
	profile := `mode: rule
log-level: debug
geo-auto-update: false
find-process-mode: off
tun:
  enable: true
  device: rc-work-test
  stack: system
  auto-route: false
  dns-mode: disabled
  dns-hijack: [any:53]
dns:
  enable: true
  enhanced-mode: normal
  fake-ip-range: 198.19.0.1/16
  nameserver: [192.0.2.14:53]
  default-nameserver: [192.0.2.14:53]
  use-system-hosts: false
proxies:
  - {name: personal, type: http, server: 192.0.2.14, port: 3128}
rules: ['MATCH,personal']
`
	profile = "external-controller: " + controllerAddress + "\n" + strings.Replace(profile, "dns:\n", "dns:\n  listen: "+dnsAddress+"\n", 1)
	if err := os.WriteFile(filepath.Join(home, "config.yaml"), []byte(profile), 0600); err != nil {
		t.Fatal(err)
	}
	locks := []sitelock.Lock{}
	if err := applyConfig(&SetupParams{TestURL: defaultTestURL, SiteLocks: &locks}); err != nil {
		t.Fatal(err)
	}
	if !handleStartListener() {
		t.Fatal("personal listeners did not start")
	}
	ownerTun := desktopWorkTun.Load()
	if ownerTun == nil {
		t.Fatal("personal TUN did not start")
	}
	if out, err := exec.Command("ip", "route", "add", "198.18.0.1/32", "dev", "rc-work-test").CombinedOutput(); err != nil {
		t.Fatalf("isolated route: %s %v", out, err)
	}
	var host workpolicy.Host = &workRuntimeHost{}
	helperAddress := os.Getenv("STRICT_WORK_HELPER_ADDRESS")
	if helperAddress != "" {
		host = workpolicy.NewHostClient(func(ctx context.Context, _, _ string) (net.Conn, error) {
			return new(net.Dialer).DialContext(ctx, "tcp", helperAddress)
		})
	}
	interruptions := &interruptedWorkHost{Host: host, seen: make(map[string]bool)}
	host = interruptions
	authority := &workRuntimeAuthority{save: func(transition workpolicy.Transition) error {
		data, err := json.Marshal(transition)
		if err != nil {
			return err
		}
		file, err := os.OpenFile(filepath.Join(home, "work-intent.json"), os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0600)
		if err != nil {
			return err
		}
		defer file.Close()
		if _, err := file.Write(data); err != nil {
			return err
		}
		if err := file.Sync(); err != nil {
			return err
		}
		dir, err := os.Open(home)
		if err != nil {
			return err
		}
		defer dir.Close()
		return dir.Sync()
	}}
	controller, err := NewDesktopWorkController(host, authority)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { shutdownCore() })
	empty := workpolicy.PublicCoverage{Addresses: []string{}, Suffixes: []string{}}
	covered := workpolicy.PublicCoverage{Addresses: []string{"198.18.0.1/32"}, Suffixes: []string{"work.test"}}
	expected := map[string]string{}
	token := func(receiver string) string {
		var value [16]byte
		rand.Read(value[:])
		id := hex.EncodeToString(value[:])
		expected[id] = receiver
		return id
	}
	readKey := func(file string) (result [32]byte) {
		raw, err := os.ReadFile(filepath.Join(directory, file))
		if err != nil {
			t.Fatal(err)
		}
		decoded, err := base64.StdEncoding.DecodeString(strings.TrimSpace(string(raw)))
		if err != nil || len(decoded) != len(result) {
			t.Fatalf("invalid ephemeral key: %s", file)
		}
		copy(result[:], decoded)
		return
	}
	current := empty
	var stale *coreNetwork
	for i, name := range []string{"A", "B", ""} {
		next := covered
		if name == "" {
			next = empty
		}
		transition := workpolicy.Transition{Generation: uint64(i + 1), Tun: "rc-work-test", InterfaceID: ownerTun.identity, Resolver: netip.MustParseAddr("198.19.0.2"), A: current, B: next}
		plan := workpolicy.Plan{Transition: transition}
		probe := WorkProbe{}
		if name != "" {
			endpoint := "192.0.2.6:51820"
			if name == "B" {
				endpoint = "192.0.2.10:51820"
			}
			plan.Peer = workpolicy.Peer{Endpoint: netip.MustParseAddrPort(endpoint), Resolver: netip.MustParseAddrPort("198.18.0.1:53"), Local4: netip.MustParsePrefix("198.18.0.2/32"), Allowed: []netip.Prefix{netip.MustParsePrefix("198.18.0.1/32")}, PrivateKey: readKey(name + ".client"), PublicKey: readKey(name + ".pub")}
			plan.Peer.MTU, plan.Peer.PersistentKeepalive = 1380, 1
			var err error
			plan.Transition.PeerDigest, err = plan.Peer.PublicDigest()
			if err != nil {
				t.Fatal(err)
			}
			probe = WorkProbe{URL: "http://" + token(name) + ".work.test:18081/probe/" + token(name), Status: 204}
		}
		for attempt := 0; ; attempt++ {
			_, err := controller.Switch(t.Context(), plan, probe)
			if err == nil {
				break
			}
			if !errors.Is(err, errWorkLabInterrupted) || attempt >= 3 {
				t.Fatalf("native switch %s: %v", name, err)
			}
			if interruptions.phase != "open" && workBarrier.Claim(workpolicy.Destination{Host: "db.work.test"}).Route != workpolicy.Denied {
				t.Fatal("interrupted native switch opened work admission")
			}
		}
		if desktopWorkTun.Load() != ownerTun {
			t.Fatal("native replay replaced the physical TUN")
		}
		if identity, err := workTunIdentity("rc-work-test"); err != nil || identity != ownerTun.identity {
			t.Fatalf("TUN identity changed: %d %v", identity, err)
		}
		if name != "" && (!controller.coordinator.Status().Ready || tunnel.AllProxies()["WORK"] != nil) {
			t.Fatal("work readiness or private adapter visibility is wrong")
		}
		deadline := time.Now().Add(2 * time.Second)
		for {
			response, err := http.Get("http://" + controllerAddress + "/version")
			if err == nil {
				response.Body.Close()
				if response.StatusCode != http.StatusOK {
					t.Fatalf("controller HTTP %d", response.StatusCode)
				}
				break
			}
			if time.Now().After(deadline) {
				t.Fatalf("controller did not reopen: %v", err)
			}
			time.Sleep(10 * time.Millisecond)
		}
		if name != "" {
			request, err := http.NewRequest(http.MethodPatch, "http://"+controllerAddress+"/configs", strings.NewReader(`{"mode":"direct"}`))
			if err != nil {
				t.Fatal(err)
			}
			response, err := http.DefaultClient.Do(request)
			if err != nil {
				t.Fatal(err)
			}
			response.Body.Close()
			if response.StatusCode != http.StatusConflict {
				t.Fatalf("REST bypassed native work configuration ownership: HTTP %d", response.StatusCode)
			}
		}
		receiver := name
		if receiver == "" {
			receiver = "personal"
		}
		question := new(D.Msg)
		question.SetQuestion(token(receiver)+".work.test.", D.TypeA)
		answer, _, err := (&D.Client{Timeout: time.Second * 3}).Exchange(question, dnsAddress)
		if err != nil || answer == nil || len(answer.Answer) != 1 {
			t.Fatalf("rebuilt DNS server: %v %v", answer, err)
		}
		expectedIP := "198.18.0.1"
		if name == "" {
			expectedIP = "192.0.2.14"
		}
		if ip := answer.Answer[0].(*D.A).A.String(); ip != expectedIP {
			t.Fatalf("wrong DNS generation: %s", ip)
		}
		if helperAddress != "" {
			for _, network := range []string{"udp", "tcp"} {
				for _, address := range []string{"192.0.2.14:53", "[2001:db8:3::2]:53", "[fe80::53%link3]:53"} {
					for _, device := range []string{"", "link3"} {
						dialer := net.Dialer{Timeout: time.Second * 5}
						if device != "" {
							dialer.Control = func(_, _ string, raw syscall.RawConn) error {
								var optionErr error
								if err := raw.Control(func(fd uintptr) {
									optionErr = syscall.SetsockoptString(int(fd), syscall.SOL_SOCKET, syscall.SO_BINDTODEVICE, device)
								}); err != nil {
									return err
								}
								return optionErr
							}
						}
						connection, err := dialer.DialContext(t.Context(), network, address)
						if err != nil {
							t.Fatalf("system %s DNS %s device %s: %v", network, address, device, err)
						}
						conn := &D.Conn{Conn: connection}
						for _, suffix := range []string{"personal.test", "work.test", "personal.test"} {
							expected, expectedAddress := receiver, expectedIP
							if suffix == "personal.test" {
								expected, expectedAddress = "personal", "192.0.2.14"
							}
							question := new(D.Msg)
							question.SetQuestion(token(expected)+"."+suffix+".", D.TypeA)
							answer, _, err := (&D.Client{Net: network, Timeout: time.Second * 5}).ExchangeWithConnContext(t.Context(), question, conn)
							if err != nil || answer == nil || len(answer.Answer) != 1 {
								connection.Close()
								t.Fatalf("system %s DNS %s device %s generation %s suffix %s: %v %v", network, address, device, receiver, suffix, answer, err)
							}
							if ip := answer.Answer[0].(*D.A).A.String(); ip != expectedAddress {
								connection.Close()
								t.Fatalf("system %s DNS %s wrong generation: %s", network, address, ip)
							}
						}
						connection.Close()
					}
				}
			}
		}

		connection, err := net.DialTimeout("tcp", "198.18.0.1:18080", time.Second*5)
		if err != nil {
			t.Fatal(err)
		}
		connection.SetDeadline(time.Now().Add(time.Second * 5))
		id := token(receiver)
		_, writeErr := io.WriteString(connection, id+"\n")
		reply := make([]byte, len(id)+1)
		_, readErr := io.ReadFull(connection, reply)
		connection.Close()
		if writeErr != nil || readErr != nil || string(reply) != id+"\n" {
			t.Fatalf("%s actual TUN traffic: %q %v %v", receiver, reply, writeErr, readErr)
		}
		if stale != nil {
			if connection, err := stale.DialContext(t.Context(), "tcp", "192.0.2.14:3128"); !errors.Is(err, workpolicy.ErrStale) {
				if connection != nil {
					connection.Close()
				}
				t.Fatalf("stale native consumer: %v", err)
			}
		}
		stale, current = newCoreNetwork(), next
	}
	for _, name := range []string{"A", "B", "personal"} {
		file, err := os.Open(filepath.Join(directory, name+".jsonl"))
		if err != nil {
			t.Fatal(err)
		}
		scanner := bufio.NewScanner(file)
		for scanner.Scan() {
			var event struct{ ID, Receiver string }
			if err := json.Unmarshal(scanner.Bytes(), &event); err != nil {
				t.Fatal(err)
			}
			if receiver, ours := expected[event.ID]; ours {
				if receiver != name || event.Receiver != name {
					t.Fatalf("native probe %s reached %s, expected %s", event.ID, name, receiver)
				}
				expected[event.ID] = ""
			}
		}
		file.Close()
		if err := scanner.Err(); err != nil {
			t.Fatal(err)
		}
	}
	for id, missing := range expected {
		if missing != "" {
			t.Fatalf("native probe %s missing at %s", id, missing)
		}
	}
	if len(authority.saved) != 3 {
		t.Fatal("native transitions did not save application intent")
	}
	if len(interruptions.seen) != 9 {
		t.Fatalf("native phase interruptions: %d", len(interruptions.seen))
	}
}

var errWorkLabInterrupted = errors.New("lab interrupted an applied work phase")

type interruptedWorkHost struct {
	workpolicy.Host
	seen     map[string]bool
	phase    string
	failRead bool
}

func (h *interruptedWorkHost) interrupt(status *workpolicy.HostStatus) bool {
	if status == nil || status.Journal == nil {
		return false
	}
	phase := status.Journal.Phase
	if phase != "armed" && phase != "final" && phase != "open" {
		return false
	}
	key := fmt.Sprintf("%d/%s", status.Journal.Generation, phase)
	if h.seen[key] {
		return false
	}
	h.seen[key], h.phase = true, phase
	return true
}

func (h *interruptedWorkHost) Get(ctx context.Context) (*workpolicy.HostStatus, error) {
	if h.failRead {
		h.failRead = false
		return nil, errWorkLabInterrupted
	}
	status, err := h.Host.Get(ctx)
	if err == nil && h.interrupt(status) {
		return nil, errWorkLabInterrupted
	}
	return status, err
}

func (h *interruptedWorkHost) Put(ctx context.Context, command workpolicy.HostCommand) (*workpolicy.HostStatus, error) {
	status, err := h.Host.Put(ctx, command)
	if err == nil && h.interrupt(status) {
		h.failRead = true
		return nil, errWorkLabInterrupted
	}
	return status, err
}
