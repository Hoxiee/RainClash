//go:build !android && (linux || windows)

package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"time"

	"core"
	"core/workpolicy"
)

const maxWorkStatus = (2 << 20) + 4096

func recoverDesktopWork() error {
	core.ConfigureDesktopWork(workHelperDial)
	if handled, err := recoverProtectedWork(); handled || err != nil {
		return err
	}
	directory, err := workStateDirectory()
	if err != nil {
		return err
	}
	return recoverWork(directory, workHelperDial, core.RestoreDesktopWork)
}

func recoverWork(directory string, dial func(context.Context, string, string) (net.Conn, error), restore func(*workpolicy.HostStatus) error) error {
	marker := filepath.Join(directory, "work-recovery-required")
	info, err := os.Lstat(marker)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	if !info.Mode().IsRegular() {
		return errors.New("invalid mandatory recovery marker")
	}
	client := http.Client{Transport: &http.Transport{DialContext: dial, DisableKeepAlives: true, DisableCompression: true}, Timeout: 15 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	response, err := client.Get("http://localhost/work-policy")
	if err != nil {
		return err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return fmt.Errorf("Helper work policy returned HTTP %d", response.StatusCode)
	}
	data, err := io.ReadAll(io.LimitReader(response.Body, maxWorkStatus+1))
	if err != nil {
		return err
	}
	if len(data) > maxWorkStatus {
		return errors.New("Helper work status exceeds limit")
	}
	status, err := workpolicy.DecodeHostStatus(data)
	if err != nil {
		return err
	}
	file, err := openWorkJournal(filepath.Join(directory, "work-policy.json"))
	if err != nil {
		return err
	}
	defer file.Close()
	info, err = file.Stat()
	if err != nil {
		return err
	}
	if !info.Mode().IsRegular() || info.Size() > maxWorkStatus {
		return errors.New("invalid persisted work journal")
	}
	encoded, err := io.ReadAll(io.LimitReader(file, maxWorkStatus+1))
	if err != nil {
		return err
	}
	var disk workpolicy.Journal
	if err = json.Unmarshal(encoded, &disk); err != nil || !reflect.DeepEqual(&disk, status.Journal) {
		return errors.New("work journal changed or Helper response disagrees with disk")
	}
	return restore(status)
}
