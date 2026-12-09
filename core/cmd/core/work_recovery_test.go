//go:build !android && (linux || windows)

package main

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"core/workpolicy"
)

const recoveryFixture = `{"generation":7,"tun":"RainClash","interfaceId":9,"resolver":"198.19.0.2","a":{"addresses":["192.0.2.0/24"],"suffixes":["a.work.test"]},"b":{"addresses":["2001:db8::/64"],"suffixes":["b.work.test"]},"peerDigest":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","phase":"armed","digest":"6c419242f5bb7f27edca5abfb6669d22ac6ec1d90a9f8f06e36ecdcffea08715"}`

func TestRecoveryChecksHelperBeforeTrafficAdmission(t *testing.T) {
	for _, phase := range []string{"prepared", "covering", "covered", "armed", "committing", "final", "open"} {
		t.Run(phase, func(t *testing.T) {
			directory := t.TempDir()
			fixture := strings.Replace(recoveryFixture, `"armed"`, `"`+phase+`"`, 1)
			writeRecoveryFixture(t, directory, fixture)
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.Method != http.MethodGet || r.URL.Path != "/work-policy" {
					t.Error("unexpected Helper request")
				}
				w.Write([]byte(`{"journal":` + fixture + `,"address":false,"dns":false,"persisted":true}`))
			}))
			defer server.Close()
			restored := false
			err := recoverWork(directory, func(ctx context.Context, _, _ string) (net.Conn, error) {
				return new(net.Dialer).DialContext(ctx, "tcp", server.Listener.Addr().String())
			}, func(status *workpolicy.HostStatus) error {
				if status.Address || status.DNS || status.Journal.Phase != phase {
					t.Fatalf("unexpected recovery status: %+v", status)
				}
				restored = true
				return new(workpolicy.Barrier).Restore(*status.Journal)
			})
			if err != nil || !restored {
				t.Fatalf("restore: %v, admitted recovery: %v", err, restored)
			}
		})
	}
}

func writeRecoveryFixture(t *testing.T, dir, journal string) {
	t.Helper()
	for name, content := range map[string]string{"work-recovery-required": "1\n", "work-policy.json": journal} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(content), 0600); err != nil {
			t.Fatal(err)
		}
	}
}

func TestRecoveryWithoutFeaturePreservesOrdinaryStartup(t *testing.T) {
	err := recoverWork(t.TempDir(), func(context.Context, string, string) (net.Conn, error) {
		t.Fatal("ordinary startup contacted Helper")
		return nil, nil
	}, func(*workpolicy.HostStatus) error {
		t.Fatal("ordinary startup restored work state")
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
}

func TestRecoveryNeverTreatsFailureAsEmptyPolicy(t *testing.T) {
	for name, response := range map[string]string{
		"unavailable":       "",
		"null journal":      `{"journal":null,"persisted":true}`,
		"not persisted":     `{"journal":` + recoveryFixture + `,"persisted":false}`,
		"wrong digest":      `{"journal":` + strings.Replace(recoveryFixture, "192.0.2.0/24", "0.0.0.0/0", 1) + `,"address":false,"dns":false,"persisted":true}`,
		"oversized":         strings.Repeat(" ", maxWorkStatus+1),
		"disk disagreement": `{"journal":` + strings.Replace(recoveryFixture, `"armed"`, `"final"`, 1) + `,"address":false,"dns":false,"persisted":true}`,
	} {
		t.Run(name, func(t *testing.T) {
			directory := t.TempDir()
			writeRecoveryFixture(t, directory, recoveryFixture)
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				w.Write([]byte(response))
			}))
			defer server.Close()
			err := recoverWork(directory, func(ctx context.Context, _, _ string) (net.Conn, error) {
				if name == "unavailable" {
					return nil, errors.New("Helper offline")
				}
				return new(net.Dialer).DialContext(ctx, "tcp", server.Listener.Addr().String())
			}, func(*workpolicy.HostStatus) error {
				t.Fatal("invalid recovery reached traffic admission")
				return nil
			})
			if err == nil {
				t.Fatal("invalid recovery allowed launch")
			}
		})
	}
}

func TestRecoveryRejectsNonRegularJournal(t *testing.T) {
	dir := t.TempDir()
	writeRecoveryFixture(t, dir, recoveryFixture)
	path := filepath.Join(dir, "work-policy.json")
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(path, 0700); err != nil {
		t.Fatal(err)
	}
	status := map[string]any{"journal": json.RawMessage(recoveryFixture), "address": false, "dns": false, "persisted": true}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		json.NewEncoder(w).Encode(status)
	}))
	defer server.Close()
	err := recoverWork(dir, func(ctx context.Context, _, _ string) (net.Conn, error) {
		return new(net.Dialer).DialContext(ctx, "tcp", server.Listener.Addr().String())
	}, func(*workpolicy.HostStatus) error { t.Fatal("invalid journal admitted"); return nil })
	if err == nil {
		t.Fatal("nonregular journal allowed launch")
	}
}
