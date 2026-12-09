package workpolicy

import (
	"context"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func fixtureHost(t *testing.T, handler http.HandlerFunc) *HostClient {
	t.Helper()
	server := httptest.NewServer(handler)
	t.Cleanup(server.Close)
	return NewHostClient(func(ctx context.Context, _, _ string) (net.Conn, error) {
		return new(net.Dialer).DialContext(ctx, "tcp", server.Listener.Addr().String())
	})
}

func TestHostClientKeepsRecoveryAuthoritative(t *testing.T) {
	for name, response := range map[string]string{
		"valid":              `{"journal":` + journalFixture + `,"address":true,"dns":true,"persisted":true}`,
		"empty":              `{"journal":null,"address":false,"dns":false,"persisted":false}`,
		"missing fields":     `{}`,
		"missing journal":    `{"address":false,"dns":false,"persisted":false}`,
		"null confirmation":  `{"journal":null,"address":null,"dns":false,"persisted":false}`,
		"unknown":            `{"journal":null,"persisted":false,"future":true}`,
		"oversized":          strings.Repeat(" ", maxHostStatus+1),
		"inconsistent empty": `{"journal":null,"address":true}`,
		"truncated":          `{"journal":`,
	} {
		t.Run(name, func(t *testing.T) {
			h := fixtureHost(t, func(w http.ResponseWriter, r *http.Request) {
				if r.Host != "localhost" || r.URL.Path != "/work-policy" {
					t.Fatal("unexpected host protocol target")
				}
				w.Write([]byte(response))
			})
			status, err := h.Get(t.Context())
			valid := name == "valid" || name == "empty"
			if (err == nil) != valid {
				t.Fatalf("GET: %+v %v", status, err)
			}
			_, err = h.Put(t.Context(), HostCommand{Phase: "armed", Generation: 7, Digest: "public"})
			if (err == nil) != (name == "valid") {
				t.Fatalf("PUT accepted an empty or invalid journal: %v", err)
			}
		})
	}
}

func TestHostClientNeverFollowsRedirects(t *testing.T) {
	calls := 0
	h := fixtureHost(t, func(w http.ResponseWriter, r *http.Request) {
		calls++
		http.Redirect(w, r, "/other", http.StatusTemporaryRedirect)
	})
	if _, err := h.Get(t.Context()); err == nil || calls != 1 {
		t.Fatalf("redirected authoritative request: %d %v", calls, err)
	}
}
