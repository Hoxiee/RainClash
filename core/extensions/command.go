package extensions

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os/exec"
	"sync/atomic"
	"time"
)

const (
	commandTimeout = 5 * time.Second
	maxCommandSize = 8 << 20
	maxCommandErr  = 64 << 10
)

type boundedBuffer struct {
	buf      bytes.Buffer
	limit    int
	overflow bool
}

func (b *boundedBuffer) Write(p []byte) (int, error) {
	if remaining := b.limit - b.buf.Len(); remaining < len(p) {
		b.overflow = true
		if remaining > 0 {
			_, _ = b.buf.Write(p[:remaining])
		}
		return len(p), nil
	}
	return b.buf.Write(p)
}

func (b *boundedBuffer) String() string { return b.buf.String() }

func runOneShot(inst installation, command string, input any) ([]byte, error) {
	var payload []byte
	if input != nil {
		var err error
		payload, err = json.Marshal(input)
		if err != nil {
			return nil, err
		}
	}
	cmd := exec.Command(inst.executable(), command)
	cmd.Dir = inst.dir
	cmd.Env = processEnv()
	cmd.Stdin = bytes.NewReader(payload)
	stdout := &boundedBuffer{limit: maxCommandSize}
	stderr := &boundedBuffer{limit: maxCommandErr}
	cmd.Stdout, cmd.Stderr = stdout, stderr
	if err := startCommand(cmd); err != nil {
		return nil, err
	}
	var timedOut atomic.Bool
	timer := time.AfterFunc(commandTimeout, func() {
		timedOut.Store(true)
		killGroup(cmd.Process)
	})
	err := cmd.Wait()
	killGroup(cmd.Process)
	timer.Stop()
	if timedOut.Load() {
		return nil, fmt.Errorf("%s timed out after %s", command, commandTimeout)
	}
	if err != nil {
		if text := stderr.String(); text != "" {
			return nil, fmt.Errorf("%s: %w: %s", command, err, text)
		}
		return nil, fmt.Errorf("%s: %w", command, err)
	}
	if stdout.overflow {
		return nil, fmt.Errorf("%s output exceeds %d bytes", command, maxCommandSize)
	}
	return stdout.buf.Bytes(), nil
}

func (m *Manager) checkVersion(inst installation) error {
	data, err := m.command(inst, CommandVersion, nil)
	if err != nil {
		return err
	}
	var response VersionResponse
	if err := json.Unmarshal(data, &response); err != nil {
		return fmt.Errorf("%s: %w", CommandVersion, err)
	}
	if response.ID != inst.ID {
		return fmt.Errorf("%s reports id %q, installed id is %q", CommandVersion, response.ID, inst.ID)
	}
	for _, protocol := range response.Protocol {
		if protocol == ProtocolVersion {
			return nil
		}
	}
	return fmt.Errorf("%s reports protocol %v, this Core speaks %v", CommandVersion, response.Protocol, SupportedProtocols)
}

func (m *Manager) command(inst installation, command string, input any) ([]byte, error) {
	m.networkMu.RLock()
	defer m.networkMu.RUnlock()
	if m.networkPaused.Load() {
		return nil, errWorkProtection
	}
	m.subprocessHistory.Store(true)
	return runOneShot(inst, command, input)
}
