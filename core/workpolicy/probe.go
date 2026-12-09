package workpolicy

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strconv"
	"time"

	"github.com/miekg/dns"
)

func (e *WorkExit) ProbeDNS(ctx context.Context) error {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	status := e.barrier.Status()
	if status.Generation != e.generation || status.Blocked {
		return ErrRefused
	}
	query := new(dns.Msg)
	var dst Destination
	if len(status.Coverage.Suffixes) != 0 {
		dst.Host = status.Coverage.Suffixes[0]
		query.SetQuestion(dns.Fqdn(dst.Host), dns.TypeSOA)
	} else if len(status.Coverage.Addresses) != 0 {
		prefix, err := netip.ParsePrefix(status.Coverage.Addresses[0])
		if err != nil {
			return ErrRefused
		}
		dst.IP = prefix.Addr()
		name, err := dns.ReverseAddr(dst.IP.String())
		if err != nil {
			return ErrRefused
		}
		query.SetQuestion(name, dns.TypePTR)
	} else {
		return ErrRefused
	}
	return e.exchange(ctx, query, dst, func(reply *dns.Msg) error {
		if reply.Rcode != dns.RcodeSuccess && reply.Rcode != dns.RcodeNameError {
			return errors.New("work resolver probe failed")
		}
		return nil
	})
}

func (e *WorkExit) Probe(ctx context.Context, target string, expectedStatus int) error {
	u, err := parseProbe(target, expectedStatus)
	if err != nil {
		return err
	}
	destination := Destination{Host: u.Hostname()}
	destination.IP, _ = netip.ParseAddr(u.Hostname())
	claim := e.barrier.Claim(destination)
	if claim.Route != ViaWorkExit || claim.Generation != e.generation {
		return ErrRefused
	}
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	transport := &http.Transport{DisableKeepAlives: true, DisableCompression: true,
		DialContext: func(ctx context.Context, network, address string) (net.Conn, error) {
			host, port, err := net.SplitHostPort(address)
			if err != nil || host != u.Hostname() {
				return nil, ErrRefused
			}
			number, err := strconv.ParseUint(port, 10, 16)
			if err != nil || number == 0 {
				return nil, ErrRefused
			}
			ip, err := e.Resolve(ctx, destination)
			if err != nil {
				return nil, err
			}
			dst := destination
			dst.IP = ip
			return e.Dial(ctx, "tcp", dst, uint16(number))
		},
	}
	defer transport.CloseIdleConnections()
	client := &http.Client{Transport: transport, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, target, nil)
	if err != nil {
		return err
	}
	response, err := client.Do(request)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	if response.StatusCode != expectedStatus {
		return fmt.Errorf("work probe returned HTTP %d", response.StatusCode)
	}
	return nil
}

func parseProbe(target string, expectedStatus int) (*url.URL, error) {
	u, err := url.Parse(target)
	if err != nil || u.User != nil || u.Host == "" || u.Fragment != "" || u.RawQuery != "" || (u.Scheme != "http" && u.Scheme != "https") || expectedStatus < 100 || expectedStatus > 599 {
		return nil, errors.New("invalid work probe")
	}
	return u, nil
}

func ValidateProbe(target string, expectedStatus int) error {
	_, err := parseProbe(target, expectedStatus)
	return err
}

func (p Plan) ValidateProbe(target string, status int) error {
	u, err := parseProbe(target, status)
	if err != nil {
		return err
	}
	coverage, err := p.Transition.B.coverage()
	if err != nil {
		return err
	}
	dst := Destination{Host: u.Hostname()}
	dst.IP, _ = netip.ParseAddr(u.Hostname())
	if !coverage.contains(dst) {
		return ErrRefused
	}
	return nil
}
