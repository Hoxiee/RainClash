// Command mem_bench measures the memory and CPU cost of the Core's mixed
// inbound against a local sink. It runs the same executable as the server, so
// the figures come from the engine process and not from the driver.
package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"runtime/metrics"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/metacubex/mihomo/adapter/inbound"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/hub"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/listener"
	"github.com/metacubex/mihomo/tunnel"
)

const (
	connectModeEcho    = byte(1)
	connectModeIdle    = byte(2)
	connectModeDown    = byte(3)
	connectModeUp      = byte(4)
	idleWorkers        = 64
	rateWorkersDefault = 64
	chunkSize          = 64 << 10
	dialTimeout        = 10 * time.Second
)

type serverStats struct {
	Goroutines int     `json:"goroutines"`
	HeapLive   uint64  `json:"heap_live"`
	HeapObj    uint64  `json:"heap_obj"`
	Stacks     uint64  `json:"stacks"`
	GoMapped   uint64  `json:"go_mapped"`
	RSS        uint64  `json:"rss"`
	CPUUser    float64 `json:"cpu_user"`
	CPUSys     float64 `json:"cpu_sys"`
	HasCPU     bool    `json:"has_cpu"`
}

func (s serverStats) cpu() float64 { return s.CPUUser + s.CPUSys }

var metricNames = []string{
	"/sched/goroutines:goroutines",
	"/gc/heap/live:bytes",
	"/memory/classes/heap/objects:bytes",
	"/memory/classes/heap/stacks:bytes",
	"/memory/classes/total:bytes",
	"/memory/classes/heap/released:bytes",
}

func readStats(gc bool) serverStats {
	if gc {
		runtime.GC()
		runtime.GC()
	}
	samples := make([]metrics.Sample, len(metricNames))
	for i, name := range metricNames {
		samples[i].Name = name
	}
	metrics.Read(samples)
	value := func(i int) uint64 {
		if samples[i].Value.Kind() == metrics.KindUint64 {
			return samples[i].Value.Uint64()
		}
		return 0
	}
	user, sys, ok := procCPU()
	return serverStats{
		Goroutines: int(value(0)),
		HeapLive:   value(1),
		HeapObj:    value(2),
		Stacks:     value(3),
		GoMapped:   value(4) - value(5),
		RSS:        procRSS(),
		CPUUser:    user,
		CPUSys:     sys,
		HasCPU:     ok,
	}
}

func runServer(configPath, home, statsAddr, mixedAddr string) {
	C.SetHomeDir(home)
	config, err := os.ReadFile(configPath)
	if err != nil {
		fatal("read config: %v", err)
	}
	if err := hub.Parse(config); err != nil {
		fatal("parse config: %v", err)
	}
	_, portText, err := net.SplitHostPort(mixedAddr)
	if err != nil {
		fatal("mixed address: %v", err)
	}
	port, err := strconv.Atoi(portText)
	if err != nil {
		fatal("mixed port: %v", err)
	}
	listener.SetAllowLan(false)
	inbound.SetAllowedIPs([]netip.Prefix{netip.MustParsePrefix("0.0.0.0/0"), netip.MustParsePrefix("::/0")})
	inbound.SetDisAllowedIPs(nil)
	listener.ReCreateMixed(port, tunnel.Tunnel)

	mux := http.NewServeMux()
	mux.HandleFunc("/stats", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(readStats(r.URL.Query().Get("gc") == "1"))
	})
	server := &http.Server{Addr: statsAddr, Handler: mux}
	go func() {
		if err := server.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			fatal("stats server: %v", err)
		}
	}()
	fmt.Println("ready")
	_, _ = io.Copy(io.Discard, os.Stdin)
	_ = server.Close()
	executor.Shutdown()
}

type idlePoint struct {
	Target       int     `json:"target"`
	Reached      int     `json:"reached"`
	OpenSeconds  float64 `json:"open_seconds"`
	RSSKBPerConn float64 `json:"rss_kb_per_conn"`
	HeapKBPerCon float64 `json:"heap_kb_per_conn"`
	StackKBPerC  float64 `json:"stack_kb_per_conn"`
	GoroutinesP  float64 `json:"goroutines_per_conn"`
	Errors       int     `json:"errors"`
}

