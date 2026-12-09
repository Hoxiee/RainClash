package workpolicy

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"strings"

	"github.com/miekg/dns"
)

func (e *WorkExit) Resolve(ctx context.Context, dst Destination) (netip.Addr, error) {
	b := e.barrier
	b.mu.Lock()
	claim := b.claim(dst)
	var name string
	directIP := dst.IP
	if claim == (Claim{ViaWorkExit, e.generation}) {
		if b.active.containsName(dst.OriginalHost) {
			name = dst.OriginalHost
		} else if b.active.containsName(dst.Host) {
			name = dst.Host
		} else if b.active.containsName(dst.SniffHost) {
			name = dst.SniffHost
		}
		if b.active.ips.Contains(dst.OriginalIP.Unmap()) {
			directIP = dst.OriginalIP
		}
	}
	b.mu.Unlock()
	if claim != (Claim{ViaWorkExit, e.generation}) {
		return netip.Addr{}, ErrRefused
	}
	if name == "" && directIP.IsValid() {
		return directIP.Unmap(), nil
	}
	if name == "" {
		return netip.Addr{}, ErrRefused
	}
	for _, family := range []struct {
		kind uint16
		on   bool
	}{{dns.TypeA, e.ipv4}, {dns.TypeAAAA, e.ipv6}} {
		if !family.on {
			continue
		}
		query := new(dns.Msg)
		query.SetQuestion(dns.Fqdn(name), family.kind)
		var ip netip.Addr
		err := e.Exchange(ctx, query, func(reply *dns.Msg) error {
			ip = workAnswerIP(query.Question[0], reply)
			return nil
		})
		if err != nil {
			return netip.Addr{}, err
		}
		if ip.IsValid() {
			return ip.Unmap(), nil
		}
	}
	return netip.Addr{}, errors.New("work DNS returned no usable address")
}

func workAnswerIP(question dns.Question, reply *dns.Msg) netip.Addr {
	if reply.Rcode != dns.RcodeSuccess {
		return netip.Addr{}
	}
	name := question.Name
	seen := make(map[string]bool)
	for range len(reply.Answer) + 1 {
		key := strings.ToLower(dns.Fqdn(name))
		if seen[key] {
			break
		}
		seen[key] = true
		var target string
		var ip netip.Addr
		for _, record := range reply.Answer {
			header := record.Header()
			if header.Class != question.Qclass || !strings.EqualFold(header.Name, name) {
				continue
			}
			switch record := record.(type) {
			case *dns.CNAME:
				if target != "" && !strings.EqualFold(target, record.Target) {
					return netip.Addr{}
				}
				target = record.Target
			case *dns.A:
				if question.Qtype == dns.TypeA {
					if candidate, ok := netip.AddrFromSlice(record.A); ok && candidate.Unmap().Is4() {
						ip = candidate.Unmap()
					}
				}
			case *dns.AAAA:
				if question.Qtype == dns.TypeAAAA {
					if candidate, ok := netip.AddrFromSlice(record.AAAA); ok && candidate.Is6() && !candidate.Is4In6() {
						ip = candidate
					}
				}
			}
		}
		if target == "" {
			return ip
		}
		if ip.IsValid() {
			return netip.Addr{}
		}
		name = target
	}
	return netip.Addr{}
}

type dnsDatagrams struct{ *session }

func (d dnsDatagrams) ReadFrom(p []byte) (int, net.Addr, error) {
	n, err := d.Read(p)
	return n, d.RemoteAddr(), err
}

func (d dnsDatagrams) WriteTo(p []byte, addr net.Addr) (int, error) {
	if addr == nil || addr.String() != d.RemoteAddr().String() {
		return 0, ErrRefused
	}
	return d.Write(p)
}

func (e *WorkExit) Exchange(ctx context.Context, query *dns.Msg, publish func(*dns.Msg) error) error {
	if query == nil || len(query.Question) != 1 {
		return errors.New("invalid work DNS query")
	}
	return e.exchange(ctx, query, Destination{Host: query.Question[0].Name}, publish)
}

func (e *WorkExit) exchange(ctx context.Context, query *dns.Msg, dst Destination, publish func(*dns.Msg) error) error {
	if query == nil || len(query.Question) != 1 || query.Response || publish == nil {
		return errors.New("invalid work DNS query")
	}
	for _, network := range []string{"udp", "tcp"} {
		s, err := e.dial(ctx, network, dst, e.resolver)
		if err != nil {
			return err
		}
		defer s.Close()
		stop := context.AfterFunc(ctx, func() { s.Conn.Close() })
		var conn net.Conn = s
		if network == "udp" {
			conn = dnsDatagrams{s}
		}
		reply, _, err := new(dns.Client).ExchangeWithConnContext(ctx, query, &dns.Conn{Conn: conn})
		stop()
		if err != nil {
			return err
		}
		q := query.Question[0]
		if !reply.Response || reply.Opcode != query.Opcode || len(reply.Question) != 1 ||
			reply.Question[0].Qtype != q.Qtype || reply.Question[0].Qclass != q.Qclass ||
			!strings.EqualFold(reply.Question[0].Name, q.Name) {
			return errors.New("mismatched work DNS reply")
		}
		if reply.Truncated {
			continue
		}
		return s.op.Run(func(context.Context) error {
			if err := ctx.Err(); err != nil {
				return err
			}
			return publish(reply)
		})
	}
	return errors.New("truncated work DNS reply")
}
