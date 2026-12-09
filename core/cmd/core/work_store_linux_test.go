//go:build linux && !android

package main

import (
	"crypto/sha256"
	"encoding/binary"
	"os"
	"path/filepath"
	"testing"
)

func writeProtectedTestSlot(t *testing.T, file *os.File, index int, sequence, phase uint64, payload string) {
	t.Helper()
	header := make([]byte, workRecordHeader)
	copy(header, "RCWORK01")
	binary.LittleEndian.PutUint64(header[8:], sequence)
	binary.LittleEndian.PutUint64(header[16:], phase)
	binary.LittleEndian.PutUint64(header[24:], uint64(len(payload)))
	checksum := sha256.Sum256([]byte(payload))
	copy(header[32:], checksum[:])
	checksum = sha256.Sum256(header[:64])
	copy(header[64:], checksum[:])
	if _, err := file.WriteAt(header, int64(index*workRecordSlot)); err != nil {
		t.Fatal(err)
	}
	if phase == 2 {
		if _, err := file.WriteAt([]byte(payload), int64(index*workRecordSlot+workRecordHeader)); err != nil {
			t.Fatal(err)
		}
	}
}

func TestProtectedWorkReaderNeverFallsBackFromCorruptedCommittedState(t *testing.T) {
	file, err := os.Create(filepath.Join(t.TempDir(), "recovery-state"))
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	if err := file.Truncate(2 * workRecordSlot); err != nil {
		t.Fatal(err)
	}
	off := `{"journal":null,"writer":null}`
	active := `{"journal":` + recoveryFixture + `,"writer":{"pid":42,"started":500}}`
	writeProtectedTestSlot(t, file, 0, 1, 2, off)
	writeProtectedTestSlot(t, file, 1, 2, 1, active)
	if state, err := readWorkRecord(file); err != nil || state.Journal != nil {
		t.Fatalf("known incomplete write: %+v %v", state, err)
	}
	writeProtectedTestSlot(t, file, 1, 2, 2, active)
	if state, err := readWorkRecord(file); err != nil || state.Journal == nil || state.Journal.Generation != 7 {
		t.Fatalf("public active record: %+v %v", state, err)
	}
	if _, err := file.WriteAt([]byte("!"), int64(workRecordSlot+workRecordHeader)); err != nil {
		t.Fatal(err)
	}
	if _, err := readWorkRecord(file); err == nil {
		t.Fatal("corruption fell back to the old empty policy")
	}
	writeProtectedTestSlot(t, file, 1, 2, 2, active)
	writeProtectedTestSlot(t, file, 0, 3, 1, off)
	if state, err := readWorkRecord(file); err != nil || state.Journal == nil {
		t.Fatalf("incomplete off cleared active state: %+v %v", state, err)
	}
	if _, err := file.WriteAt([]byte("!"), 0); err != nil {
		t.Fatal(err)
	}
	if _, err := readWorkRecord(file); err == nil {
		t.Fatal("partial header was treated as a known incomplete write")
	}
}