type throughputPoint struct {
	Phase     string  `json:"phase"`
	MBPerS    float64 `json:"mb_per_s"`
	CPUSPerGB float64 `json:"cpu_s_per_gb"`
	Cores     float64 `json:"cores"`
	RSS       uint64  `json:"rss"`
	Errors    int     `json:"errors"`
}

type ratePoint struct {
	Conns       int     `json:"conns"`
	Seconds     float64 `json:"seconds"`
	ConnsPerS   float64 `json:"conns_per_s"`
	P50MS       float64 `json:"p50_ms"`
	P99MS       float64 `json:"p99_ms"`
	CPUMSPerCon float64 `json:"cpu_ms_per_conn"`
	Cores       float64 `json:"cores"`
	Errors      int     `json:"errors"`
}

type report struct {
	Label      string            `json:"label"`
	Date       string            `json:"date"`
	GoVersion  string            `json:"go_version"`
	CPUs       int               `json:"cpus"`
	IdleLevels []int             `json:"idle_levels"`
	Duration   string            `json:"duration"`
	Base       serverStats       `json:"base"`
	Idle       []idlePoint       `json:"idle"`
	Throughput []throughputPoint `json:"throughput"`
	Rate       *ratePoint        `json:"rate,omitempty"`
	AfterClose serverStats       `json:"after_close"`
	Error      string            `json:"error,omitempty"`
	Seconds    float64           `json:"seconds"`
}

func main() {
	role := flag.String("role", "driver", "driver or server")
	configPath := flag.String("config", "", "server: config file; driver: optional profile to load")
	home := flag.String("home", "", "server: mihomo home directory")
	statsAddr := flag.String("stats", "", "server: stats listen address")
	mixedAddr := flag.String("mixed", "", "server: mixed inbound address")
	idleFlag := flag.String("idle", "1000,5000", "idle connection steps")
	duration := flag.Duration("duration", 8*time.Second, "timed budget for throughput and rate")
	workers := flag.Int("workers", rateWorkersDefault, "connection-rate workers")
	rate := flag.Bool("rate", true, "run the connection-rate phase")
	out := flag.String("out", "", "result directory")
	name := flag.String("name", "", "result name")
	label := flag.String("label", "", "comparison label")
	profileOnly := flag.Bool("profile-only", false, "load the config, read stats and exit")
	flag.Parse()

	if *role == "server" {
		runServer(*configPath, *home, *statsAddr, *mixedAddr)
		return
	}
	if *label == "" {
		*label = filepath.Base(os.Args[0])
	}
	levels, err := parseLevels(*idleFlag)
	if err != nil {
		fatal("%v", err)
	}
	start := time.Now()
	rep := report{
		Label:      *label,
		Date:       start.Format("2006-01-02"),
		GoVersion:  runtime.Version(),
		CPUs:       runtime.NumCPU(),
		IdleLevels: levels,
		Duration:   duration.String(),
	}
	if err := run(*configPath, *home, levels, *duration, *workers, *rate, *profileOnly, &rep); err != nil {
		rep.Error = err.Error()
	}
	rep.Seconds = time.Since(start).Seconds()
	writeReport(*out, *name, start, &rep)
	if rep.Error != "" {
		fatal("%s", rep.Error)
	}
}

func parseLevels(value string) ([]int, error) {
	var levels []int
	for _, part := range strings.Split(value, ",") {
		part = strings.TrimSpace(part)
		if part == "" {
			continue
		}
		level, err := strconv.Atoi(part)
		if err != nil || level <= 0 {
			return nil, fmt.Errorf("invalid idle level %q", part)
		}
		levels = append(levels, level)
	}
	if len(levels) == 0 {
		return nil, errors.New("no idle levels")
	}
	return levels, nil
}

