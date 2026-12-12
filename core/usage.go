package core

import (
	"path/filepath"
	"sort"
	"sync"
	"time"

	"github.com/metacubex/mihomo/tunnel/statistic"
)

// The recorder samples the Core's per-connection counters and groups them by
// the quarter hour the traffic moved in, so a batch survives the host being
// closed and the page can rebuild days, apps, domains and nodes from it.
const (
	usageSlotDuration = 15 * time.Minute
	usageTick         = time.Second
	usageMaxEntries   = 100000
)

type UsageEntry struct {
	Slot   int64  `json:"slot"`
	App    string `json:"app"`
	Domain string `json:"domain"`
	Host   string `json:"host"`
	Node   string `json:"node"`
	Direct bool   `json:"direct"`
	Up     int64  `json:"up"`
	Down   int64  `json:"down"`
}

type UsageBatch struct {
	Id      uint64       `json:"id"`
	Entries []UsageEntry `json:"entries"`
}

type usageKey struct {
	slot   int64
	app    string
	domain string
	host   string
	node   string
	direct bool
}

type usageBytes struct {
	up   int64
	down int64
}

type usageTracked struct {
	tracker  statistic.Tracker
	lastUp   int64
	lastDown int64
	// The tracker is announced before the manager stores it, so one missing
	// on its first tick may still be opening.
	fresh bool
}

type usageWatch struct {
	mu        sync.Mutex
	recording bool
	active    map[string]*usageTracked
	pending   map[usageKey]usageBytes
	taken     *UsageBatch
	nextId    uint64
	stop      chan struct{}
	dropped   bool
}

var currentUsage = usageWatch{
	active:  map[string]*usageTracked{},
	pending: map[usageKey]usageBytes{},
}

func usageSlotOf(t time.Time) int64 {
	return t.UTC().Truncate(usageSlotDuration).UnixMilli()
}

// The leaf of a chain is the proxy that carried the connection; a direct
// connection has no proxy or names DIRECT itself.
func usageTarget(info *statistic.TrackerInfo) (string, bool) {
	if info.Metadata.SpecialProxy == "DIRECT" {
		return "DIRECT", true
	}
	chain := info.Chain
	if len(chain) == 0 {
		return "DIRECT", true
	}
	node := chain[len(chain)-1]
	return node, node == "DIRECT"
}

func usageApp(info *statistic.TrackerInfo) string {
	if app := info.Metadata.Process; app != "" {
		return app
	}
	if path := info.Metadata.ProcessPath; path != "" {
		return filepath.Base(path)
	}
	return ""
}

func usageDomain(info *statistic.TrackerInfo) string {
	if host := info.Metadata.Host; host != "" {
		return host
	}
	return info.Metadata.SniffHost
}

func usageHost(info *statistic.TrackerInfo) string {
	if host := info.Metadata.RemoteDst; host != "" {
		return host
	}
	if ip := info.Metadata.DstIP; ip.IsValid() {
		return ip.String()
	}
	return ""
}

func usageEntryOf(slot int64, info *statistic.TrackerInfo, up, down int64) UsageEntry {
	node, direct := usageTarget(info)
	return UsageEntry{
		Slot:   slot,
		App:    usageApp(info),
		Domain: usageDomain(info),
		Host:   usageHost(info),
		Node:   node,
		Direct: direct,
		Up:     up,
		Down:   down,
	}
}

func (w *usageWatch) add(tracker statistic.Tracker) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if !w.recording {
		return
	}
	id := tracker.ID()
	if _, exists := w.active[id]; exists {
		return
	}
	info := tracker.Info()
	w.active[id] = &usageTracked{
		tracker:  tracker,
		lastUp:   info.UploadTotal.Load(),
		lastDown: info.DownloadTotal.Load(),
		fresh:    true,
	}
}

// start records every connection from now on; connections already open count
// from their totals when recording begins.
func (w *usageWatch) start() {
	w.mu.Lock()
	if w.recording {
		w.mu.Unlock()
		return
	}
	w.recording = true
	w.dropped = false
	stop := make(chan struct{})
	w.stop = stop
	w.mu.Unlock()

	statistic.DefaultManager.Range(func(tracker statistic.Tracker) bool {
		info := tracker.Info()
		w.mu.Lock()
		if w.recording {
			if _, exists := w.active[tracker.ID()]; !exists {
				w.active[tracker.ID()] = &usageTracked{
					tracker:  tracker,
					lastUp:   info.UploadTotal.Load(),
					lastDown: info.DownloadTotal.Load(),
					fresh:    true,
				}
			}
		}
		w.mu.Unlock()
		return true
	})

	safeGo("usageWatch", func() { w.run(stop) })
}

