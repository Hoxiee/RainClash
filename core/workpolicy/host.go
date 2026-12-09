package workpolicy

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"time"
)

const maxHostStatus = (2 << 20) + 4096

type HostClient struct{ client *http.Client }

func NewHostClient(dial func(context.Context, string, string) (net.Conn, error)) *HostClient {
	return &HostClient{client: &http.Client{
		Transport:     &http.Transport{DialContext: dial, DisableKeepAlives: true, DisableCompression: true},
		Timeout:       15 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}}
}

func (h *HostClient) exchange(ctx context.Context, method string, body []byte) (*HostStatus, error) {
	if len(body) > 2<<20 {
		return nil, errors.New("work command exceeds size limit")
	}
	address := "http://localhost/work-policy"
	if method == http.MethodPost {
		address += "/check"
	}
	req, err := http.NewRequestWithContext(ctx, method, address, bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	if method != http.MethodGet {
		req.Header.Set("Content-Type", "application/json")
	}
	response, err := h.client.Do(req)
	if err != nil {
		return nil, err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("Helper work policy returned HTTP %d", response.StatusCode)
	}
	data, err := io.ReadAll(io.LimitReader(response.Body, maxHostStatus+1))
	if err != nil {
		return nil, err
	}
	if len(data) > maxHostStatus {
		return nil, errors.New("Helper work status exceeds size limit")
	}
	return decodeHostStatus(data, method != http.MethodPut)
}

func (h *HostClient) Get(ctx context.Context) (*HostStatus, error) {
	return h.exchange(ctx, http.MethodGet, nil)
}

func (h *HostClient) Put(ctx context.Context, command HostCommand) (*HostStatus, error) {
	body, err := json.Marshal(command)
	if err != nil {
		return nil, err
	}
	return h.exchange(ctx, http.MethodPut, body)
}

func (h *HostClient) Check(ctx context.Context, transition Transition) error {
	body, err := json.Marshal(transition)
	if err != nil {
		return err
	}
	_, err = h.exchange(ctx, http.MethodPost, body)
	return err
}