func run(configPath, homeDir string, levels []int, duration time.Duration, workers int, runRate, profileOnly bool, rep *report) error {
	work, err := os.MkdirTemp("", "rain-mem-bench-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(work)
	configFile := filepath.Join(work, "config.yaml")
	if configPath == "" {
		if err := os.WriteFile(configFile, []byte(defaultConfig), 0o644); err != nil {
			return err
		}
	} else {
		if _, err := os.Stat(configPath); err != nil {
			return err
		}
		configFile = configPath
	}
	home := homeDir
	if home == "" {
		home = filepath.Join(work, "home")
	}
	if err := os.MkdirAll(home, 0o755); err != nil {
		return err
	}
	mixedPort, err := freePort()
	if err != nil {
		return err
	}
	statsPort, err := freePort()
	if err != nil {
		return err
	}
	mixedAddr := fmt.Sprintf("127.0.0.1:%d", mixedPort)
	statsAddr := fmt.Sprintf("127.0.0.1:%d", statsPort)
	cmd := exec.Command(os.Args[0], "-role", "server", "-config", configFile,
		"-home", home, "-stats", statsAddr, "-mixed", mixedAddr)
	cmd.Env = append(os.Environ(), "DISABLE_LOOPBACK_DETECTOR=1")
	cmd.Stderr = os.Stderr
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return err
	}
	if err := cmd.Start(); err != nil {
		return err
	}
	defer func() {
		_ = stdin.Close()
		_ = cmd.Wait()
	}()
	if err := waitReady(stdout); err != nil {
		return err
	}
	go func() { _, _ = io.Copy(io.Discard, stdout) }()
	statsURL := "http://" + statsAddr + "/stats?gc=1"
	rep.Base = mustStats(statsURL)
	if profileOnly {
		time.Sleep(3 * time.Second)
		rep.Base = mustStats(statsURL)
		return nil
	}

	sink, err := startSink()
	if err != nil {
		return err
	}
	defer sink.Close()
	proxy := mixedAddr
	target := sink.Addr().String()

	// Warm up pools and lazily started goroutines before the baseline.
	for range 8 {
		conn, err := open(proxy, target)
		if err != nil {
			return err
		}
		_ = sendEcho(conn, connectModeEcho)
		_ = conn.Close()
	}
	time.Sleep(time.Second)
	rep.Base = mustStats(statsURL)

	var held []net.Conn
	defer closeAll(held)
	for _, level := range levels {
		start := time.Now()
		conns, errs := openIdle(proxy, target, level)
		openSeconds := time.Since(start).Seconds()
		held = append(held, conns...)
		time.Sleep(2 * time.Second)
		stats := mustStats(statsURL)
		n := float64(len(conns))
		point := idlePoint{
			Target:      level,
			Reached:     len(conns),
			OpenSeconds: openSeconds,
			Errors:      errs,
		}
		if len(conns) > 0 {
			point.RSSKBPerConn = float64(stats.RSS-rep.Base.RSS) / n / 1024
			point.HeapKBPerCon = float64(stats.HeapLive-rep.Base.HeapLive) / n / 1024
			point.StackKBPerC = float64(stats.Stacks-rep.Base.Stacks) / n / 1024
			point.GoroutinesP = float64(stats.Goroutines-rep.Base.Goroutines) / n
		}
		rep.Idle = append(rep.Idle, point)
		fmt.Printf("idle %6d/%-6d  %.2fs  %6.1f KB/conn rss  %5.1f heap  %5.1f stack  %.2f goroutines  errors %d\n",
			len(conns), level, openSeconds, point.RSSKBPerConn, point.HeapKBPerCon, point.StackKBPerC, point.GoroutinesP, point.Errors)
	}
	closeAll(held)
	held = nil
	time.Sleep(time.Second)
	rep.AfterClose = mustStats(statsURL)

	phases := []struct {
		name      string
		streams   int
		direction string
		budget    time.Duration
	}{
		{"down-1", 1, "down", duration * 25 / 100},
		{"down-16", 16, "down", duration * 25 / 100},
		{"up-16", 16, "up", duration * 20 / 100},
	}
	for _, phase := range phases {
		before := mustStats(statsURL)
		bytes, errs := throughput(proxy, target, phase.streams, phase.direction, phase.budget)
		after := mustStats(statsURL)
		seconds := phase.budget.Seconds()
		point := throughputPoint{
			Phase:  phase.name,
			MBPerS: float64(bytes) / seconds / 1e6,
			RSS:    after.RSS,
			Errors: errs,
		}
		if bytes > 0 {
			point.CPUSPerGB = (after.cpu() - before.cpu()) / (float64(bytes) / 1e9)
		}
		point.Cores = (after.cpu() - before.cpu()) / seconds
		rep.Throughput = append(rep.Throughput, point)
		fmt.Printf("%-8s %8.1f MB/s  cpu %.3f s/GB  cores %.2f  errors %d\n",
			phase.name, point.MBPerS, point.CPUSPerGB, point.Cores, point.Errors)
	}
	if runRate {
		before := mustStats(statsURL)
		rate, err := measureRate(proxy, target, workers, duration*30/100)
		if err != nil {
			return err
		}
		after := mustStats(statsURL)
		rate.CPUMSPerCon = (after.cpu() - before.cpu()) * 1000 / float64(max(rate.Conns, 1))
		rate.Cores = (after.cpu() - before.cpu()) / max(rate.Seconds, 1e-9)
		rep.Rate = rate
		fmt.Printf("rate     %8.1f conn/s  p50 %.2f ms  p99 %.2f ms  cpu %.3f ms/conn  errors %d\n",
			rate.ConnsPerS, rate.P50MS, rate.P99MS, rate.CPUMSPerCon, rate.Errors)
	}
	return nil
}

