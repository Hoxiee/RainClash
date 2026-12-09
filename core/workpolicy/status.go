package workpolicy

import "slices"

type Status struct {
	Generation uint64         `json:"generation"`
	Coverage   PublicCoverage `json:"coverage"`
	Pending    PublicCoverage `json:"pending"`
	Blocked    bool           `json:"blocked"`
	Exit       string         `json:"exit"`
	Ready      bool           `json:"ready"`
	Reason     string         `json:"reason,omitempty"`
}

func publicCoverage(coverage *Coverage) PublicCoverage {
	result := PublicCoverage{Addresses: []string{}, Suffixes: []string{}}
	if coverage == nil {
		return result
	}
	for _, prefix := range coverage.ips.Prefixes() {
		result.Addresses = append(result.Addresses, prefix.String())
	}
	for suffix := range coverage.suffixes {
		result.Suffixes = append(result.Suffixes, suffix)
	}
	slices.Sort(result.Suffixes)
	return result
}

func (b *Barrier) Status() Status {
	b.mu.Lock()
	defer b.mu.Unlock()
	exit := "disabled"
	if b.active != nil || b.next != nil {
		exit = "unavailable"
	}
	if b.exit != nil {
		exit = "staged"
		if !b.closed {
			exit = "open"
		}
	}
	return Status{Generation: b.generation, Coverage: publicCoverage(b.active), Pending: publicCoverage(b.next), Blocked: b.closed, Exit: exit}
}

func (c *Coordinator) Status() Status {
	c.mu.Lock()
	defer c.mu.Unlock()
	result := c.barrier.Status()
	result.Ready = c.ready
	if result.Blocked {
		result.Reason = "generation_closed"
	} else if result.Exit == "open" && !result.Ready {
		result.Reason = "work_probe_unconfirmed"
	}
	return result
}
