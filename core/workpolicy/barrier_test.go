package workpolicy

import (
	"context"
	"errors"
	"net/netip"
	"testing"
	"testing/synctest"
)

func coverage(t *testing.T, cidr, suffix string) *Coverage {
	t.Helper()
	c, err := NewCoverage([]netip.Prefix{netip.MustParsePrefix(cidr)}, []string{suffix})
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func stage(t *testing.T, b *Barrier, generation uint64) *WorkExit {
	t.Helper()
	e, err := b.Stage(generation, Peer{
		Endpoint:  netip.MustParseAddrPort("127.0.0.1:51820"),
		Local4:    netip.MustParsePrefix("198.18.0.2/32"),
		Resolver:  netip.MustParseAddrPort("198.18.0.1:53"),
		Allowed:   []netip.Prefix{netip.MustParsePrefix("198.18.0.0/24")},
		PublicKey: [32]byte{9}, PrivateKey: [32]byte{17},
	})
	if err != nil {
		t.Fatal(err)
	}
	return e
}

func begin(t *testing.T, b *Barrier, dst Destination) *Operation {
	t.Helper()
	op, err := b.Begin(t.Context(), dst, b.Claim(dst))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(op.Finish)
	return op
}

func TestSealDrainsUnionAndChecksAdmission(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var barrier Barrier
		a := coverage(t, "192.0.2.0/24", "old.test")
		b := coverage(t, "198.51.100.0/24", "new.test")
		old := Destination{Host: "one.old.test"}
		next := Destination{IP: netip.MustParseAddr("198.51.100.1")}
		outside := Destination{Host: "personal.test"}
		if err := barrier.Seal(1, a); err != nil {
			t.Fatal(err)
		}
		stage(t, &barrier, 1)
		if err := barrier.Open(1); err != nil {
			t.Fatal(err)
		}
		oldSession := begin(t, &barrier, old)
		newPersonal := begin(t, &barrier, next)
		personal := begin(t, &barrier, outside)
		oldClaim, nextClaim := barrier.Claim(old), barrier.Claim(next)
		release := make(chan struct{})
		returned := make(chan error, 1)
		go func() {
			returned <- oldSession.Run(func(ctx context.Context) error {
				<-ctx.Done()
				<-release
				return context.Cause(ctx)
			})
		}()
		synctest.Wait()
		sealed := make(chan error, 1)
		go func() { sealed <- barrier.Seal(2, b) }()
		synctest.Wait()
		for _, dst := range []Destination{old, next} {
			if got := barrier.Claim(dst); got != (Claim{Denied, 2}) {
				t.Fatalf("union claim: %+v", got)
			}
		}
		select {
		case err := <-sealed:
			t.Fatalf("seal returned before write drained: %v", err)
		default:
		}
		unexpected := func(context.Context) error { t.Fatal("revoked effect ran"); return nil }
		if err := newPersonal.Run(unexpected); !errors.Is(err, ErrRefused) {
			t.Fatal(err)
		}
		if err := personal.Run(func(context.Context) error { return nil }); err != nil {
			t.Fatal(err)
		}
		close(release)
		if err := <-returned; !errors.Is(err, ErrRefused) {
			t.Fatalf("old write: %v", err)
		}
		if err := <-sealed; err != nil {
			t.Fatal(err)
		}
		for _, entry := range []struct {
			dst   Destination
			claim Claim
		}{{old, oldClaim}, {next, nextClaim}, {next, barrier.Claim(next)}} {
			if _, err := barrier.Begin(t.Context(), entry.dst, entry.claim); !errors.Is(err, ErrRefused) {
				t.Fatalf("admitted %+v under closed barrier", entry)
			}
		}
		if err := barrier.Seal(2, coverage(t, "198.51.100.0/24", "NEW.test.")); err != nil {
			t.Fatalf("lost seal ACK: %v", err)
		}
		if err := barrier.Seal(2, a); !errors.Is(err, ErrStale) {
			t.Fatal("conflicting replay")
		}
		if err := barrier.Open(1); !errors.Is(err, ErrStale) {
			t.Fatal("stale open")
		}
		if err := barrier.Open(2); !errors.Is(err, ErrRefused) {
			t.Fatal("opened without a staged exit")
		}
		stage(t, &barrier, 2)
		if err := barrier.Open(2); err != nil {
			t.Fatal(err)
		}
		if barrier.Claim(old).Route != Outside || barrier.Claim(next) != (Claim{ViaWorkExit, 2}) {
			t.Fatal("wrong final coverage")
		}
		for _, op := range []*Operation{oldSession, newPersonal} {
			if err := op.Run(unexpected); !errors.Is(err, ErrRefused) {
				t.Fatal(err)
			}
		}
	})
}

func TestConcurrentAdmissionAndSeal(t *testing.T) {
	want := coverage(t, "2001:db8::/32", "work.test")
	dst := Destination{Host: "site.work.test"}
	for range 100 {
		var b Barrier
		expected := b.Claim(dst)
		start := make(chan struct{})
		sealed := make(chan error, 1)
		go func() { <-start; sealed <- b.Seal(1, want) }()
		close(start)
		op, err := b.Begin(t.Context(), dst, expected)
		if sealErr := <-sealed; sealErr != nil {
			t.Fatal(sealErr)
		}
		if err != nil {
			if !errors.Is(err, ErrRefused) {
				t.Fatal(err)
			}
			continue
		}
		if err := op.Run(func(context.Context) error {
			t.Fatal("admission escaped revocation")
			return nil
		}); !errors.Is(err, ErrRefused) {
			t.Fatal(err)
		}
		op.Finish()
	}
}

func TestCoverageUsesLabelsAndBothAddressFamilies(t *testing.T) {
	c, err := NewCoverage([]netip.Prefix{netip.MustParsePrefix("2001:db8:abcd::1/48"),
		netip.MustParsePrefix("192.0.2.0/24")}, []string{"РАБОТА.test."})
	if err != nil {
		t.Fatal(err)
	}
	for _, dst := range []Destination{
		{Host: "работа.TEST."}, {SniffHost: "db.xn--80aac6chp.test"},
		{IP: netip.MustParseAddr("::ffff:192.0.2.77")}, {IP: netip.MustParseAddr("2001:db8:abcd:1::7")},
	} {
		if !c.contains(dst) {
			t.Errorf("missed %+v", dst)
		}
	}
	for _, dst := range []Destination{{Host: "неработа.test"}, {Host: "работа.test.example"},
		{IP: netip.MustParseAddr("2001:db8:abce::1")}, {IP: netip.MustParseAddr("192.0.3.1")}} {
		if c.contains(dst) {
			t.Errorf("unexpected %+v", dst)
		}
	}
}