const defaultConfig = `mixed-port: 0
allow-lan: false
mode: rule
log-level: warning
ipv6: false
find-process-mode: off
profile:
  store-selected: false
  store-fake-ip: false
tun:
  enable: false
rules:
  - MATCH,DIRECT
`

func waitReady(stdout io.Reader) error {
	scanner := bufio.NewScanner(stdout)
	done := make(chan error, 1)
	go func() {
		for scanner.Scan() {
			if strings.TrimSpace(scanner.Text()) == "ready" {
				done <- nil
				return
			}
		}
		done <- errors.New("server exited before ready")
	}()
	select {
	case err := <-done:
		return err
	case <-time.After(90 * time.Second):
		return errors.New("server readiness timeout")
	}
}

func freePort() (int, error) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return 0, err
	}
	defer ln.Close()
	return ln.Addr().(*net.TCPAddr).Port, nil
}

func mustStats(url string) serverStats {
	client := http.Client{Timeout: 30 * time.Second}
	resp, err := client.Get(url)
	if err != nil {
		fatal("stats: %v", err)
	}
	defer resp.Body.Close()
	var stats serverStats
	if err := json.NewDecoder(resp.Body).Decode(&stats); err != nil {
		fatal("stats decode: %v", err)
	}
	return stats
}

type sink struct {
	net.Listener
}

func startSink() (*sink, error) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	s := &sink{Listener: ln}
	go s.serve()
	return s, nil
}

func (s *sink) serve() {
	for {
		conn, err := s.Accept()
		if err != nil {
			return
		}
		go serveSinkConn(conn)
	}
}

func serveSinkConn(conn net.Conn) {
	defer conn.Close()
	var mode [1]byte
	if _, err := io.ReadFull(conn, mode[:]); err != nil {
		return
	}
	switch mode[0] {
	case connectModeEcho:
		_, _ = conn.Write(make([]byte, 64))
	case connectModeIdle:
		_, _ = conn.Write(make([]byte, 64))
		_, _ = io.Copy(io.Discard, conn)
	case connectModeDown:
		chunk := make([]byte, chunkSize)
		for {
			if _, err := conn.Write(chunk); err != nil {
				return
			}
		}
	case connectModeUp:
		_, _ = io.Copy(io.Discard, conn)
	}
}

type bufferedConn struct {
	net.Conn
	reader *bufio.Reader
}

func (c *bufferedConn) Read(p []byte) (int, error) { return c.reader.Read(p) }

