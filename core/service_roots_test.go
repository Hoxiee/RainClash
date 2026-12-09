package core

import (
	"crypto/x509"
	"encoding/pem"
	"testing"

	"github.com/metacubex/mihomo/component/ca"
)

func TestServiceRootPoolAddsRussianRootOnly(t *testing.T) {
	block, _ := pem.Decode(russianTrustedRootPem)
	if block == nil {
		t.Fatal("embedded root is not PEM")
	}
	root, err := x509.ParseCertificate(block.Bytes)
	if err != nil {
		t.Fatal(err)
	}
	if root.Subject.CommonName != "Russian Trusted Root CA" || !root.IsCA {
		t.Fatalf("embedded cert = %q (CA %v)", root.Subject.CommonName, root.IsCA)
	}

	shared := ca.GetCertPool()
	before := len(shared.Subjects()) //nolint:staticcheck
	pool, err := serviceRootPool()
	if err != nil {
		t.Fatal(err)
	}
	if got := len(pool.Subjects()); got != before+1 { //nolint:staticcheck
		t.Errorf("service pool has %d roots, want shared %d + 1", got, before)
	}
	if got := len(shared.Subjects()); got != before { //nolint:staticcheck
		t.Errorf("shared pool changed from %d to %d roots", before, got)
	}
	if !pool.Equal(pool) || shared.Equal(pool) {
		t.Error("service pool must differ from the shared pool")
	}
}

func TestOnlyServiceChecksTrustServiceRoots(t *testing.T) {
	plain, err := probeTLSConfig(probeRequest{})
	if err != nil {
		t.Fatal(err)
	}
	if plain.RootCAs != ca.GetCertPool() || plain.InsecureSkipVerify {
		t.Error("plain probes must use the shared pool with verification on")
	}

	req := serviceEnv{}.prepare(probeRequest{url: "https://example.com/"})
	if !req.serviceRoots {
		t.Fatal("service checks must request the service roots")
	}
	scoped, err := probeTLSConfig(req)
	if err != nil {
		t.Fatal(err)
	}
	if scoped.RootCAs == ca.GetCertPool() || scoped.InsecureSkipVerify {
		t.Error("service probes need their own pool with verification on")
	}
}
