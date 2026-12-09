package workpolicy

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/netip"
	"slices"
	"strconv"
)

type PublicCoverage struct {
	Addresses []string `json:"addresses"`
	Suffixes  []string `json:"suffixes"`
}

func (p PublicCoverage) Contains(dst Destination) bool {
	c, err := p.coverage()
	return err == nil && c.contains(dst)
}

func (p PublicCoverage) Union(other PublicCoverage) PublicCoverage {
	addresses := append(slices.Clone(p.Addresses), other.Addresses...)
	suffixes := append(slices.Clone(p.Suffixes), other.Suffixes...)
	slices.Sort(addresses)
	slices.Sort(suffixes)
	return PublicCoverage{Addresses: slices.Compact(addresses), Suffixes: slices.Compact(suffixes)}
}

func (p PublicCoverage) coverage() (*Coverage, error) {
	if p.Addresses == nil || p.Suffixes == nil {
		return nil, errors.New("missing work coverage")
	}
	if len(p.Addresses)+len(p.Suffixes) == 0 {
		return nil, nil
	}
	prefixes := make([]netip.Prefix, 0, len(p.Addresses))
	for _, value := range p.Addresses {
		prefix, err := netip.ParsePrefix(value)
		if err != nil {
			return nil, err
		}
		prefixes = append(prefixes, prefix)
	}
	return NewCoverage(prefixes, p.Suffixes)
}

type Transition struct {
	Generation  uint64         `json:"generation"`
	Tun         string         `json:"tun"`
	InterfaceID uint64         `json:"interfaceId"`
	Resolver    netip.Addr     `json:"resolver"`
	A           PublicCoverage `json:"a"`
	B           PublicCoverage `json:"b"`
	PeerDigest  string         `json:"peerDigest,omitempty"`
}

type Journal struct {
	Transition
	Phase  string `json:"phase"`
	Digest string `json:"digest"`
}

type HostStatus struct {
	Journal   *Journal `json:"journal"`
	Address   bool     `json:"address"`
	DNS       bool     `json:"dns"`
	Persisted bool     `json:"persisted"`
}

func DecodeHostStatus(data []byte) (*HostStatus, error) {
	return decodeHostStatus(data, false)
}

func decodeHostStatus(data []byte, allowEmpty bool) (*HostStatus, error) {
	var wire struct {
		Journal   json.RawMessage `json:"journal"`
		Address   *bool           `json:"address"`
		DNS       *bool           `json:"dns"`
		Persisted *bool           `json:"persisted"`
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&wire); err != nil {
		return nil, err
	}
	if err := decoder.Decode(new(any)); err != io.EOF {
		return nil, errors.New("unexpected data after work status")
	}
	if len(wire.Journal) == 0 || wire.Address == nil || wire.DNS == nil || wire.Persisted == nil {
		return nil, errors.New("incomplete work status")
	}
	status := HostStatus{Address: *wire.Address, DNS: *wire.DNS, Persisted: *wire.Persisted}
	journalDecoder := json.NewDecoder(bytes.NewReader(wire.Journal))
	journalDecoder.DisallowUnknownFields()
	if err := journalDecoder.Decode(&status.Journal); err != nil {
		return nil, err
	}
	if status.Journal == nil && allowEmpty && !status.Persisted && !status.Address && !status.DNS {
		return &status, nil
	}
	if status.Journal == nil || !status.Persisted {
		return nil, errors.New("missing authoritative work journal")
	}
	j := status.Journal
	if err := j.Transition.validatePeerDigest(); err != nil {
		return nil, err
	}
	if _, err := j.A.coverage(); err != nil {
		return nil, err
	}
	if _, err := j.B.coverage(); err != nil {
		return nil, err
	}
	switch j.Phase {
	case "prepared", "covering", "covered", "armed", "committing", "final", "open":
	default:
		return nil, errors.New("unknown work journal phase")
	}
	encoded, err := json.Marshal(j.Transition)
	if err != nil {
		return nil, err
	}
	sum := sha256.Sum256(encoded)
	if j.Generation == 0 || j.Tun == "" || j.InterfaceID == 0 || !j.Resolver.Is4() || j.Resolver.IsUnspecified() || j.Resolver.IsMulticast() || j.Digest != hex.EncodeToString(sum[:]) {
		return nil, errors.New("invalid work journal identity or digest")
	}
	return &status, nil
}

func (t Transition) validatePeerDigest() error {
	if !t.B.nonempty() && t.PeerDigest == "" {
		return nil
	}
	decoded, err := hex.DecodeString(t.PeerDigest)
	if !t.B.nonempty() || err != nil || len(decoded) != sha256.Size || hex.EncodeToString(decoded) != t.PeerDigest {
		return errors.New("invalid public work peer binding")
	}
	return nil
}

// Restore runs on a fresh Core before RPC dispatch. Even an open journal has no live peer in this process.
func (b *Barrier) Restore(j Journal) error {
	if err := j.Transition.validatePeerDigest(); err != nil {
		return err
	}
	a, err := j.A.coverage()
	if err != nil {
		return err
	}
	next, err := j.B.coverage()
	if err != nil {
		return err
	}
	if a == nil && next == nil {
		return errors.New("empty work transition")
	}
	switch j.Phase {
	case "prepared", "covering", "covered", "armed", "committing", "final":
	case "open":
		a = nil
	default:
		return errors.New("unknown work journal phase")
	}
	b.transition.Lock()
	defer b.transition.Unlock()
	b.mu.Lock()
	defer b.mu.Unlock()
	if j.Generation == 0 || b.generation != 0 || len(b.operations) != 0 {
		return ErrStale
	}
	b.generation, b.active, b.next, b.closed = j.Generation, a, next, true
	b.partition = strconv.FormatUint(j.Generation, 10)
	return nil
}