func open(proxyAddr, target string) (net.Conn, error) {
	conn, err := net.DialTimeout("tcp", proxyAddr, dialTimeout)
	if err != nil {
		return nil, err
	}
	if _, err := fmt.Fprintf(conn, "CONNECT %s HTTP/1.1\r\nHost: %s\r\n\r\n", target, target); err != nil {
		_ = conn.Close()
		return nil, err
	}
	reader := bufio.NewReader(conn)
	req := &http.Request{Method: http.MethodConnect}
	resp, err := http.ReadResponse(reader, req)
	if err != nil {
		_ = conn.Close()
		return nil, err
	}
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		_ = conn.Close()
		return nil, fmt.Errorf("CONNECT: %s", resp.Status)
	}
	return &bufferedConn{Conn: conn, reader: reader}, nil
}

func sendEcho(conn net.Conn, mode byte) error {
	if _, err := conn.Write([]byte{mode}); err != nil {
		return err
	}
	answer := make([]byte, 64)
	_, err := io.ReadFull(conn, answer)
	return err
}

func openIdle(proxyAddr, target string, count int) ([]net.Conn, int) {
	conns := make([]net.Conn, 0, count)
	var mu sync.Mutex
	var errs atomic.Int64
	var wg sync.WaitGroup
	jobs := make(chan int)
	for range idleWorkers {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for range jobs {
				conn, err := open(proxyAddr, target)
				if err != nil {
					errs.Add(1)
					continue
				}
				if err := sendEcho(conn, connectModeIdle); err != nil {
					_ = conn.Close()
					errs.Add(1)
					continue
				}
				mu.Lock()
				conns = append(conns, conn)
				mu.Unlock()
			}
		}()
	}
	for i := range count {
		jobs <- i
	}
	close(jobs)
	wg.Wait()
	return conns, int(errs.Load())
}

func closeAll(conns []net.Conn) {
	for _, conn := range conns {
		_ = conn.Close()
	}
}

func throughput(proxyAddr, target string, streams int, direction string, budget time.Duration) (int64, int) {
	var total atomic.Int64
	var errs atomic.Int64
	var wg sync.WaitGroup
	deadline := time.Now().Add(budget)
	for range streams {
		wg.Add(1)
		go func() {
			defer wg.Done()
			conn, err := open(proxyAddr, target)
			if err != nil {
				errs.Add(1)
				return
			}
			defer conn.Close()
			mode := connectModeDown
			if direction == "up" {
				mode = connectModeUp
			}
			if _, err := conn.Write([]byte{mode}); err != nil {
				errs.Add(1)
				return
			}
			buffer := make([]byte, chunkSize)
			for time.Now().Before(deadline) {
				if direction == "down" {
					n, err := conn.Read(buffer)
					total.Add(int64(n))
					if err != nil {
						if !errors.Is(err, io.EOF) {
							errs.Add(1)
						}
						return
					}
				} else {
					n, err := conn.Write(buffer)
					total.Add(int64(n))
					if err != nil {
						errs.Add(1)
						return
					}
				}
			}
		}()
	}
	wg.Wait()
	return total.Load(), int(errs.Load())
}

func measureRate(proxyAddr, target string, workers int, budget time.Duration) (*ratePoint, error) {
	var conns atomic.Int64
	var errs atomic.Int64
	var latencies []float64
	var mu sync.Mutex
	var wg sync.WaitGroup
	deadline := time.Now().Add(budget)
	for range workers {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for time.Now().Before(deadline) {
				start := time.Now()
				conn, err := open(proxyAddr, target)
				if err != nil {
					errs.Add(1)
					continue
				}
				if err := sendEcho(conn, connectModeEcho); err != nil {
					errs.Add(1)
					_ = conn.Close()
					continue
				}
				latency := time.Since(start).Seconds() * 1000
				_ = conn.Close()
				conns.Add(1)
				mu.Lock()
				latencies = append(latencies, latency)
				mu.Unlock()
			}
		}()
	}
	wg.Wait()
	sort.Float64s(latencies)
	percentile := func(p float64) float64 {
		if len(latencies) == 0 {
			return 0
		}
		index := int(float64(len(latencies)-1) * p)
		return latencies[index]
	}
	seconds := budget.Seconds()
	return &ratePoint{
		Conns:     int(conns.Load()),
		Seconds:   seconds,
		ConnsPerS: float64(conns.Load()) / seconds,
		P50MS:     percentile(0.50),
		P99MS:     percentile(0.99),
		Errors:    int(errs.Load()),
	}, nil
}

