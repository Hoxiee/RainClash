package sitelock

import "testing"

func TestWorkCompatibilityIdentifiesEnabledIPException(t *testing.T) {
	for _, except := range []string{"IP-CIDR,192.0.2.0/24", "IP-CIDR6,2001:db8::/32", "SRC-IP-CIDR,192.0.2.1/32", "AND,((NETWORK,TCP),(IP-CIDR,192.0.2.0/24))"} {
		t.Run(except, func(t *testing.T) {
			lock := Lock{ID: "binding", Name: "Personal binding", Enabled: true, Match: []string{"DOMAIN-SUFFIX,example.test"}, Except: []string{except}, Exits: []Exit{{Type: "group", Name: "personal"}}}
			set, problems := Compile([]Lock{lock})
			if len(problems) != 0 {
				t.Fatal(problems)
			}
			if got := set.WorkCompatibility(); len(got) != 1 || got[0].ID != lock.ID || got[0].Field != "except.0" {
				t.Fatalf("missing concrete binding: %+v", got)
			}
			lock.Enabled = false
			set, _ = Compile([]Lock{lock})
			if got := set.WorkCompatibility(); len(got) != 0 {
				t.Fatalf("disabled exception: %+v", got)
			}
		})
	}
}

func TestWorkCompatibilityKeepsPortableNameExceptionsAndCorePatterns(t *testing.T) {
	set, problems := Compile([]Lock{{ID: "names", Enabled: true,
		Match:  []string{"DOMAIN-KEYWORD,project", "DOMAIN-REGEX,^internal[0-9]+\\.test$"},
		Except: []string{"DOMAIN,public.project.test", "DOMAIN-SUFFIX,public.test"},
		Exits:  []Exit{{Type: "group", Name: "personal"}},
	}})
	if len(problems) != 0 {
		t.Fatal(problems)
	}
	if got := set.WorkCompatibility(); len(got) != 0 {
		t.Fatalf("names were rejected: %+v", got)
	}
}
