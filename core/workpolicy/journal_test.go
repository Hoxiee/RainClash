package workpolicy

import (
	"encoding/json"
	"net/netip"
	"strings"
	"testing"
)

const journalFixture = `{"generation":7,"tun":"RainClash","interfaceId":9,"resolver":"198.19.0.2","a":{"addresses":["192.0.2.0/24"],"suffixes":["a.work.test"]},"b":{"addresses":["2001:db8::/64"],"suffixes":["b.work.test"]},"peerDigest":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","phase":"armed","digest":"6c419242f5bb7f27edca5abfb6669d22ac6ec1d90a9f8f06e36ecdcffea08715"}`

func TestHostJournalContractAndRestoredCoverage(t *testing.T) {
	for _, phase := range []string{"prepared", "covering", "covered", "armed", "committing", "final", "open"} {
		t.Run(phase, func(t *testing.T) {
			wire := `{"journal":` + strings.Replace(journalFixture, `"armed"`, `"`+phase+`"`, 1) + `,"address":true,"dns":true,"persisted":true}`
			status, err := DecodeHostStatus([]byte(wire))
			if err != nil {
				t.Fatal(err)
			}
			var b Barrier
			if err := b.Restore(*status.Journal); err != nil {
				t.Fatal(err)
			}
			old := []Destination{{IP: netip.MustParseAddr("192.0.2.7")}, {Host: "db.a.work.test"}}
			for _, dst := range append(old, Destination{IP: netip.MustParseAddr("2001:db8::1")}, Destination{Host: "db.b.work.test"}) {
				want := Claim{Denied, 7}
				if phase == "open" && (dst == old[0] || dst == old[1]) {
					want = Claim{Route: Outside}
				}
				if got := b.Claim(dst); got != want {
					t.Fatalf("%+v: got %+v, want %+v", dst, got, want)
				}
			}
			if b.Claim(Destination{Host: "personal.test"}).Route != Outside {
				t.Fatal("recovery claimed a personal destination")
			}
			if err := b.Restore(*status.Journal); err != ErrStale {
				t.Fatalf("second restore: %v", err)
			}
		})
	}
}

func TestHostJournalRejectsUntrustedState(t *testing.T) {
	good := `{"journal":` + journalFixture + `,"address":false,"dns":false,"persisted":true}`
	for name, wire := range map[string]string{
		"missing journal":    `{"persisted":true}`,
		"not durable":        strings.Replace(good, `"persisted":true`, `"persisted":false`, 1),
		"wrong generation":   strings.Replace(good, `"generation":7`, `"generation":8`, 1),
		"wrong interface":    strings.Replace(good, `"interfaceId":9`, `"interfaceId":10`, 1),
		"wrong resolver":     strings.Replace(good, "198.19.0.2", "198.19.0.3", 1),
		"altered coverage":   strings.Replace(good, "192.0.2.0/24", "192.0.2.0/25", 1),
		"unknown field":      strings.Replace(good, `"address":false`, `"secret":"key","address":false`, 1),
		"trailing response":  good + `{}`,
		"truncated response": good[:len(good)-1],
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := DecodeHostStatus([]byte(wire)); err == nil {
				t.Fatal("accepted invalid Helper status")
			}
		})
	}
	status, err := DecodeHostStatus([]byte(good))
	if err != nil || status.Address || status.DNS {
		t.Fatalf("durable journal must restore denial even with failed live layers: %+v, %v", status, err)
	}
	var j Journal
	if err := json.Unmarshal([]byte(journalFixture), &j); err != nil {
		t.Fatal(err)
	}
	j.Phase = "future"
	if err := new(Barrier).Restore(j); err == nil {
		t.Fatal("unknown phase opened admission")
	}
}