func writeReport(dir, name string, start time.Time, rep *report) {
	if dir == "" {
		dir = "."
	}
	if name == "" {
		name = start.Format("2006-01-02") + "-" + sanitize(rep.Label)
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		fatal("result directory: %v", err)
	}
	jsonPath := filepath.Join(dir, name+".json")
	data, err := json.MarshalIndent(rep, "", "  ")
	if err != nil {
		fatal("json: %v", err)
	}
	if err := os.WriteFile(jsonPath, data, 0o644); err != nil {
		fatal("write json: %v", err)
	}
	md := renderMarkdown(rep)
	if err := os.WriteFile(filepath.Join(dir, name+".md"), []byte(md), 0o644); err != nil {
		fatal("write markdown: %v", err)
	}
	fmt.Printf("results: %s\n", jsonPath)
}

func renderMarkdown(rep *report) string {
	var b strings.Builder
	fmt.Fprintf(&b, "# mem_bench: %s\n\n", rep.Label)
	fmt.Fprintf(&b, "- %s, %s, %d CPUs, duration %s, idle %v\n", rep.Date, rep.GoVersion, rep.CPUs, rep.Duration, rep.IdleLevels)
	if rep.Error != "" {
		fmt.Fprintf(&b, "- error: %s\n", rep.Error)
	}
	b.WriteString("\n## Idle\n\n| Conns | Reached | Open s | RSS KB/conn | Heap KB/conn | Stack KB/conn | Goroutines/conn | Errors |\n")
	b.WriteString("|---:|---:|---:|---:|---:|---:|---:|---:|\n")
	for _, p := range rep.Idle {
		fmt.Fprintf(&b, "| %d | %d | %.2f | %.1f | %.1f | %.1f | %.2f | %d |\n",
			p.Target, p.Reached, p.OpenSeconds, p.RSSKBPerConn, p.HeapKBPerCon, p.StackKBPerC, p.GoroutinesP, p.Errors)
	}
	b.WriteString("\n## Throughput\n\n| Phase | MB/s | CPU s/GB | Cores | Server RSS | Errors |\n")
	b.WriteString("|---|---:|---:|---:|---:|---:|\n")
	for _, p := range rep.Throughput {
		fmt.Fprintf(&b, "| %s | %.1f | %.3f | %.2f | %.1f MB | %d |\n",
			p.Phase, p.MBPerS, p.CPUSPerGB, p.Cores, float64(p.RSS)/1024/1024, p.Errors)
	}
	if rep.Rate != nil {
		b.WriteString("\n## Connection rate\n\n| Conn/s | p50 ms | p99 ms | CPU ms/conn | Cores | Errors |\n")
		b.WriteString("|---:|---:|---:|---:|---:|---:|\n")
		fmt.Fprintf(&b, "| %.1f | %.2f | %.2f | %.3f | %.2f | %d |\n",
			rep.Rate.ConnsPerS, rep.Rate.P50MS, rep.Rate.P99MS, rep.Rate.CPUMSPerCon, rep.Rate.Cores, rep.Rate.Errors)
	}
	fmt.Fprintf(&b, "\nClosed: goroutines %d, live heap %.1f MB\n",
		rep.AfterClose.Goroutines, float64(rep.AfterClose.HeapLive)/1024/1024)
	return b.String()
}

func sanitize(value string) string {
	var b strings.Builder
	for _, r := range value {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '_' || r == '.' {
			b.WriteRune(r)
		} else {
			b.WriteByte('-')
		}
	}
	return b.String()
}

func fatal(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "mem_bench: "+format+"\n", args...)
	os.Exit(1)
}
