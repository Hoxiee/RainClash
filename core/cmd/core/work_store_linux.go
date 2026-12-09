//go:build linux && !android

package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"syscall"
	"time"

	"core"
	"core/workpolicy"
	"golang.org/x/sys/unix"
)

const workRecordHeader = 96
const workRecordSlot = (2 << 20) + workRecordHeader

type protectedWorkState struct {
	Journal *workpolicy.Journal `json:"journal"`
	Writer  *struct {
		PID     uint32 `json:"pid"`
		Started uint64 `json:"started"`
	} `json:"writer"`
}

func protectedWorkPath() string {
	return fmt.Sprintf("/var/lib/rainclash-helper/%d/recovery-state", os.Getuid())
}

func openProtectedWorkFile(path string) (*os.File, error) {
	for parent := filepath.Dir(path); ; parent = filepath.Dir(parent) {
		info, err := os.Lstat(parent)
		if err != nil {
			return nil, err
		}
		stat, ok := info.Sys().(*syscall.Stat_t)
		if !ok || !info.IsDir() || stat.Uid != 0 || info.Mode().Perm()&0022 != 0 {
			return nil, errors.New("unprotected work state parent")
		}
		if parent == "/" {
			break
		}
	}
	file, err := openWorkJournal(path)
	if err != nil {
		return nil, err
	}
	info, err := file.Stat()
	if err != nil {
		file.Close()
		return nil, err
	}
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok || !info.Mode().IsRegular() || stat.Uid != 0 || stat.Nlink != 1 || info.Mode().Perm()&0022 != 0 {
		file.Close()
		return nil, errors.New("unprotected work state file")
	}
	return file, nil
}

func readWorkRecord(file *os.File) (*protectedWorkState, error) {
	info, err := file.Stat()
	if err != nil || info.Size() != 2*workRecordSlot {
		return nil, errors.New("invalid protected work storage length")
	}
	var latest uint64
	var data []byte
	var sequences [2]uint64
	var phases [2]uint64
	for index := range 2 {
		var header [workRecordHeader]byte
		if _, err := file.ReadAt(header[:], int64(index*workRecordSlot)); err != nil {
			return nil, err
		}
		digest := sha256.Sum256(header[:64])
		if string(header[:8]) != "RCWORK01" || !bytes.Equal(digest[:], header[64:]) {
			return nil, errors.New("invalid protected work header")
		}
		sequence, phase, length := binary.LittleEndian.Uint64(header[8:]), binary.LittleEndian.Uint64(header[16:]), binary.LittleEndian.Uint64(header[24:])
		if sequence == 0 || length > 2<<20 || phase != 1 && phase != 2 {
			return nil, errors.New("invalid protected work slot")
		}
		sequences[index], phases[index] = sequence, phase
		if phase == 1 {
			continue
		}
		body := make([]byte, int(length))
		if _, err := file.ReadAt(body, int64(index*workRecordSlot+workRecordHeader)); err != nil {
			return nil, err
		}
		sum := sha256.Sum256(body)
		if !bytes.Equal(sum[:], header[32:64]) {
			return nil, errors.New("corrupted protected work record")
		}
		if sequence > latest {
			latest, data = sequence, body
		}
	}
	if latest == 0 || sequences[0] == sequences[1] {
		return nil, errors.New("missing protected work commit")
	}
	for i := range 2 {
		if phases[i] == 1 && sequences[i] <= latest {
			return nil, errors.New("invalid protected work ordering")
		}
	}
	var state protectedWorkState
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&state); err != nil {
		return nil, errors.New("invalid protected work payload")
	}
	if decoder.Decode(new(any)) != io.EOF {
		return nil, errors.New("trailing protected work data")
	}
	if state.Journal != nil {
		encoded, _ := json.Marshal(workpolicy.HostStatus{Journal: state.Journal, Persisted: true})
		if _, err := workpolicy.DecodeHostStatus(encoded); err != nil {
			return nil, err
		}
	}
	return &state, nil
}

func loadProtectedWork() (*protectedWorkState, error) {
	file, err := openProtectedWorkFile(protectedWorkPath())
	if err != nil {
		return nil, err
	}
	defer file.Close()
	return readWorkRecord(file)
}

func recoverProtectedWork() (bool, error) {
	state, err := loadProtectedWork()
	if errors.Is(err, os.ErrNotExist) {
		registration := filepath.Join(filepath.Dir(protectedWorkPath()), "active.json")
		file, failure := openProtectedWorkFile(registration)
		if errors.Is(failure, os.ErrNotExist) {
			return false, nil
		}
		if failure != nil {
			return true, failure
		}
		defer file.Close()
		var installed struct {
			Required bool `json:"workState"`
		}
		if err := json.NewDecoder(io.LimitReader(file, 8192)).Decode(&installed); err != nil {
			return true, err
		}
		if installed.Required {
			return true, errors.New("mandatory protected work state is missing")
		}
		return false, nil
	}
	if err != nil {
		return true, err
	}
	if state.Journal == nil || state.Journal.Phase == "open" && len(state.Journal.B.Addresses)+len(state.Journal.B.Suffixes) == 0 {
		return true, nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	status, err := workpolicy.NewHostClient(workHelperDial).Get(ctx)
	if err != nil {
		return true, err
	}
	if !reflect.DeepEqual(state.Journal, status.Journal) {
		return true, errors.New("protected work state disagrees with Helper")
	}
	return true, core.RestoreDesktopWork(status)
}

func verifyProtectedWorkHelper(connection net.Conn) error {
	unixConnection, ok := connection.(*net.UnixConn)
	if !ok {
		return errors.New("work Helper requires a Unix peer")
	}
	raw, err := unixConnection.SyscallConn()
	if err != nil {
		return err
	}
	var credentials *unix.Ucred
	var failure error
	if err := raw.Control(func(fd uintptr) {
		credentials, failure = unix.GetsockoptUcred(int(fd), unix.SOL_SOCKET, unix.SO_PEERCRED)
	}); err != nil {
		return err
	}
	if failure != nil {
		return failure
	}
	state, err := loadProtectedWork()
	if err != nil {
		return err
	}
	if state.Writer == nil || credentials.Uid != uint32(os.Getuid()) || credentials.Pid <= 0 || uint32(credentials.Pid) != state.Writer.PID {
		return errors.New("work Helper does not own protected writer identity")
	}
	stat, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", credentials.Pid))
	if err != nil {
		return err
	}
	end := strings.LastIndexByte(string(stat), ')')
	if end < 0 {
		return errors.New("invalid Helper process identity")
	}
	values := strings.Fields(string(stat)[end+1:])
	if len(values) <= 19 {
		return errors.New("missing Helper process identity")
	}
	started, err := strconv.ParseUint(values[19], 10, 64)
	if err != nil || started != state.Writer.Started {
		return errors.New("Helper process identity changed")
	}
	status, err := os.ReadFile(fmt.Sprintf("/proc/%d/status", credentials.Pid))
	if err != nil {
		return err
	}
	for _, name := range []string{"CapPrm:", "CapEff:", "CapBnd:"} {
		valid := false
		for _, line := range strings.Split(string(status), "\n") {
			if value, ok := strings.CutPrefix(line, name); ok {
				capabilities, err := strconv.ParseUint(strings.TrimSpace(value), 16, 64)
				valid = err == nil && capabilities == 0x3000
			}
		}
		if !valid {
			return errors.New("work Helper capability identity mismatch")
		}
	}
	return nil
}
