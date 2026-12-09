package workpolicy

import (
	"testing"

	"github.com/miekg/dns"
)

func TestWorkDNSAnswersBelongToTheQuestion(t *testing.T) {
	for _, test := range []struct {
		name    string
		kind    uint16
		records []string
		want    string
	}{
		{"direct", dns.TypeA, []string{"db.work.test. 30 IN A 192.0.2.1"}, "192.0.2.1"},
		{"alias", dns.TypeA, []string{"unrelated.test. 30 IN A 203.0.113.1", "target.test. 30 IN A 192.0.2.2", "DB.WORK.TEST. 30 IN CNAME target.test."}, "192.0.2.2"},
		{"unrelated", dns.TypeA, []string{"unrelated.test. 30 IN A 203.0.113.1"}, "invalid IP"},
		{"wrong family", dns.TypeAAAA, []string{"db.work.test. 30 IN A 192.0.2.1"}, "invalid IP"},
		{"ipv6", dns.TypeAAAA, []string{"db.work.test. 30 IN AAAA 2001:db8::1"}, "2001:db8::1"},
		{"mapped ipv6", dns.TypeAAAA, []string{"db.work.test. 30 IN AAAA ::ffff:192.0.2.1"}, "invalid IP"},
		{"wrong class", dns.TypeA, []string{"db.work.test. 30 CH A 192.0.2.1"}, "invalid IP"},
		{"cycle", dns.TypeA, []string{"db.work.test. 30 IN CNAME other.test.", "other.test. 30 IN CNAME db.work.test."}, "invalid IP"},
		{"conflicting alias", dns.TypeA, []string{"db.work.test. 30 IN CNAME other.test.", "db.work.test. 30 IN CNAME second.test.", "second.test. 30 IN A 192.0.2.1"}, "invalid IP"},
		{"alias with address", dns.TypeA, []string{"db.work.test. 30 IN CNAME other.test.", "db.work.test. 30 IN A 192.0.2.1"}, "invalid IP"},
	} {
		t.Run(test.name, func(t *testing.T) {
			query := new(dns.Msg)
			query.SetQuestion("db.work.test.", test.kind)
			reply := new(dns.Msg).SetReply(query)
			for _, text := range test.records {
				record, err := dns.NewRR(text)
				if err != nil {
					t.Fatal(err)
				}
				reply.Answer = append(reply.Answer, record)
			}
			if ip := workAnswerIP(query.Question[0], reply); ip.String() != test.want {
				t.Fatalf("got %s, want %s", ip, test.want)
			}
			reply.Rcode = dns.RcodeNameError
			if workAnswerIP(query.Question[0], reply).IsValid() {
				t.Fatal("failed response supplied an address")
			}
		})
	}
}
