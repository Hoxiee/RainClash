// Package workpolicy controls admission and revocation of desktop work traffic.
package workpolicy

import (
	"fmt"
	"maps"
	"net/netip"
	"strings"

	"go4.org/netipx"
	"golang.org/x/net/idna"
)

type Destination struct {
	IP           netip.Addr
	Host         string
	SniffHost    string
	OriginalIP   netip.Addr
	OriginalHost string
}

// Coverage is immutable after construction.
type Coverage struct {
	ips          *netipx.IPSet
	suffixes     map[string]struct{}
	hasAddresses bool
}

func NewCoverage(prefixes []netip.Prefix, suffixes []string) (*Coverage, error) {
	var builder netipx.IPSetBuilder
	for _, prefix := range prefixes {
		if !prefix.IsValid() || prefix.Addr().Is4In6() {
			return nil, fmt.Errorf("invalid work prefix %s", prefix)
		}
		builder.AddPrefix(prefix.Masked())
	}
	ips, err := builder.IPSet()
	if err != nil {
		return nil, err
	}
	names := make(map[string]struct{}, len(suffixes))
	for _, suffix := range suffixes {
		name, err := idna.Lookup.ToASCII(strings.TrimSuffix(suffix, "."))
		name = strings.ToLower(name)
		if err != nil || name == "" || len(name) > 253 {
			return nil, fmt.Errorf("invalid work DNS suffix %q", suffix)
		}
		for _, label := range strings.Split(name, ".") {
			if len(label) == 0 || len(label) > 63 {
				return nil, fmt.Errorf("invalid work DNS suffix %q", suffix)
			}
		}
		names[name] = struct{}{}
	}
	return &Coverage{ips: ips, suffixes: names, hasAddresses: len(prefixes) != 0}, nil
}

func (c *Coverage) contains(dst Destination) bool {
	return c != nil && (c.ips.Contains(dst.IP.Unmap()) || c.ips.Contains(dst.OriginalIP.Unmap()) ||
		c.containsName(dst.Host) || c.containsName(dst.SniffHost) || c.containsName(dst.OriginalHost))
}

func (c *Coverage) containsName(name string) bool {
	if name == "" || len(c.suffixes) == 0 {
		return false
	}
	ascii, err := idna.Lookup.ToASCII(strings.TrimSuffix(name, "."))
	if err == nil {
		name = ascii
	}
	name = strings.ToLower(strings.TrimSuffix(name, "."))
	for name != "" {
		if _, ok := c.suffixes[name]; ok {
			return true
		}
		_, name, _ = strings.Cut(name, ".")
	}
	return false
}

func (c *Coverage) equal(other *Coverage) bool {
	return c == other || c != nil && other != nil &&
		c.ips.Equal(other.ips) && maps.Equal(c.suffixes, other.suffixes)
}

func unionCoverage(a, b *Coverage) (*Coverage, error) {
	if a == nil {
		return b, nil
	}
	if b == nil {
		return a, nil
	}
	var builder netipx.IPSetBuilder
	builder.AddSet(a.ips)
	builder.AddSet(b.ips)
	ips, err := builder.IPSet()
	if err != nil {
		return nil, err
	}
	names := maps.Clone(a.suffixes)
	maps.Copy(names, b.suffixes)
	return &Coverage{ips: ips, suffixes: names, hasAddresses: a.hasAddresses || b.hasAddresses}, nil
}