func (w *usageWatch) run(stop <-chan struct{}) {
	ticker := time.NewTicker(usageTick)
	defer ticker.Stop()
	for {
		select {
		case <-stop:
			return
		case <-ticker.C:
			w.collect()
		}
	}
}

func (w *usageWatch) stopRecording() {
	w.mu.Lock()
	defer w.mu.Unlock()
	if !w.recording {
		return
	}
	w.recording = false
	if w.stop != nil {
		close(w.stop)
		w.stop = nil
	}
	w.active = map[string]*usageTracked{}
}

func (w *usageWatch) collect() {
	slot := usageSlotOf(time.Now())
	w.mu.Lock()
	defer w.mu.Unlock()
	if !w.recording {
		return
	}
	for id, tracked := range w.active {
		info := tracked.tracker.Info()
		up := info.UploadTotal.Load()
		down := info.DownloadTotal.Load()
		if up < tracked.lastUp || down < tracked.lastDown {
			tracked.lastUp, tracked.lastDown = 0, 0
		}
		addedUp, addedDown := up-tracked.lastUp, down-tracked.lastDown
		if addedUp > 0 || addedDown > 0 {
			w.addLocked(slot, info, addedUp, addedDown)
		}
		tracked.lastUp, tracked.lastDown = up, down
		if tracked.fresh {
			tracked.fresh = false
			continue
		}
		if statistic.DefaultManager.Get(id) == nil {
			delete(w.active, id)
		}
	}
}

func (w *usageWatch) addLocked(slot int64, info *statistic.TrackerInfo, up, down int64) {
	entry := usageEntryOf(slot, info, up, down)
	key := usageKey{
		slot:   entry.Slot,
		app:    entry.App,
		domain: entry.Domain,
		host:   entry.Host,
		node:   entry.Node,
		direct: entry.Direct,
	}
	if bytes, exists := w.pending[key]; exists {
		bytes.up += up
		bytes.down += down
		w.pending[key] = bytes
		return
	}
	if len(w.pending) >= usageMaxEntries {
		if !w.dropped {
			w.dropped = true
			logError("usage recorder dropped traffic after %d entries", usageMaxEntries)
		}
		return
	}
	w.pending[key] = usageBytes{up: up, down: down}
}

// take starts the recorder and returns the oldest unacknowledged batch; a
// batch comes again until acked, and an empty batch has id 0.
func (w *usageWatch) take() UsageBatch {
	w.start()
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.taken != nil {
		return *w.taken
	}
	if len(w.pending) == 0 {
		return UsageBatch{}
	}
	entries := make([]UsageEntry, 0, len(w.pending))
	for key, bytes := range w.pending {
		entries = append(entries, UsageEntry{
			Slot:   key.slot,
			App:    key.app,
			Domain: key.domain,
			Host:   key.host,
			Node:   key.node,
			Direct: key.direct,
			Up:     bytes.up,
			Down:   bytes.down,
		})
	}
	sort.Slice(entries, func(i, j int) bool {
		a, b := entries[i], entries[j]
		if a.Slot != b.Slot {
			return a.Slot < b.Slot
		}
		if a.App != b.App {
			return a.App < b.App
		}
		if a.Domain != b.Domain {
			return a.Domain < b.Domain
		}
		if a.Host != b.Host {
			return a.Host < b.Host
		}
		if a.Node != b.Node {
			return a.Node < b.Node
		}
		return a.Direct && !b.Direct
	})
	w.pending = map[usageKey]usageBytes{}
	w.nextId++
	batch := UsageBatch{Id: w.nextId, Entries: entries}
	w.taken = &batch
	return batch
}

func (w *usageWatch) ack(id uint64) bool {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.taken == nil || w.taken.Id != id {
		return false
	}
	w.taken = nil
	return true
}

func handleTakeUsage() UsageBatch {
	return currentUsage.take()
}

func handleAckUsage(id uint64) bool {
	return currentUsage.ack(id)
}

func handleStopUsage() bool {
	currentUsage.stopRecording()
	return true
}
