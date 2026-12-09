package core

import (
	"crypto/x509"
	_ "embed"
	"fmt"

	"github.com/metacubex/mihomo/component/ca"
)

// Only service checks trust this root (online.sberbank.ru chains to it); the
// proxy core and other TLS clients keep the shared pool.
//
//go:embed russian_trusted_root_ca.pem
var russianTrustedRootPem []byte

func serviceRootPool() (*x509.CertPool, error) {
	pool := ca.GetCertPool().Clone()
	if !pool.AppendCertsFromPEM(russianTrustedRootPem) {
		return nil, fmt.Errorf("embedded Russian Trusted Root CA is not valid PEM")
	}
	return pool, nil
}
