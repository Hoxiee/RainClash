package core

import (
	"testing"

	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

type fakeUsageTracker struct {
	statistic.Tracker
	id   string
	info *statistic.TrackerInfo
}

func (f *fakeUsageTracker) ID() string { return f.id }

func (f *fakeUsageTracker) Info() *statistic.TrackerInfo { return f.info }

func newUsageTracker(id, process string, chain C.Chain) *fakeUsageTracker {
	info := &statistic.TrackerInfo{
		Metadata: &C.Metadata{
			Process:   process,
			Host:      "example.com",
			RemoteDst: "93.184.216.34",
		},
		Chain: chain,
	}
	return &fakeUsageTracker{id: id, info: info}
}

func TestUsageTarget(t *testing.T) {
	tests := []struct {
		name   string
		chain  C.Chain
		node   string
		direct bool
	}{
		{name: "no chain", chain: nil, node: "DIRECT", direct: true},
		{name: "direct", chain: C.Chain{"DIRECT"}, node: "DIRECT", direct: true},
		{name: "proxy", chain: C.Chain{"Proxy", "Node"}, node: "Node", direct: false},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			tracker := newUsageTracker("id", "app", test.chain)
			node, direct := usageTarget(tracker.info)
			if node != test.node || direct != test.direct {
				t.Fatalf("usageTarget = %q, %v; want %q, %v", node, direct, test.node, test.direct)
			}
		})
	}
}

func TestUsageEntry(t *testing.T) {
	tracker := newUsageTracker("id", "com.example.app", C.Chain{"Proxy", "Node"})
	entry := usageEntryOf(123, tracker.info, 10, 20)
	if entry.Slot != 123 || entry.App != "com.example.app" ||
		entry.Domain != "example.com" || entry.Host != "93.184.216.34" ||
		entry.Node != "Node" || entry.Direct || entry.Up != 10 || entry.Down != 20 {
		t.Fatalf("unexpected entry: %+v", entry)
	}
}

func TestUsageBatchComesAgainUntilAcked(t *testing.T) {
	w := &usageWatch{
		recording: true,
		active:    map[string]*usageTracked{},
		pending:   map[usageKey]usageBytes{},
		stop:      make(chan struct{}),
	}
	w.pending[usageKey{slot: 1, app: "app"}] = usageBytes{up: 3, down: 4}
	first := w.take()
	if first.Id == 0 || len(first.Entries) != 1 {
		t.Fatalf("unexpected batch: %+v", first)
	}
	if first.Entries[0].Up != 3 || first.Entries[0].Down != 4 {
		t.Fatalf("unexpected entry: %+v", first.Entries[0])
	}
	second := w.take()
	if second.Id != first.Id || len(second.Entries) != 1 {
		t.Fatalf("a taken batch must come again: %+v", second)
	}
	if !w.ack(first.Id) {
		t.Fatal("ack did not match the taken batch")
	}
	if empty := w.take(); empty.Id != 0 || len(empty.Entries) != 0 {
		t.Fatalf("expected an empty batch after ack: %+v", empty)
	}
}

func TestUsageCollectAddsDeltas(t *testing.T) {
	tracker := newUsageTracker("id", "app", C.Chain{"Proxy", "Node"})
	tracker.info.UploadTotal.Store(10)
	tracker.info.DownloadTotal.Store(20)
	w := &usageWatch{
		recording: true,
		active: map[string]*usageTracked{
			"id": {tracker: tracker, fresh: true},
		},
		pending: map[usageKey]usageBytes{},
		stop:    make(chan struct{}),
	}
	w.collect()
	if len(w.pending) != 1 {
		t.Fatalf("expected one pending entry, got %d", len(w.pending))
	}
	for key, bytes := range w.pending {
		if key.app != "app" || key.node != "Node" || bytes.up != 10 || bytes.down != 20 {
			t.Fatalf("unexpected pending entry: %+v %+v", key, bytes)
		}
	}
	tracker.info.UploadTotal.Store(15)
	tracker.info.DownloadTotal.Store(30)
	tracked := w.active["id"]
	tracked.fresh = true
	w.collect()
	for key, bytes := range w.pending {
		if key.app != "app" || key.node != "Node" || bytes.up != 15 || bytes.down != 30 {
			t.Fatalf("unexpected merged entry: %+v %+v", key, bytes)
		}
	}
}
